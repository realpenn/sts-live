import { describe, expect, it, vi } from "vitest";

import type {
  ClientMessage,
  Rendezvous,
  ServerMessage,
  SessionOpen,
} from "../src/protocol";
import {
  SessionController,
  type PlayerSessionPort,
  type SessionScheduler,
  type SidecarClient,
  type SidecarClientFactory,
} from "../src/session-controller";
import type { SidecarHandle, SidecarManagerPort } from "../src/sidecar";

const rendezvous: Rendezvous = {
  port: 40_001,
  process_id: 321,
  session_token: "secret",
};

function sessionOpen(generation = 1): SessionOpen {
  return {
    type: "session.open",
    file_path: "/tmp/episode.mkv",
    track_id: 2,
    media_time: 12.5,
    target_language: "zh-Hans",
    generation_id: generation,
  };
}

class FakePlayer implements PlayerSessionPort {
  trackId: number | null = 3;
  volume = 72;
  muted = false;
  paused = false;
  mediaTime = 12.5;
  mutations: string[] = [];

  getTrackId() { return this.trackId; }
  getVolume() { return this.volume; }
  isMuted() { return this.muted; }
  setTrackId(value: number | null) { this.trackId = value; this.mutations.push(`track:${value}`); }
  setVolume(value: number) { this.volume = value; this.mutations.push(`volume:${value}`); }
  setMuted(value: boolean) { this.muted = value; this.mutations.push(`muted:${value}`); }
  isPaused() { return this.paused; }
  pause() { this.paused = true; this.mutations.push("pause"); }
  resume() { this.paused = false; this.mutations.push("resume"); }
  currentMediaTime() { return this.mediaTime; }
}

class FakeScheduler implements SessionScheduler {
  private nextID = 0;
  intervals = new Map<string, () => void>();
  timeouts = new Map<string, { callback: () => void; milliseconds: number }>();

  setInterval(callback: () => void, _milliseconds: number): string {
    const id = `interval-${this.nextID++}`;
    this.intervals.set(id, callback);
    return id;
  }
  clearInterval(id: string) { this.intervals.delete(id); }
  setTimeout(callback: () => void, milliseconds: number): string {
    const id = `timeout-${this.nextID++}`;
    this.timeouts.set(id, { callback, milliseconds });
    return id;
  }
  clearTimeout(id: string) { this.timeouts.delete(id); }
  tickHealth() { for (const callback of [...this.intervals.values()]) callback(); }
  runRestart() {
    const entry = [...this.timeouts.entries()][0];
    if (!entry) return;
    this.timeouts.delete(entry[0]);
    entry[1].callback();
  }
}

class Deferred<T> {
  readonly promise: Promise<T>;
  resolve!: (value: T) => void;
  reject!: (error: unknown) => void;
  constructor() {
    this.promise = new Promise((resolve, reject) => {
      this.resolve = resolve;
      this.reject = reject;
    });
  }
}

class FakeClient implements SidecarClient {
  sent: ClientMessage[] = [];
  healthResults: boolean[] = [true];
  closed = false;
  sendGate: Deferred<void> | undefined;
  onMessage: (message: ServerMessage) => void = () => undefined;
  onDisconnect: () => void = () => undefined;

  async send(message: ClientMessage) {
    this.sent.push(message);
    await this.sendGate?.promise;
  }
  async health() { return this.healthResults.shift() ?? true; }
  async close() { this.closed = true; }
  emit(message: ServerMessage) { this.onMessage(message); }
  disconnect() { this.onDisconnect(); }
}

class FakeClients implements SidecarClientFactory {
  clients: FakeClient[] = [];

  async connect(
    _rendezvous: Rendezvous,
    handlers: {
      onMessage(message: ServerMessage): void;
      onDisconnect(): void;
    },
  ): Promise<SidecarClient> {
    const client = new FakeClient();
    client.onMessage = handlers.onMessage;
    client.onDisconnect = handlers.onDisconnect;
    this.clients.push(client);
    return client;
  }
}

class FakeSidecars implements SidecarManagerPort {
  starts = 0;
  exits: Deferred<{ status: number; stdout: string; stderr: string }>[] = [];
  removed: Rendezvous[] = [];

  async start(): Promise<SidecarHandle> {
    this.starts += 1;
    const exit = new Deferred<{ status: number; stdout: string; stderr: string }>();
    this.exits.push(exit);
    return { rendezvous, spawned: true, exited: exit.promise };
  }

  removeRendezvousIfMatching(value: Rendezvous): boolean {
    this.removed.push(value);
    return true;
  }
}

