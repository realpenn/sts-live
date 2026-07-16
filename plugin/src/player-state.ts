import type {
  ClientMessage,
  PlayerHeartbeat,
  PlayerTime,
  SessionOpen,
  StableError,
} from "./protocol";

export type TrackSnapshot = {
  id: number;
  lang?: string | null;
  title?: string | null;
};

export type StartSnapshot = {
  url: string;
  speed: number;
  mediaTime?: number | null;
  track: TrackSnapshot | null;
};

export type StartValidation =
  | { ok: true; filePath: string; trackId: number; mediaTime: number }
  | {
    ok: false;
    code: Extract<
      StableError,
      "unsupported_source" | "non_japanese_track" | "unsupported_speed"
    >;
  };

export type OriginalAudioState = {
  trackId: number | null;
  volume: number;
  muted: boolean;
};

export interface AudioControl {
  getTrackId(): number | null;
  getVolume(): number;
  isMuted(): boolean;
  setTrackId(value: number | null): void;
  setVolume(value: number): void;
  setMuted(value: boolean): void;
}

export interface PlayerSnapshotSource {
  mediaTime(): number;
  paused(): boolean;
  volume(): number;
  muted(): boolean;
  speed(): number;
}

export interface EventSource {
  on(event: string, callback: () => void): string;
  off(event: string, id: string): void;
}

export interface RepeatingTimer {
  setInterval(callback: () => void, milliseconds: number): string;
  clearInterval(id: string): void;
}

export type GenerationBoundary = "file" | "audio-track" | "chapter" | "seek";

export type PlayerStateBridgeOptions = {
  events: EventSource;
  timer: RepeatingTimer;
  snapshot: PlayerSnapshotSource;
  generation: number;
  send(message: ClientMessage): void;
  onGenerationChange?: (
    generation: number,
    boundary: GenerationBoundary,
  ) => void;
  onPlayerStateChange?: () => void;
};

export function validateStart(
  snapshot: StartSnapshot,
  explicitlyConfirmedJapanese: boolean,
): StartValidation {
  const filePath = localFilePath(snapshot.url);
  if (filePath === undefined) {
    return { ok: false, code: "unsupported_source" };
  }
  if (snapshot.speed !== 1) {
    return { ok: false, code: "unsupported_speed" };
  }
  if (
    snapshot.track === null
    || !Number.isSafeInteger(snapshot.track.id)
    || snapshot.track.id < 0
  ) {
    return { ok: false, code: "non_japanese_track" };
  }

  const language = snapshot.track.lang?.trim().toLowerCase();
  if (!explicitlyConfirmedJapanese && language !== "ja" && language !== "jpn") {
    return { ok: false, code: "non_japanese_track" };
  }

  const mediaTime = snapshot.mediaTime ?? 0;
  return {
    ok: true,
    filePath,
    trackId: snapshot.track.id,
    mediaTime: Number.isFinite(mediaTime) && mediaTime >= 0 ? mediaTime : 0,
  };
}

export function makeSessionOpen(
  snapshot: StartSnapshot,
  explicitlyConfirmedJapanese: boolean,
  generation: number,
): SessionOpen {
  const validated = validateStart(snapshot, explicitlyConfirmedJapanese);
  if (!validated.ok) throw new StartGateError(validated.code);
  requireSafeCounter(generation, "generation");

  return {
    type: "session.open",
    file_path: validated.filePath,
    track_id: validated.trackId,
    media_time: validated.mediaTime,
    target_language: "zh-Hans",
    generation_id: generation,
  };
}

export class StartGateError extends Error {
  constructor(readonly code: StableError) {
    super(code);
    this.name = "StartGateError";
  }
}

export function captureOriginalAudio(audio: AudioControl): OriginalAudioState {
  return {
    trackId: audio.getTrackId(),
    volume: audio.getVolume(),
    muted: audio.isMuted(),
  };
}

export function restoreOriginalAudio(
  audio: AudioControl,
  original: OriginalAudioState,
): void {
  audio.setTrackId(original.trackId);
  audio.setVolume(original.volume);
  audio.setMuted(original.muted);
}

export function makePlayerTime(
  timePosition: number,
  eventSequence: number,
  generation: number,
): PlayerTime {
  requireFinite(timePosition, "time position");
  requireSafeCounter(eventSequence, "event sequence");
  requireSafeCounter(generation, "generation");
  return {
    type: "player.time",
    time_pos: timePosition,
    event_sequence: eventSequence,
    generation_id: generation,
  };
}

