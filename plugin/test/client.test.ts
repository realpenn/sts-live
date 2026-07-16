import { describe, expect, it } from "vitest";

import { authorizationHeader } from "../src/client";
import { decodeRendezvous } from "../src/protocol";

describe("authenticated sidecar client contract", () => {
  it("places the session token only in the Authorization header", () => {
    expect(authorizationHeader({
      port: 40_001,
      process_id: 321,
      session_token: "local-secret",
    })).toEqual({ Authorization: "Bearer local-secret" });
  });

  it("validates rendezvous values at the trust boundary", () => {
    expect(decodeRendezvous({
      port: 40_001,
      process_id: 321,
      session_token: "local-secret",
    })).toEqual({
      port: 40_001,
      process_id: 321,
      session_token: "local-secret",
    });
    expect(() => decodeRendezvous({
      port: 0,
      process_id: 321,
      session_token: "local-secret",
    })).toThrow("port must be positive");
    expect(() => decodeRendezvous({
      port: 40_001,
      process_id: 321,
      session_token: "token\r\nInjected: yes",
    })).toThrow("header-safe");
  });
});
