import { describe, expect, it } from "vitest";

import { PLUGIN_VERSION } from "../src/version";

describe("plugin version", () => {
  it("matches the IINA package version", () => {
    expect(PLUGIN_VERSION).toBe("0.1.0");
  });
});
