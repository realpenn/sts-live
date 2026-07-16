import {
  decodeServerMessage,
  type ServerMessage,
} from "./protocol";

export type HTTPOpenResponse = {
  client_id: string;
  next_sequence: number;
};

export type HTTPEvent = {
  sequence: number;
  message: ServerMessage;
};

export type HTTPEventBatch = {
  events: HTTPEvent[];
  next_sequence: number;
};

export function decodeHTTPOpenResponse(input: unknown): HTTPOpenResponse {
  const value = asRecord(input);
  const clientID = stringField(value, "client_id");
  if (!isUUID(clientID)) throw new TypeError("client_id must be a UUID");
  const nextSequence = nonnegativeSafeIntegerField(value, "next_sequence");
  return { client_id: clientID.toLowerCase(), next_sequence: nextSequence };
}

export function decodeHTTPEventBatch(input: unknown): HTTPEventBatch {
  const value = asRecord(input);
  if (!Array.isArray(value.events)) throw new TypeError("events must be an array");
  const nextSequence = nonnegativeSafeIntegerField(value, "next_sequence");
  let previous = 0;
  const events = value.events.map((inputEvent): HTTPEvent => {
    const event = asRecord(inputEvent);
    const sequence = positiveSafeIntegerField(event, "sequence");
    if (sequence <= previous) {
      throw new TypeError("event sequence must be strictly increasing");
    }
    previous = sequence;
    return {
      sequence,
      message: decodeServerMessage(event.message),
    };
  });

  if (events.length > 0 && events[events.length - 1].sequence !== nextSequence) {
    throw new TypeError("next_sequence must match the final event sequence");
  }
  return { events, next_sequence: nextSequence };
}

function asRecord(input: unknown): Record<string, unknown> {
  if (typeof input !== "object" || input === null || Array.isArray(input)) {
    throw new TypeError("HTTP payload must be an object");
  }
  return input as Record<string, unknown>;
}

function stringField(value: Record<string, unknown>, field: string): string {
  const result = value[field];
  if (typeof result !== "string") throw new TypeError(`${field} must be a string`);
  return result;
}

function nonnegativeSafeIntegerField(
  value: Record<string, unknown>,
  field: string,
): number {
  const result = value[field];
  if (
    typeof result !== "number"
    || !Number.isSafeInteger(result)
    || result < 0
  ) {
    throw new TypeError(`${field} must be a nonnegative safe integer`);
  }
  return result;
}

function positiveSafeIntegerField(
  value: Record<string, unknown>,
  field: string,
): number {
  const result = nonnegativeSafeIntegerField(value, field);
  if (result === 0) throw new TypeError(`${field} must be positive`);
  return result;
}

function isUUID(value: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
    .test(value);
}
