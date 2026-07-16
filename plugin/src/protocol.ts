export type SessionOpen = {
  type: "session.open";
  file_path: string;
  track_id: number;
  media_time: number;
  target_language: "zh-Hans";
  generation_id: number;
};

export type MediaAnchor = {
  type: "transport.pause" | "transport.resume" | "transport.seek";
  media_time: number;
  generation_id: number;
};

export type PlayerTime = {
  type: "player.time";
  time_pos: number;
  event_sequence: number;
  generation_id: number;
};

export type PlayerHeartbeat = {
  type: "player.heartbeat";
  paused: boolean;
  volume: number;
  muted: boolean;
  speed: number;
  last_time_event_sequence: number;
  generation_id: number;
};

export type ClientMessage =
  | SessionOpen
  | MediaAnchor
  | PlayerTime
  | PlayerHeartbeat
  | { type: "service.shutdown" };

export type SessionReady = {
  type: "session.ready";
  playable_start: number;
  coverage_end: number;
  generation_id: number;
};

export type SessionPhase =
  | "off"
  | "connecting"
  | "prebuffering"
  | "synchronized"
  | "user_paused"
  | "relocating"
  | "protection_paused"
  | "original_fallback";

export type SessionStateMessage = {
  type: "session.state";
  state: SessionPhase;
  buffer_seconds: number;
  degradation_reason: StableError | null;
};

export type SessionErrorMessage = {
  type: "session.error";
  code: StableError;
  retryable: boolean;
  user_message: string;
};

export type ServerMessage =
  | SessionStateMessage
  | SessionReady
  | SessionErrorMessage;

export type Rendezvous = {
  port: number;
  process_id: number;
  session_token: string;
};

export type StableError =
  | "unsupported_source"
  | "non_japanese_track"
  | "unsupported_speed"
  | "sidecar_unavailable"
  | "decode_failed"
  | "model_gate_failed"
  | "authentication_failed"
  | "translation_unavailable"
  | "cache_corrupt"
  | "session_in_use";

export function decodeRendezvous(input: unknown): Rendezvous {
  const value = asRecord(input);
  const port = positiveSafeIntegerField(value, "port");
  if (port > 65_535) throw new TypeError("port must fit UInt16");
  const processID = positiveSafeIntegerField(value, "process_id");
  if (processID > 2_147_483_647) {
    throw new TypeError("process_id must fit Int32");
  }
  const sessionToken = stringField(value, "session_token");
  if (
    sessionToken.length === 0
    || sessionToken.length > 1024
    || /[\u0000-\u0020\u007f]/.test(sessionToken)
  ) {
    throw new TypeError("session_token must be a nonempty header-safe token");
  }
  return { port, process_id: processID, session_token: sessionToken };
}

export function decodeClientMessage(input: unknown): ClientMessage {
  const message = asRecord(input);
  const type = stringField(message, "type");

  switch (type) {
    case "session.open":
      stringField(message, "file_path");
      nonnegativeSafeIntegerField(message, "track_id");
      numberField(message, "media_time");
      if (stringField(message, "target_language") !== "zh-Hans") {
        throw new TypeError("target_language must be zh-Hans");
      }
      nonnegativeSafeIntegerField(message, "generation_id");
      return message as SessionOpen;
    case "transport.pause":
    case "transport.resume":
    case "transport.seek":
      numberField(message, "media_time");
      nonnegativeSafeIntegerField(message, "generation_id");
      return message as MediaAnchor;
    case "player.time":
      numberField(message, "time_pos");
      nonnegativeSafeIntegerField(message, "event_sequence");
      nonnegativeSafeIntegerField(message, "generation_id");
      return message as PlayerTime;
    case "player.heartbeat":
      booleanField(message, "paused");
      numberField(message, "volume");
      booleanField(message, "muted");
      numberField(message, "speed");
      nonnegativeSafeIntegerField(message, "last_time_event_sequence");
      nonnegativeSafeIntegerField(message, "generation_id");
      return message as PlayerHeartbeat;
    case "service.shutdown":
      return message as { type: "service.shutdown" };
    default:
      throw new TypeError(`Unsupported client message type: ${type}`);
  }
}

export function decodeServerMessage(input: unknown): ServerMessage {
  const message = asRecord(input);
  const type = stringField(message, "type");

  switch (type) {
    case "session.state": {
      sessionPhaseField(message, "state");
      numberField(message, "buffer_seconds");
      const reason = message.degradation_reason;
      if (reason !== null && !isStableError(reason)) {
        throw new TypeError("degradation_reason must be a stable error or null");
      }
      return message as SessionStateMessage;
    }
    case "session.ready":
      numberField(message, "playable_start");
      numberField(message, "coverage_end");
      nonnegativeSafeIntegerField(message, "generation_id");
      return message as SessionReady;
    case "session.error":
      stableErrorField(message, "code");
      booleanField(message, "retryable");
      stringField(message, "user_message");
      return message as SessionErrorMessage;
    default:
      throw new TypeError(`Unsupported server message type: ${type}`);
  }
}

function asRecord(input: unknown): Record<string, unknown> {
  if (typeof input !== "object" || input === null || Array.isArray(input)) {
    throw new TypeError("Protocol message must be an object");
  }
  return input as Record<string, unknown>;
}

function stringField(message: Record<string, unknown>, field: string): string {
  const value = message[field];
  if (typeof value !== "string") {
    throw new TypeError(`${field} must be a string`);
  }
  return value;
}

function numberField(message: Record<string, unknown>, field: string): number {
  const value = message[field];
  if (typeof value !== "number" || !Number.isFinite(value)) {
    throw new TypeError(`${field} must be a finite number`);
  }
  return value;
}

function nonnegativeSafeIntegerField(
  message: Record<string, unknown>,
  field: string,
): number {
  const value = message[field];
  if (
    typeof value !== "number"
    || !Number.isSafeInteger(value)
    || value < 0
  ) {
    throw new TypeError(`${field} must be a nonnegative safe integer`);
  }
  return value;
}

function positiveSafeIntegerField(
  message: Record<string, unknown>,
  field: string,
): number {
  const value = nonnegativeSafeIntegerField(message, field);
  if (value === 0) throw new TypeError(`${field} must be positive`);
  return value;
}

function booleanField(message: Record<string, unknown>, field: string): boolean {
  const value = message[field];
  if (typeof value !== "boolean") {
    throw new TypeError(`${field} must be a boolean`);
  }
  return value;
}

const sessionPhases = new Set<SessionPhase>([
  "off",
  "connecting",
  "prebuffering",
  "synchronized",
  "user_paused",
  "relocating",
  "protection_paused",
  "original_fallback",
]);

function sessionPhaseField(
  message: Record<string, unknown>,
  field: string,
): SessionPhase {
  const value = stringField(message, field);
  if (!sessionPhases.has(value as SessionPhase)) {
    throw new TypeError(`${field} must be a supported session phase`);
  }
  return value as SessionPhase;
}

const stableErrors = new Set<StableError>([
  "unsupported_source",
  "non_japanese_track",
  "unsupported_speed",
  "sidecar_unavailable",
  "decode_failed",
  "model_gate_failed",
  "authentication_failed",
  "translation_unavailable",
  "cache_corrupt",
  "session_in_use",
]);

function isStableError(value: unknown): value is StableError {
  return typeof value === "string" && stableErrors.has(value as StableError);
}

function stableErrorField(
  message: Record<string, unknown>,
  field: string,
): StableError {
  const value = message[field];
  if (!isStableError(value)) {
    throw new TypeError(`${field} must be a stable error`);
  }
  return value;
}
