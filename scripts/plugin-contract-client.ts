import { readFile } from "node:fs/promises";

import {
  IINAHTTPSidecarClientFactory,
  type HTTPPort,
  type HTTPRequestOptions,
  type HTTPResponse,
} from "../plugin/src/client";
import {
  decodeRendezvous,
  type ServerMessage,
} from "../plugin/src/protocol";

type ContractScenario = {
  initial_media_time: number;
  initial_generation_id: number;
  seek_media_time: number;
  seek_generation_id: number;
  target_buffer_seconds: number;
};

class FetchHTTPPort implements HTTPPort {
  get(url: string, options: HTTPRequestOptions): Promise<HTTPResponse> {
    return this.request("GET", url, options);
  }

  post(url: string, options: HTTPRequestOptions): Promise<HTTPResponse> {
    return this.request("POST", url, options);
  }

  private async request(
    method: "GET" | "POST",
    url: string,
    options: HTTPRequestOptions,
  ): Promise<HTTPResponse> {
    const hasJSONBody = method === "POST" && url.endsWith("/v1/message");
    const response = await fetch(url, {
      method,
      headers: options.headers,
      body: hasJSONBody ? JSON.stringify(options.data) : undefined,
    });
    const text = await response.text();
    let data: unknown = null;
    if (text.length > 0) {
      try { data = JSON.parse(text) as unknown; } catch { data = null; }
    }
    return {
      text,
      data,
      statusCode: response.status,
      reason: response.statusText,
    };
  }
}

class MessageCollector {
  private readonly messages: ServerMessage[] = [];
  private readonly waiters: Array<{
    generation: number;
    resolve(message: Extract<ServerMessage, { type: "session.ready" }>): void;
    reject(error: Error): void;
  }> = [];

  receive(message: ServerMessage): void {
    this.messages.push(message);
    this.resolveWaiters();
  }

  waitForReady(
    generation: number,
  ): Promise<Extract<ServerMessage, { type: "session.ready" }>> {
    const existing = this.ready(generation);
    if (existing !== undefined) return Promise.resolve(existing);
    return new Promise((resolve, reject) => {
      const waiter = { generation, resolve, reject };
      this.waiters.push(waiter);
      setTimeout(() => {
        const index = this.waiters.indexOf(waiter);
        if (index >= 0) {
          this.waiters.splice(index, 1);
          reject(new Error("timed out waiting for session.ready"));
        }
      }, 5_000);
    });
  }

  requireStateBeforeReady(state: string, generation: number): void {
    const readyIndex = this.messages.findIndex((message) => (
      message.type === "session.ready" && message.generation_id === generation
    ));
    const stateIndex = this.messages.findIndex((message) => (
      message.type === "session.state" && message.state === state
    ));
    if (stateIndex < 0 || readyIndex < 0 || stateIndex >= readyIndex) {
      throw new Error(`${state} must arrive before session.ready`);
    }
  }

  fail(error: Error): void {
    for (const waiter of this.waiters.splice(0)) waiter.reject(error);
  }

  private ready(
    generation: number,
  ): Extract<ServerMessage, { type: "session.ready" }> | undefined {
    return this.messages.find((message): message is Extract<
      ServerMessage,
      { type: "session.ready" }
    > => message.type === "session.ready" && message.generation_id === generation);
  }

  private resolveWaiters(): void {
    for (let index = this.waiters.length - 1; index >= 0; index -= 1) {
      const waiter = this.waiters[index];
      const message = this.ready(waiter.generation);
      if (message === undefined) continue;
      this.waiters.splice(index, 1);
      waiter.resolve(message);
    }
  }
}

async function main(): Promise<void> {
  const [rendezvousPath, scenarioPath] = process.argv.slice(2);
  if (rendezvousPath === undefined || scenarioPath === undefined) {
    throw new Error("expected rendezvous and scenario paths");
  }
  const rendezvous = decodeRendezvous(JSON.parse(await readFile(rendezvousPath, "utf8")));
  const scenario = JSON.parse(
    await readFile(scenarioPath, "utf8"),
  ) as ContractScenario;
  requireScenario(scenario);

  const collector = new MessageCollector();
  const client = await new IINAHTTPSidecarClientFactory(new FetchHTTPPort()).connect(
    rendezvous,
    {
      onMessage: (message) => collector.receive(message),
      onDisconnect: () => collector.fail(new Error("sidecar disconnected early")),
    },
  );

  await client.send({
    type: "session.open",
    file_path: "/tmp/contract-episode.mkv",
    track_id: 2,
    media_time: scenario.initial_media_time,
    target_language: "zh-Hans",
    generation_id: scenario.initial_generation_id,
  });
  const initialReady = await collector.waitForReady(scenario.initial_generation_id);
  requireCoverage(
    initialReady,
    scenario.initial_media_time,
    scenario.target_buffer_seconds,
  );
  collector.requireStateBeforeReady("prebuffering", scenario.initial_generation_id);

  await client.send({
    type: "transport.seek",
    media_time: scenario.seek_media_time,
    generation_id: scenario.seek_generation_id,
  });
  const seekReady = await collector.waitForReady(scenario.seek_generation_id);
  requireCoverage(seekReady, scenario.seek_media_time, scenario.target_buffer_seconds);
  collector.requireStateBeforeReady("relocating", scenario.seek_generation_id);

  await client.send({ type: "service.shutdown" });
  try { await client.close(); } catch { /* sidecar may finish before close */ }
}

function requireScenario(value: ContractScenario): void {
  for (const field of [
    "initial_media_time",
    "initial_generation_id",
    "seek_media_time",
    "seek_generation_id",
    "target_buffer_seconds",
  ] as const) {
    if (typeof value[field] !== "number" || !Number.isFinite(value[field])) {
      throw new Error("contract scenario contains an invalid number");
    }
  }
}

function requireCoverage(
  message: Extract<ServerMessage, { type: "session.ready" }>,
  mediaTime: number,
  targetBufferSeconds: number,
): void {
  if (
    message.playable_start !== mediaTime
    || message.coverage_end !== mediaTime + targetBufferSeconds
  ) {
    throw new Error("session.ready coverage does not match the shared scenario");
  }
}

main().catch((error: unknown) => {
  const message = error instanceof Error ? error.message : "contract client failed";
  console.error(message);
  process.exitCode = 1;
});
