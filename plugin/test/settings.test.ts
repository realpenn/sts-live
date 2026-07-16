import { describe, expect, it } from "vitest";

import {
  DEFAULTS,
  clampTargetBufferSeconds,
  readSettings,
} from "../src/settings";

describe("plugin settings", () => {
  it("defines the approved defaults", () => {
    expect(DEFAULTS).toEqual({
      targetLanguage: "zh-Hans",
      targetBufferSeconds: 8,
      japaneseResidualDB: -24,
      voiceMode: "characterized",
      cacheLimitGB: 20,
      transcriptionEnabled: true,
      diagnosticsEnabled: false,
    });
  });

  it("clamps the target buffer to the 5-15 second contract", () => {
    expect(clampTargetBufferSeconds(2)).toBe(5);
    expect(clampTargetBufferSeconds(9.5)).toBe(9.5);
    expect(clampTargetBufferSeconds(30)).toBe(15);
    expect(clampTargetBufferSeconds(Number.NaN)).toBe(8);
  });

  it("sanitizes persisted preferences and disables stable voice without transcripts", () => {
    expect(readSettings({
      targetBufferSeconds: "12",
      japaneseResidualDB: "-18",
      voiceMode: "stable",
      cacheLimitGB: "40",
      transcriptionEnabled: false,
      diagnosticsEnabled: true,
    })).toEqual({
      targetLanguage: "zh-Hans",
      targetBufferSeconds: 12,
      japaneseResidualDB: -18,
      voiceMode: "characterized",
      cacheLimitGB: 40,
      transcriptionEnabled: false,
      diagnosticsEnabled: true,
    });
  });

  it("falls back for invalid numeric and enum values", () => {
    expect(readSettings({
      japaneseResidualDB: "loud",
      voiceMode: "random",
      cacheLimitGB: -1,
    })).toEqual(DEFAULTS);
  });
});
