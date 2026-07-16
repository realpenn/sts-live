import { describe, expect, it } from "vitest";

import playerHeartbeat from "../../Fixtures/protocol/player-heartbeat.json";
import sessionOpen from "../../Fixtures/protocol/session-open.json";
import sessionReady from "../../Fixtures/protocol/session-ready.json";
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

  it("rejects unknown message types", () => {
    expect(() => decodeClientMessage({ type: "transport.warp" })).toThrow(
      "Unsupported client message type",
    );
  });
});
