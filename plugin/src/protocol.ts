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

export type ServerMessage = SessionReady;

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
  | "cache_corrupt";

export function decodeClientMessage(input: unknown): ClientMessage {
  const message = asRecord(input);
  const type = stringField(message, "type");

  switch (type) {
    case "session.open":
      stringField(message, "file_path");
      numberField(message, "track_id");
      numberField(message, "media_time");
      if (stringField(message, "target_language") !== "zh-Hans") {
        throw new TypeError("target_language must be zh-Hans");
      }
      numberField(message, "generation_id");
      return message as SessionOpen;
    case "transport.pause":
    case "transport.resume":
    case "transport.seek":
      numberField(message, "media_time");
      numberField(message, "generation_id");
      return message as MediaAnchor;
    case "player.time":
      numberField(message, "time_pos");
      numberField(message, "event_sequence");
      numberField(message, "generation_id");
      return message as PlayerTime;
    case "player.heartbeat":
      booleanField(message, "paused");
      numberField(message, "volume");
      booleanField(message, "muted");
      numberField(message, "speed");
      numberField(message, "last_time_event_sequence");
      numberField(message, "generation_id");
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

  if (type !== "session.ready") {
    throw new TypeError(`Unsupported server message type: ${type}`);
  }

  numberField(message, "playable_start");
  numberField(message, "coverage_end");
  numberField(message, "generation_id");
  return message as SessionReady;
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

function booleanField(message: Record<string, unknown>, field: string): boolean {
  const value = message[field];
  if (typeof value !== "boolean") {
    throw new TypeError(`${field} must be a boolean`);
  }
  return value;
}
