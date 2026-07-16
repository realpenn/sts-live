import { describe, expect, it, vi } from "vitest";

import {
  IINAHTTPHealthProbe,
  IINAHTTPSidecarClientFactory,
  type HTTPPort,
  type HTTPRequestOptions,
  type HTTPResponse,
} from "../src/client";
import {
  decodeHTTPEventBatch,
  decodeHTTPOpenResponse,
} from "../src/http-wire";
import type { Rendezvous, ServerMessage } from "../src/protocol";

const rendezvous: Rendezvous = {
  port: 40_001,
  process_id: 321,
  session_token: "local-secret",
};
const clientID = "123e4567-e89b-12d3-a456-426614174000";

function response(statusCode: number, data: unknown = null): HTTPResponse {
  return {
    statusCode,
    data,
    text: data === null ? "" : JSON.stringify(data),
    reason: "test",
  };
}

function ready(generation: number): ServerMessage {
  return {
    type: "session.ready",
    playable_start: 12,
    coverage_end: 20,
    generation_id: generation,
  };
}

class Deferred<T> {
  readonly promise: Promise<T>;
  resolve!: (value: T) => void;

  constructor() {
    this.promise = new Promise((resolve) => { this.resolve = resolve; });
  }
}

type HTTPCall = {
  method: "GET" | "POST";
  url: string;
  options: HTTPRequestOptions;
};

class FakeHTTP implements HTTPPort {
  readonly calls: HTTPCall[] = [];
  readonly getResponses: Array<Promise<HTTPResponse> | HTTPResponse> = [];
  readonly postResponses: Array<Promise<HTTPResponse> | HTTPResponse> = [];

  async get(url: string, options: HTTPRequestOptions): Promise<HTTPResponse> {
    this.calls.push({ method: "GET", url, options });
    const next = this.getResponses.shift();
    if (next === undefined) return new Promise(() => undefined);
    return next;
  }

  async post(url: string, options: HTTPRequestOptions): Promise<HTTPResponse> {
    this.calls.push({ method: "POST", url, options });
    const next = this.postResponses.shift();
    if (next === undefined) throw new Error("Unexpected POST");
    return next;
  }
}