export function makeHeartbeat(
  snapshot: PlayerSnapshotSource,
  lastTimeEventSequence: number,
  generation: number,
): PlayerHeartbeat {
  const volume = snapshot.volume();
  const speed = snapshot.speed();
  requireFinite(volume, "volume");
  requireFinite(speed, "speed");
  requireSafeCounter(lastTimeEventSequence, "last time event sequence");
  requireSafeCounter(generation, "generation");

  return {
    type: "player.heartbeat",
    paused: snapshot.paused(),
    volume,
    muted: snapshot.muted(),
    speed,
    last_time_event_sequence: lastTimeEventSequence,
    generation_id: generation,
  };
}

export class PlayerStateBridge {
  private generation: number;
  private timeEventSequence = 0;
  private registrations: Array<{ event: string; id: string }> = [];
  private heartbeatTimer: string | undefined;

  constructor(private readonly options: PlayerStateBridgeOptions) {
    requireSafeCounter(options.generation, "generation");
    this.generation = options.generation;
  }

  get currentGeneration(): number {
    return this.generation;
  }

  start(): void {
    if (this.heartbeatTimer !== undefined || this.registrations.length > 0) return;

    this.subscribe("mpv.time-pos.changed", () => this.sendTimeAnchor());
    this.subscribe("iina.file-loaded", () => this.advanceGeneration("file"));
    this.subscribe("mpv.aid.changed", () => this.advanceGeneration("audio-track"));
    this.subscribe("mpv.chapter.changed", () => this.advanceGeneration("chapter"));
    this.subscribe("mpv.pause.changed", () => this.sendPauseAnchor());
    this.subscribe("mpv.seek", () => this.handleSeekBoundary());
    for (const event of ["mpv.speed.changed", "mpv.volume.changed", "mpv.mute.changed"]) {
      this.subscribe(event, () => this.options.onPlayerStateChange?.());
    }

    this.heartbeatTimer = this.options.timer.setInterval(() => {
      this.options.send(makeHeartbeat(
        this.options.snapshot,
        this.timeEventSequence,
        this.generation,
      ));
    }, 1000);
  }

  stop(): void {
    for (const registration of this.registrations) {
      this.options.events.off(registration.event, registration.id);
    }
    this.registrations = [];
    if (this.heartbeatTimer !== undefined) {
      this.options.timer.clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = undefined;
    }
  }

  private subscribe(event: string, callback: () => void): void {
    this.registrations.push({
      event,
      id: this.options.events.on(event, callback),
    });
  }

  private sendTimeAnchor(): void {
    const mediaTime = this.options.snapshot.mediaTime();
    if (!Number.isFinite(mediaTime)) return;
    this.timeEventSequence = nextSafeCounter(
      this.timeEventSequence,
      "time event sequence",
    );
    this.options.send(makePlayerTime(
      mediaTime,
      this.timeEventSequence,
      this.generation,
    ));
  }

  private sendPauseAnchor(): void {
    const mediaTime = this.options.snapshot.mediaTime();
    if (!Number.isFinite(mediaTime)) return;
    this.options.send({
      type: this.options.snapshot.paused() ? "transport.pause" : "transport.resume",
      media_time: mediaTime,
      generation_id: this.generation,
    });
    this.options.onPlayerStateChange?.();
  }

  private handleSeekBoundary(): void {
    this.advanceGeneration("seek");
    const mediaTime = this.options.snapshot.mediaTime();
    if (!Number.isFinite(mediaTime)) return;
    this.options.send({
      type: "transport.seek",
      media_time: mediaTime,
      generation_id: this.generation,
    });
  }

  private advanceGeneration(boundary: GenerationBoundary): void {
    this.generation = nextSafeCounter(this.generation, "generation");
    this.timeEventSequence = 0;
    this.options.onGenerationChange?.(this.generation, boundary);
  }
}

function localFilePath(url: string): string | undefined {
  if (!url.startsWith("file:")) return undefined;

  let path = url.slice("file:".length);
  if (path.startsWith("//")) {
    const authorityAndPath = path.slice(2);
    const pathStart = authorityAndPath.indexOf("/");
    if (pathStart < 0) return undefined;
    const authority = authorityAndPath.slice(0, pathStart).toLowerCase();
    if (authority !== "" && authority !== "localhost") return undefined;
    path = authorityAndPath.slice(pathStart);
  }
  if (!path.startsWith("/")) return undefined;

  try {
    const decoded = decodeURIComponent(path);
    return decoded !== "/" && !decoded.includes("\0") ? decoded : undefined;
  } catch {
    return undefined;
  }
}

function nextSafeCounter(value: number, label: string): number {
  requireSafeCounter(value, label);
  if (value === Number.MAX_SAFE_INTEGER) {
    throw new RangeError(`${label} exhausted`);
  }
  return value + 1;
}

function requireSafeCounter(value: number, label: string): void {
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new TypeError(`${label} must be a nonnegative safe integer`);
  }
}

function requireFinite(value: number, label: string): void {
  if (!Number.isFinite(value)) throw new TypeError(`${label} must be finite`);
}