function harness() {
  const player = new FakePlayer();
  const scheduler = new FakeScheduler();
  const sidecars = new FakeSidecars();
  const clients = new FakeClients();
  const states: string[] = [];
  const errors: string[] = [];
  const generations: number[] = [];
  const controller = new SessionController({
    player,
    scheduler,
    sidecars,
    clients,
    onStateChange: (state) => states.push(state),
    onError: (code) => errors.push(code),
    onGenerationChange: (generation) => generations.push(generation),
  });
  return {
    player,
    scheduler,
    sidecars,
    clients,
    states,
    errors,
    generations,
    controller,
  };
}

async function settle(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

describe("SessionController", () => {
  it("mutes original audio only after matching session.ready", async () => {
    const h = harness();

    await h.controller.enable(sessionOpen());
    expect(h.player.paused).toBe(true);
    expect(h.player.muted).toBe(false);
    expect(h.clients.clients[0].sent).toEqual([sessionOpen()]);

    h.clients.clients[0].emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });

    expect(h.player.muted).toBe(true);
    expect(h.player.paused).toBe(false);
    expect(h.controller.state).toBe("synchronized");
  });

  it("never mutes when another player owns the session", async () => {
    const h = harness();

    await h.controller.enable(sessionOpen());
    h.clients.clients[0].emit({
      type: "session.error",
      code: "session_in_use",
      retryable: false,
      user_message: "Another session is active.",
    });
    await settle();

    expect(h.player.muted).toBe(false);
    expect(h.player.paused).toBe(false);
    expect(h.controller.state).toBe("original_fallback");
    expect(h.errors).toEqual(["session_in_use"]);
    expect(h.scheduler.timeouts.size).toBe(0);
    expect(h.sidecars.removed).toEqual([]);
  });

  it("restores original audio when the service enters original fallback", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    const client = h.clients.clients[0];
    client.emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    h.player.trackId = 8;
    h.player.volume = 20;

    client.emit({
      type: "session.state",
      state: "original_fallback",
      buffer_seconds: 0,
      degradation_reason: "translation_unavailable",
    });

    expect({
      trackId: h.player.trackId,
      volume: h.player.volume,
      muted: h.player.muted,
    }).toEqual({ trackId: 3, volume: 72, muted: false });
    expect(h.controller.state).toBe("original_fallback");
    expect(h.sidecars.removed).toEqual([]);
  });

  it("pauses for service protection and resumes only after readiness", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    const client = h.clients.clients[0];
    client.emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    client.emit({
      type: "session.state",
      state: "protection_paused",
      buffer_seconds: 2.5,
      degradation_reason: "translation_unavailable",
    });
    expect(h.player.paused).toBe(true);

    client.emit({
      type: "session.ready",
      playable_start: 18,
      coverage_end: 26,
      generation_id: 1,
    });
    expect(h.player.paused).toBe(false);
    expect(h.player.muted).toBe(true);
  });

  it("keeps an originally paused video paused after readiness and fallback", async () => {
    const h = harness();
    h.player.paused = true;

    await h.controller.enable(sessionOpen());
    h.clients.clients[0].emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    expect(h.player.paused).toBe(true);

    h.sidecars.exits[0].resolve({ status: 1, stdout: "", stderr: "crash" });
    await settle();
    expect(h.player.paused).toBe(true);
  });

  it("restores exact original state after three failed one-second health checks", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    h.clients.clients[0].emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    h.player.trackId = 9;
    h.player.volume = 12;
    h.clients.clients[0].healthResults = [false, false, false];

    h.scheduler.tickHealth(); await settle();
    h.scheduler.tickHealth(); await settle();
    expect(h.player.muted).toBe(true);
    h.scheduler.tickHealth(); await settle();

    expect({
      trackId: h.player.trackId,
      volume: h.player.volume,
      muted: h.player.muted,
    }).toEqual({ trackId: 3, volume: 72, muted: false });
    expect(h.controller.state).toBe("original_fallback");
    expect([...h.scheduler.timeouts.values()][0]?.milliseconds).toBe(1000);
  });

  it("requires health failures to be consecutive", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    h.clients.clients[0].emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    h.clients.clients[0].healthResults = [false, false, true, false, false];

    for (let index = 0; index < 5; index += 1) {
      h.scheduler.tickHealth();
      await settle();
    }

    expect(h.controller.state).toBe("synchronized");
    expect(h.player.muted).toBe(true);
    expect(h.scheduler.timeouts.size).toBe(0);
  });

  it("restarts once then leaves original audio active after a second crash", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    h.clients.clients[0].emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });

    h.sidecars.exits[0].resolve({ status: 1, stdout: "", stderr: "crash" });
    await settle();
    expect(h.player.muted).toBe(false);
    expect(h.controller.state).toBe("original_fallback");

    h.player.mediaTime = 15;
    h.scheduler.runRestart();
    await settle();
    expect(h.sidecars.starts).toBe(2);
    expect(h.clients.clients[1].sent).toEqual([{
      ...sessionOpen(2),
      media_time: 15,
    }]);

    h.sidecars.exits[1].resolve({ status: 1, stdout: "", stderr: "crash again" });
    await settle();
    expect(h.sidecars.starts).toBe(2);
    expect(h.scheduler.timeouts.size).toBe(0);
    expect(h.player.muted).toBe(false);
    expect(h.controller.state).toBe("original_fallback");
  });

  it("increments generation for relocation and ignores stale readiness", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    const client = h.clients.clients[0];
    client.emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });

    await h.controller.relocate(20);
    expect(client.sent[client.sent.length - 1]).toEqual({
      type: "transport.seek",
      media_time: 20,
      generation_id: 2,
    });
    expect(h.generations).toEqual([2]);
    expect(h.player.paused).toBe(true);
    client.emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    expect(h.player.paused).toBe(true);
    client.emit({
      type: "session.ready",
      playable_start: 20,
      coverage_end: 28,
      generation_id: 2,
    });
    expect(h.player.paused).toBe(false);
  });

  it("reopens changed media with a controller-owned generation", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    const changed = {
      ...sessionOpen(999),
      file_path: "/tmp/next.mkv",
      media_time: 0,
    };

    await h.controller.reopen(changed);

    const sent = h.clients.clients[0].sent;
    expect(sent[sent.length - 1]).toEqual({
      ...changed,
      generation_id: 2,
    });
    expect(h.generations).toEqual([2]);
    expect(h.player.paused).toBe(true);
    expect(h.controller.state).toBe("relocating");
  });

  it("restores the new track and volume after reopening while preserving mute intent", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    h.clients.clients[0].emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    h.player.trackId = 8;
    h.player.volume = 33;

    await h.controller.reopen({
      ...sessionOpen(),
      file_path: "/tmp/next.mkv",
      track_id: 8,
      media_time: 0,
    });
    await h.controller.disable();

    expect({
      trackId: h.player.trackId,
      volume: h.player.volume,
      muted: h.player.muted,
    }).toEqual({ trackId: 8, volume: 33, muted: false });
  });

  it("forwards player telemetry only while a client is active", async () => {
    const h = harness();
    const heartbeat: ClientMessage = {
      type: "player.heartbeat",
      paused: false,
      volume: 72,
      muted: false,
      speed: 1,
      last_time_event_sequence: 1,
      generation_id: 1,
    };

    await h.controller.send(heartbeat);
    await h.controller.enable(sessionOpen());
    await h.controller.send(heartbeat);

    expect(h.clients.clients[0].sent).toEqual([sessionOpen(), heartbeat]);
  });

  it("shutdown cancels recovery and restores the original state", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    h.clients.clients[0].emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });

    await h.controller.disable();

    const sent = h.clients.clients[0].sent;
    expect(sent[sent.length - 1]).toEqual({ type: "service.shutdown" });
    expect(h.clients.clients[0].closed).toBe(true);
    expect(h.player.muted).toBe(false);
    expect(h.controller.state).toBe("off");
    expect(h.scheduler.intervals.size).toBe(0);
    expect(h.scheduler.timeouts.size).toBe(0);
  });

  it("restores original audio before a slow shutdown request completes", async () => {
    const h = harness();
    await h.controller.enable(sessionOpen());
    const client = h.clients.clients[0];
    client.emit({
      type: "session.ready",
      playable_start: 12.5,
      coverage_end: 20.5,
      generation_id: 1,
    });
    client.sendGate = new Deferred<void>();

    const disabling = h.controller.disable();
    await settle();

    expect(h.player.muted).toBe(false);
    expect(h.player.paused).toBe(false);
    expect(h.controller.state).toBe("off");
    client.sendGate.resolve(undefined);
    await disabling;
  });

  it("stays off when a pending launch fails after the user disables", async () => {
    const player = new FakePlayer();
    const scheduler = new FakeScheduler();
    const clients = new FakeClients();
    const launch = new Deferred<SidecarHandle>();
    const sidecars: SidecarManagerPort = {
      start: () => launch.promise,
      removeRendezvousIfMatching: vi.fn(() => true),
    };
    const errors: string[] = [];
    const controller = new SessionController({
      player,
      scheduler,
      sidecars,
      clients,
      onError: (code) => errors.push(code),
    });

    const enabling = controller.enable(sessionOpen());
    await controller.disable();
    launch.reject(new Error("late launch failure"));
    await enabling;

    expect(controller.state).toBe("off");
    expect(errors).toEqual([]);
    expect(clients.clients).toEqual([]);
  });
});
