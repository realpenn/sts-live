export const DEFAULTS = {
  targetLanguage: "zh-Hans" as const,
  targetBufferSeconds: 8,
  japaneseResidualDB: -24,
  voiceMode: "characterized" as const,
  cacheLimitGB: 20,
  transcriptionEnabled: true,
  diagnosticsEnabled: false,
};

export type VoiceMode = "characterized" | "stable";

export type Settings = {
  targetLanguage: "zh-Hans";
  targetBufferSeconds: number;
  japaneseResidualDB: number;
  voiceMode: VoiceMode;
  cacheLimitGB: number;
  transcriptionEnabled: boolean;
  diagnosticsEnabled: boolean;
};

export function clampTargetBufferSeconds(value: unknown): number {
  const number = finiteNumber(value);
  if (number === undefined) return DEFAULTS.targetBufferSeconds;
  return Math.min(15, Math.max(5, number));
}

export function readSettings(values: Record<string, unknown>): Settings {
  const transcriptionEnabled = booleanValue(
    values.transcriptionEnabled,
    DEFAULTS.transcriptionEnabled,
  );
  const requestedVoiceMode = values.voiceMode === "stable"
    ? "stable"
    : DEFAULTS.voiceMode;

  return {
    targetLanguage: DEFAULTS.targetLanguage,
    targetBufferSeconds: clampTargetBufferSeconds(values.targetBufferSeconds),
    japaneseResidualDB: finiteNumber(values.japaneseResidualDB)
      ?? DEFAULTS.japaneseResidualDB,
    voiceMode: !transcriptionEnabled && requestedVoiceMode === "stable"
      ? "characterized"
      : requestedVoiceMode,
    cacheLimitGB: nonnegativeNumber(values.cacheLimitGB) ?? DEFAULTS.cacheLimitGB,
    transcriptionEnabled,
    diagnosticsEnabled: booleanValue(
      values.diagnosticsEnabled,
      DEFAULTS.diagnosticsEnabled,
    ),
  };
}

function finiteNumber(value: unknown): number | undefined {
  if (typeof value === "string" && value.trim() === "") return undefined;
  const number = typeof value === "number" ? value : Number(value);
  return Number.isFinite(number) ? number : undefined;
}

function nonnegativeNumber(value: unknown): number | undefined {
  const number = finiteNumber(value);
  return number !== undefined && number >= 0 ? number : undefined;
}

function booleanValue(value: unknown, fallback: boolean): boolean {
  return typeof value === "boolean" ? value : fallback;
}