async function settle(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

describe("HTTP wire decoders", () => {
  it("validates open responses and ordered event batches", () => {
    expect(decodeHTTPOpenResponse({
      client_id: clientID,
      next_sequence: 0,
    })).toEqual({ client_id: clientID, next_sequence: 0 });
    expect(decodeHTTPEventBatch({
      events: [
        { sequence: 1, message: ready(1) },
        { sequence: 2, message: ready(2) },
      ],
      next_sequence: 2,
    }).events.map((event) => event.sequence)).toEqual([1, 2]);

    expect(() => decodeHTTPOpenResponse({
      client_id: "bad\r\nid",
      next_sequence: 0,
    })).toThrow("client_id");
    expect(() => decodeHTTPEventBatch({
      events: [
        { sequence: 2, message: ready(2) },
        { sequence: 1, message: ready(1) },
      ],
      next_sequence: 1,
    })).toThrow("increasing");
  });
});

describe("IINA HTTP sidecar transport", () => {
  it("keeps credentials, client id, and cursor out of every URL", async () => {
    const http = new FakeHTTP();
    const pendingPoll = new Deferred<HTTPResponse>();
    http.postResponses.push(
      response(201, { client_id: clientID, next_sequence: 0 }),
      response(202),
      response(204),
    );
    http.getResponses.push(pendingPoll.promise, response(200, { status: "ok" }));
    const factory = new IINAHTTPSidecarClientFactory(http);
    const client = await factory.connect(rendezvous, {
      onMessage: () => undefined,
      onDisconnect: () => undefined,
    });

    await client.send({ type: "service.shutdown" });
    expect(await client.health()).toBe(true);
    const close = client.close();
    pendingPoll.resolve(response(404));
    await close;

    expect(http.calls.map((call) => call.url)).toEqual([
      "http://127.0.0.1:40001/v1/client/open",
      "http://127.0.0.1:40001/v1/events",
      "http://127.0.0.1:40001/v1/message",
      "http://127.0.0.1:40001/v1/health",
      "http://127.0.0.1:40001/v1/client/close",
    ]);
    expect(http.calls.map((call) => call.url).join(" ")).not.toContain("local-secret");
    expect(http.calls.map((call) => call.url).join(" ")).not.toContain(clientID);
    expect(http.calls.every((call) => (
      call.options.headers.Authorization === "Bearer local-secret"
    ))).toBe(true);
    expect(http.calls.find((call) => call.url.endsWith("/v1/events"))?.options.headers)
      .toMatchObject({
        "X-STS-Client-ID": clientID,
        "X-STS-Event-Cursor": "0",
      });
    expect(http.calls.find((call) => call.url.endsWith("/v1/message"))?.options.headers)
      .toMatchObject({
        "Content-Type": "application/json",
        "X-STS-Client-ID": clientID,
      });
  });

  it("delivers ordered events once and advances the cursor after handling", async () => {
    const http = new FakeHTTP();
    const first = new Deferred<HTTPResponse>();
    const second = new Deferred<HTTPResponse>();
    http.postResponses.push(response(201, { client_id: clientID, next_sequence: 0 }));
    http.getResponses.push(first.promise, second.promise);
    const messages: ServerMessage[] = [];
    const client = await new IINAHTTPSidecarClientFactory(http).connect(rendezvous, {
      onMessage: (message) => messages.push(message),
      onDisconnect: () => undefined,
    });

    first.resolve(response(200, {
      events: [{ sequence: 1, message: ready(1) }],
      next_sequence: 1,
    }));
    await settle();
    second.resolve(response(200, {
      events: [
        { sequence: 1, message: ready(1) },
        { sequence: 2, message: ready(2) },
      ],
      next_sequence: 2,
    }));
    await settle();

    expect(messages).toEqual([ready(1), ready(2)]);
    expect(http.calls.filter((call) => call.url.endsWith("/v1/events"))
      .map((call) => call.options.headers["X-STS-Event-Cursor"]))
      .toEqual(["0", "1", "2"]);
    void client;
  });

  it("replays a message when its handler fails before cursor advancement", async () => {
    const http = new FakeHTTP();
    http.postResponses.push(response(201, { client_id: clientID, next_sequence: 0 }));
    http.getResponses.push(
      response(200, {
        events: [{ sequence: 1, message: ready(1) }],
        next_sequence: 1,
      }),
      response(200, {
        events: [{ sequence: 1, message: ready(1) }],
        next_sequence: 1,
      }),
    );
    let attempts = 0;
    await new IINAHTTPSidecarClientFactory(http).connect(rendezvous, {
      onMessage: () => {
        attempts += 1;
        if (attempts === 1) throw new Error("handler failed");
      },
      onDisconnect: () => undefined,
    });
    await settle();

    expect(attempts).toBe(2);
    expect(http.calls.filter((call) => call.url.endsWith("/v1/events"))
      .map((call) => call.options.headers["X-STS-Event-Cursor"]))
      .toEqual(["0", "0", "1"]);
  });

  it("notifies disconnect exactly once after three polling failures", async () => {
    const http = new FakeHTTP();
    http.postResponses.push(response(201, { client_id: clientID, next_sequence: 0 }));
    http.getResponses.push(response(500), response(500), response(500), response(500));
    const onDisconnect = vi.fn();

    await new IINAHTTPSidecarClientFactory(http).connect(rendezvous, {
      onMessage: () => undefined,
      onDisconnect,
    });
    await vi.waitFor(() => {
      expect(onDisconnect).toHaveBeenCalledTimes(1);
    });

    expect(http.calls.filter((call) => call.url.endsWith("/v1/events"))).toHaveLength(3);
  });

  it("serializes control POSTs in call order", async () => {
    const http = new FakeHTTP();
    const pendingPoll = new Deferred<HTTPResponse>();
    const firstSend = new Deferred<HTTPResponse>();
    http.postResponses.push(
      response(201, { client_id: clientID, next_sequence: 0 }),
      firstSend.promise,
      response(202),
    );
    http.getResponses.push(pendingPoll.promise);
    const client = await new IINAHTTPSidecarClientFactory(http).connect(rendezvous, {
      onMessage: () => undefined,
      onDisconnect: () => undefined,
    });

    const first = client.send({
      type: "player.time",
      time_pos: 1,
      event_sequence: 1,
      generation_id: 1,
    });
    const second = client.send({
      type: "player.time",
      time_pos: 2,
      event_sequence: 2,
      generation_id: 1,
    });
    await settle();
    expect(http.calls.filter((call) => call.url.endsWith("/v1/message"))).toHaveLength(1);

    firstSend.resolve(response(202));
    await Promise.all([first, second]);
    expect(http.calls.filter((call) => call.url.endsWith("/v1/message"))
      .map((call) => call.options.data)).toEqual([
        {
          type: "player.time",
          time_pos: 1,
          event_sequence: 1,
          generation_id: 1,
        },
        {
          type: "player.time",
          time_pos: 2,
          event_sequence: 2,
          generation_id: 1,
        },
      ]);
  });

  it("performs an independent authenticated health request", async () => {
    const http = new FakeHTTP();
    http.getResponses.push(response(200, { status: "ok" }), response(401));
    const probe = new IINAHTTPHealthProbe(http);

    expect(await probe.check(rendezvous)).toBe(true);
    expect(await probe.check(rendezvous)).toBe(false);
    expect(http.calls.map((call) => call.options.headers.Authorization)).toEqual([
      "Bearer local-secret",
      "Bearer local-secret",
    ]);
  });
});
