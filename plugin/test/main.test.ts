import { describe, expect, it, vi } from "vitest";

import {
  PluginRuntime,
  setAPIKey,
  type RuntimeBridge,
  type RuntimeController,
} from "../src/main";
import type {
  ClientMessage,
  SessionOpen,
  SessionPhase,
} from "../src/protocol";

function sessionOpen(path = "/tmp/episode.mkv"): SessionOpen {
  return {
    type: "session.open",
    file_path: path,
    track_id: 2,
    media_time: 12.5,
    target_language: "zh-Hans",
    generation_id: 0,
  };
}

class FakeController implements RuntimeController {
  state: SessionPhase = "off";
  readonly enabled: SessionOpen[] = [];
  readonly reopened: SessionOpen[] = [];
  readonly relocated: number[] = [];
  readonly sent: ClientMessage[] = [];
  disableCount = 0;

  async enable(open: SessionOpen) {
    this.enabled.push(open);
    this.state = "prebuffering";
  }
  async disable() {
    this.disableCount += 1;
    this.state = "off";
  }
  async relocate(mediaTime: number) { this.relocated.push(mediaTime); }
  async reopen(open: SessionOpen) { this.reopened.push(open); }
  async send(message: ClientMessage) { this.sent.push(message); }
}

class FakeBridge implements RuntimeBridge {
  startCount = 0;
  stopCount = 0;
  readonly generations: number[] = [];

  start() { this.startCount += 1; }
  stop() { this.stopCount += 1; }
  setGeneration(generation: number) { this.generations.push(generation); }
}

function harness() {
  const controller = new FakeController();
  const bridge = new FakeBridge();
  const preparations = [sessionOpen(), sessionOpen("/tmp/next.mkv")];
  const statuses: string[] = [];
  const osd: string[] = [];
  let mediaTime = 12.5;
  let speed = 1;
  const runtime = new PluginRuntime({
    controller,
    bridge,
    prepareStart: () => preparations.shift(),
    currentMediaTime: () => mediaTime,
    currentSpeed: () => speed,
    onStatusChange: (status) => statuses.push(status),
    showOSD: (message) => osd.push(message),
    refreshMenu: vi.fn(),
  });
  return {
    controller,
    bridge,
    statuses,
    osd,
    runtime,
    setMediaTime: (value: number) => { mediaTime = value; },
    setSpeed: (value: number) => { speed = value; },
  };
}

async function settle(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

describe("Gemini API key menu action", () => {
  it("reports that the local dotenv key was saved", async () => {
    const configureAPIKey = vi.fn(async () => true);
    const showOSD = vi.fn();

    setAPIKey({ configureAPIKey }, showOSD);
    await settle();

    expect(configureAPIKey).toHaveBeenCalledOnce();
    expect(showOSD).toHaveBeenCalledWith("Gemini API Key 已保存到本机 .env");
  });

  it("reports that the local dotenv key was not updated", async () => {
    const configureAPIKey = vi.fn(async () => false);
    const showOSD = vi.fn();

    setAPIKey({ configureAPIKey }, showOSD);
    await settle();

    expect(configureAPIKey).toHaveBeenCalledOnce();
    expect(showOSD).toHaveBeenCalledWith("Gemini API Key 未更新");
  });
});

describe("PluginRuntime", () => {
  it("enables through the controller, starts telemetry, and disables cleanly", async () => {
    const h = harness();

    await h.runtime.toggleEnabled();
    expect(h.controller.enabled).toEqual([sessionOpen()]);
    expect(h.bridge.startCount).toBe(1);
    expect(h.runtime.enabled).toBe(true);
    expect(h.runtime.status).toBe("预缓冲");

    h.runtime.handleStateChange("synchronized");
    expect(h.runtime.status).toBe("同步播放");

    await h.runtime.toggleEnabled();
    expect(h.bridge.stopCount).toBe(1);
    expect(h.controller.disableCount).toBe(1);
    expect(h.runtime.enabled).toBe(false);
    expect(h.runtime.status).toBe("关闭");
  });

  it("routes seek to relocate and other generation boundaries to reopen", async () => {
    const h = harness();
    await h.runtime.toggleEnabled();
    h.setMediaTime(24);

    h.runtime.handleGenerationBoundary("seek");
    await settle();
    h.runtime.handleGenerationBoundary("chapter");
    await settle();
    h.runtime.handleGenerationChange(2);

    expect(h.controller.relocated).toEqual([24]);
    expect(h.controller.reopened).toEqual([sessionOpen("/tmp/next.mkv")]);
    expect(h.bridge.generations).toEqual([2]);
  });

  it("falls back and stops telemetry when playback speed leaves 1x", async () => {
    const h = harness();
    await h.runtime.toggleEnabled();
    h.setSpeed(1.25);

    h.runtime.handlePlayerStateChange();
    await settle();

    expect(h.controller.disableCount).toBe(1);
    expect(h.bridge.stopCount).toBe(1);
    expect(h.runtime.enabled).toBe(false);
    expect(h.osd).toContain("播放速度变化，已恢复日语原声；实时中文配音仅支持 1.0×");
  });

  it("stops telemetry when the sidecar reports the session is off", async () => {
    const h = harness();
    await h.runtime.toggleEnabled();

    h.runtime.handleStateChange("off");

    expect(h.runtime.enabled).toBe(false);
    expect(h.runtime.status).toBe("关闭");
    expect(h.bridge.stopCount).toBe(1);
  });

  it("does not enable when the start gate rejects the current player", async () => {
    const controller = new FakeController();
    const bridge = new FakeBridge();
    const runtime = new PluginRuntime({
      controller,
      bridge,
      prepareStart: () => undefined,
      currentMediaTime: () => 0,
      currentSpeed: () => 1,
      onStatusChange: () => undefined,
      showOSD: () => undefined,
      refreshMenu: () => undefined,
    });

    await runtime.toggleEnabled();

    expect(controller.enabled).toEqual([]);
    expect(bridge.startCount).toBe(0);
    expect(runtime.enabled).toBe(false);
  });
});
