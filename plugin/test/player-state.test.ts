import { describe, expect, it, vi } from "vitest";

import type { ClientMessage } from "../src/protocol";
import {
  PlayerStateBridge,
  captureOriginalAudio,
  makeSessionOpen,
  restoreOriginalAudio,
  validateStart,
  type AudioControl,
  type EventSource,
  type PlayerSnapshotSource,
  type RepeatingTimer,
} from "../src/player-state";

function startSnapshot(overrides: Record<string, unknown> = {}) {
  return {
    url: "file:///tmp/%E3%82%A2%E3%83%8B%E3%83%A1.mkv",
    speed: 1,
    mediaTime: 12.5,
    track: { id: 2, lang: "jpn", title: "Japanese" },
    ...overrides,
  };
}

class FakeAudio implements AudioControl {
  constructor(
    private trackId: number | null,
    private volume: number,
    private muted: boolean,
  ) {}

  getTrackId() { return this.trackId; }
  getVolume() { return this.volume; }
  isMuted() { return this.muted; }
  setTrackId(value: number | null) { this.trackId = value; }
  setVolume(value: number) { this.volume = value; }
  setMuted(value: boolean) { this.muted = value; }
  snapshot() { return { trackId: this.trackId, volume: this.volume, muted: this.muted }; }
}

class FakeEvents implements EventSource {
  private nextId = 0;
  private handlers = new Map<string, Map<string, () => void>>();

  on(event: string, callback: () => void): string {
    const id = String(this.nextId++);
    const handlers = this.handlers.get(event) ?? new Map<string, () => void>();
    handlers.set(id, callback);
    this.handlers.set(event, handlers);
    return id;
  }

  off(event: string, id: string): void {
    this.handlers.get(event)?.delete(id);
  }

  emit(event: string): void {
    for (const callback of this.handlers.get(event)?.values() ?? []) callback();
  }
}

class FakeTimer implements RepeatingTimer {
  private callback: (() => void) | undefined;
  interval: number | undefined;

  setInterval(callback: () => void, milliseconds: number): string {
    this.callback = callback;
    this.interval = milliseconds;
    return "timer-1";
  }

  clearInterval(id: string): void {
    if (id === "timer-1") this.callback = undefined;
  }

  tick(): void {
    this.callback?.();
  }
}

describe("player start gate", () => {
  it("accepts a local Japanese track and creates a validated session.open", () => {
    const snapshot = startSnapshot();

    expect(validateStart(snapshot, false)).toEqual({
      ok: true,
      filePath: "/tmp/アニメ.mkv",
      trackId: 2,
      mediaTime: 12.5,
    });
    expect(makeSessionOpen(snapshot, false, 7)).toEqual({
      type: "session.open",
      file_path: "/tmp/アニメ.mkv",
      track_id: 2,
      media_time: 12.5,
      target_language: "zh-Hans",
      generation_id: 7,
    });
  });

  it("rejects network sources and non-1x playback", () => {
    expect(validateStart(startSnapshot({ url: "https://example.test/a.mkv" }), false))
      .toEqual({ ok: false, code: "unsupported_source" });
    expect(validateStart(startSnapshot({ speed: 1.25 }), false))
      .toEqual({ ok: false, code: "unsupported_speed" });
  });

  it("blocks missing language metadata until explicit confirmation", () => {
    const snapshot = startSnapshot({ track: { id: 2 } });

    expect(validateStart(snapshot, false)).toEqual({
      ok: false,
      code: "non_japanese_track",
    });
    expect(validateStart(snapshot, true).ok).toBe(true);
  });

  it("only accepts the exact ja and jpn language tags automatically", () => {
    expect(validateStart(startSnapshot({ track: { id: 2, lang: "JA" } }), false).ok)
      .toBe(true);
    expect(validateStart(startSnapshot({ track: { id: 2, lang: "en" } }), false))
      .toEqual({ ok: false, code: "non_japanese_track" });
  });
});

describe("original audio recovery", () => {
  it("restores the exact original audio state", () => {
    const audio = new FakeAudio(3, 72, false);
    const saved = captureOriginalAudio(audio);

    audio.setTrackId(5);
    audio.setVolume(18);
    audio.setMuted(true);
    restoreOriginalAudio(audio, saved);

    expect(audio.snapshot()).toEqual({ trackId: 3, volume: 72, muted: false });
  });
});

describe("player telemetry", () => {
  it("sends event-driven time anchors and an independent one-second heartbeat", () => {
    const events = new FakeEvents();
    const timer = new FakeTimer();
    const sent: ClientMessage[] = [];
    const snapshot: PlayerSnapshotSource = {
      mediaTime: () => 21.25,
      paused: () => false,
      volume: () => 64,
      muted: () => true,
      speed: () => 1,
    };
    const bridge = new PlayerStateBridge({
      events,
      timer,
      snapshot,
      generation: 4,
      send: (message) => sent.push(message),
    });

    bridge.start();
    events.emit("mpv.time-pos.changed");
    events.emit("mpv.time-pos.changed");
    timer.tick();

    expect(timer.interval).toBe(1000);
    expect(sent).toEqual([
      { type: "player.time", time_pos: 21.25, event_sequence: 1, generation_id: 4 },
      { type: "player.time", time_pos: 21.25, event_sequence: 2, generation_id: 4 },
      {
        type: "player.heartbeat",
        paused: false,
        volume: 64,
        muted: true,
        speed: 1,
        last_time_event_sequence: 2,
        generation_id: 4,
      },
    ]);
  });

  it("reports file, audio-track, chapter, and seek boundaries to the controller", () => {
    const events = new FakeEvents();
    const timer = new FakeTimer();
    const onGenerationBoundary = vi.fn();
    const send = vi.fn();
    const bridge = new PlayerStateBridge({
      events,
      timer,
      snapshot: {
        mediaTime: () => 0,
        paused: () => true,
        volume: () => 50,
        muted: () => false,
        speed: () => 1,
      },
      generation: 10,
      send,
      onGenerationBoundary,
    });

    bridge.start();
    events.emit("iina.file-loaded");
    events.emit("mpv.aid.changed");
    events.emit("mpv.chapter.changed");
    events.emit("mpv.seek");

    expect(onGenerationBoundary.mock.calls).toEqual([
      ["file"],
      ["audio-track"],
      ["chapter"],
      ["seek"],
    ]);
    expect(bridge.currentGeneration).toBe(10);
    expect(send).not.toHaveBeenCalledWith(expect.objectContaining({
      type: "transport.seek",
    }));

    bridge.setGeneration(14);
    expect(bridge.currentGeneration).toBe(14);
  });

  it("unsubscribes and stops heartbeats", () => {
    const events = new FakeEvents();
    const timer = new FakeTimer();
    const send = vi.fn();
    const bridge = new PlayerStateBridge({
      events,
      timer,
      snapshot: {
        mediaTime: () => 0,
        paused: () => true,
        volume: () => 50,
        muted: () => false,
        speed: () => 1,
      },
      generation: 1,
      send,
    });

    bridge.start();
    bridge.stop();
    events.emit("mpv.time-pos.changed");
    timer.tick();

    expect(send).not.toHaveBeenCalled();
  });
});
