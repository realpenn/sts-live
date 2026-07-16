import { describe, expect, it } from "vitest";

import { Redactor } from "../src/redactor";

describe("plugin log redaction", () => {
  it("redacts authorization, API keys, token fields, and known secrets", () => {
    const redactor = new Redactor(["raw-secret"]);
    const input = [
      "Authorization: Bearer local-token",
      "x-goog-api-key=gemini-key",
      '{"session_token":"json-token"}',
      "ephemeral-token: short-token",
      "value=raw-secret",
    ].join("\n");

    expect(redactor.redact(input)).toBe([
      "Authorization: Bearer [REDACTED]",
      "x-goog-api-key=[REDACTED]",
      '{"session_token":"[REDACTED]"}',
      "ephemeral-token: [REDACTED]",
      "value=[REDACTED]",
    ].join("\n"));
  });

  it("can add a rendezvous token after process launch", () => {
    const redactor = new Redactor();
    redactor.addSecret("late-secret");
    expect(redactor.redact("late-secret")).toBe("[REDACTED]");
  });
});
