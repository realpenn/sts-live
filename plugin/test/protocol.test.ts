import { describe, expect, it } from "vitest";

import playerHeartbeat from "../../Fixtures/protocol/player-heartbeat.json";
import sessionError from "../../Fixtures/protocol/session-error.json";
import sessionOpen from "../../Fixtures/protocol/session-open.json";
import sessionReady from "../../Fixtures/protocol/session-ready.json";
import sessionState from "../../Fixtures/protocol/session-state.json";
import {
  decodeClientMessage,
  decodeServerMessage,
} from "../src/protocol";

describe("protocol fixtures", () => {
  it("decodes session.open", () => {
    expect(decodeClientMessage(sessionOpen)).toEqual(sessionOpen);
  });

  it("decodes player.heartbeat", () => {
    expect(decodeClientMessage(playerHeartbeat)).toEqual(playerHeartbeat);
  });

  it("decodes session.ready", () => {
    expect(decodeServerMessage(sessionReady)).toEqual(sessionReady);
  });

  it("decodes session.state", () => {
    expect(decodeServerMessage(sessionState)).toEqual(sessionState);
  });

  it("requires an explicit degradation_reason field", () => {
    const { degradation_reason: _, ...missingReason } = sessionState;

    expect(() => decodeServerMessage(missingReason)).toThrow(
      "degradation_reason must be a stable error or null",
    );
  });

  it("decodes session.error", () => {
    expect(decodeServerMessage(sessionError)).toEqual(sessionError);
  });

  it("rejects unknown message types", () => {
    expect(() => decodeClientMessage({ type: "transport.warp" })).toThrow(
      "Unsupported client message type",
    );
  });

  it("rejects unsupported target languages", () => {
    expect(() => decodeClientMessage({
      ...sessionOpen,
      target_language: "en-US",
    })).toThrow("target_language must be zh-Hans");
  });

  it("rejects generation IDs outside the shared UInt64-safe subset", () => {
    expect(() => decodeClientMessage({
      ...sessionOpen,
      generation_id: -1,
    })).toThrow("generation_id must be a nonnegative safe integer");
    expect(() => decodeClientMessage({
      ...sessionOpen,
      generation_id: 1.5,
    })).toThrow("generation_id must be a nonnegative safe integer");
    expect(() => decodeClientMessage({
      ...sessionOpen,
      generation_id: Number.MAX_SAFE_INTEGER + 1,
    })).toThrow("generation_id must be a nonnegative safe integer");
  });
});
