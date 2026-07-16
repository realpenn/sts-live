import type {
  ClientMessage,
  Rendezvous,
  ServerMessage,
  SessionOpen,
  SessionPhase,
  StableError,
} from "./protocol";
import type {
  SidecarClient,
  SidecarClientFactory,
} from "./client";
import {
  captureOriginalAudio,
  restoreOriginalAudio,
  type AudioControl,
  type OriginalAudioState,
} from "./player-state";
import type {
  SidecarHandle,
  SidecarManagerPort,
} from "./sidecar";

export type { SidecarClient, SidecarClientFactory } from "./client";

export interface PlayerSessionPort extends AudioControl {
  isPaused(): boolean;
  pause(): void;
  resume(): void;
  currentMediaTime(): number;
}

export interface SessionScheduler {
  setInterval(callback: () => void, milliseconds: number): string;
  clearInterval(id: string): void;
  setTimeout(callback: () => void, milliseconds: number): string;
  clearTimeout(id: string): void;
}

export type SessionControllerOptions = {
  player: PlayerSessionPort;
  scheduler: SessionScheduler;
  sidecars: SidecarManagerPort;
  clients: SidecarClientFactory;
  onStateChange?: (state: SessionPhase) => void;
  onError?: (code: StableError, userMessage?: string) => void;
  onGenerationChange?: (generation: number) => void;
};

export class SessionController {
  private currentState: SessionPhase = "off";
  private desired = false;
  private restartUsed = false;
  private failureInProgress = false;
  private missedHealthChecks = 0;
  private healthCheckInFlight = false;
  private attempt = 0;
  private currentOpen: SessionOpen | undefined;
  private originalAudio: OriginalAudioState | undefined;
  private client: SidecarClient | undefined;
  private sidecar: SidecarHandle | undefined;
  private healthTimer: string | undefined;
  private restartTimer: string | undefined;
  private protectionActive = false;
  private wasPausedBeforeProtection = false;

  constructor(private readonly options: SessionControllerOptions) {}

  get state(): SessionPhase {
    return this.currentState;
  }

  async enable(open: SessionOpen): Promise<void> {
    if (this.desired) return;
    this.desired = true;
    this.restartUsed = false;
    this.failureInProgress = false;
    this.currentOpen = open;
    this.originalAudio = captureOriginalAudio(this.options.player);

    try {
      await this.connectAttempt();
    } catch {
      if (!this.desired) return;
      this.options.onError?.("sidecar_unavailable");
      await this.enterFallback(false, true);
    }
  }

  async relocate(mediaTime: number): Promise<void> {
    const client = this.client;
    const current = this.currentOpen;
    if (!this.desired || client === undefined || current === undefined) return;
    const generation = nextGeneration(current.generation_id);
    this.currentOpen = {
      ...current,
      media_time: mediaTime,
      generation_id: generation,
    };
    this.options.onGenerationChange?.(generation);
    this.beginProtection();
    this.setState("relocating");
    try {
      await client.send({
        type: "transport.seek",
        media_time: mediaTime,
        generation_id: generation,
      });
    } catch {
      await this.handleServiceFailure();
    }
  }

  async reopen(open: SessionOpen): Promise<void> {
    const client = this.client;
    const current = this.currentOpen;
    if (!this.desired || client === undefined || current === undefined) return;
    const currentAudio = captureOriginalAudio(this.options.player);
    this.originalAudio = {
      trackId: currentAudio.trackId,
      volume: currentAudio.volume,
      muted: this.originalAudio?.muted ?? currentAudio.muted,
    };
    const generation = nextGeneration(current.generation_id);
    this.currentOpen = { ...open, generation_id: generation };
    this.options.onGenerationChange?.(generation);
    this.beginProtection();
    this.setState("relocating");
    try {
      await client.send(this.currentOpen);
    } catch {
      await this.handleServiceFailure();
    }
  }

  async send(message: ClientMessage): Promise<void> {
    const client = this.client;
    if (!this.desired || client === undefined) return;
    try {
      await client.send(message);
    } catch {
      await this.handleServiceFailure();
    }
  }

  async disable(): Promise<void> {
    this.desired = false;
    this.attempt += 1;
    this.cancelTimers();
    const client = this.client;
    this.client = undefined;
    this.restoreOriginalAudioAndPlayback();
    this.currentOpen = undefined;
    this.originalAudio = undefined;
    this.sidecar = undefined;
    this.failureInProgress = false;
    this.setState("off");
    if (client !== undefined) {
      try { await client.send({ type: "service.shutdown" }); } catch { /* best effort */ }
      try { await client.close(); } catch { /* best effort */ }
    }
  }

  private async connectAttempt(): Promise<void> {
    const open = this.currentOpen;
    if (!this.desired || open === undefined) return;
    const attempt = ++this.attempt;
    this.beginProtection();
    this.setState("connecting");

    const sidecar = await this.options.sidecars.start();
    if (!this.isCurrentAttempt(attempt)) return;
    this.sidecar = sidecar;
    this.observeExit(sidecar, attempt);

    const client = await this.options.clients.connect(sidecar.rendezvous, {
      onMessage: (message) => this.handleMessage(message, attempt),
      onDisconnect: () => { void this.handleDisconnect(attempt); },
    });
    if (!this.isCurrentAttempt(attempt)) {
      try { await client.close(); } catch { /* stale connection */ }
      return;
    }
    this.client = client;
    await client.send(open);
    if (!this.isCurrentAttempt(attempt)) return;
    this.setState("prebuffering");
    this.startHealthChecks(attempt);
  }

  private observeExit(sidecar: SidecarHandle, attempt: number): void {
    if (sidecar.exited === undefined) return;
    void sidecar.exited.then(() => {
      if (this.isCurrentAttempt(attempt)) void this.handleServiceFailure();
    });
  }

  private handleMessage(message: ServerMessage, attempt: number): void {
    if (!this.isCurrentAttempt(attempt)) return;
    switch (message.type) {
      case "session.ready":
        if (message.generation_id !== this.currentOpen?.generation_id) return;
        this.options.player.setMuted(true);
        this.endProtection();
        this.setState("synchronized");
        break;

      case "session.state":
        if (message.state === "off") {
          void this.disable();
          break;
        }
        if (message.state === "protection_paused") {
          this.beginProtection();
        } else if (message.state === "original_fallback") {
          this.restoreOriginalAudioAndPlayback();
        }
        this.setState(message.state);
        break;

      case "session.error":
        this.options.onError?.(message.code, message.user_message);
        if (message.code === "session_in_use") {
          this.desired = false;
          void this.enterFallback(false, false);
        } else if (!message.retryable) {
          this.desired = false;
          void this.enterFallback(false, false);
        }
        break;
    }
  }

  private async handleDisconnect(attempt: number): Promise<void> {
    if (this.isCurrentAttempt(attempt)) await this.handleServiceFailure();
  }

  private startHealthChecks(attempt: number): void {
    this.stopHealthChecks();
    this.missedHealthChecks = 0;
    this.healthTimer = this.options.scheduler.setInterval(() => {
      void this.pollHealth(attempt);
    }, 1000);
  }

  private async pollHealth(attempt: number): Promise<void> {
    if (this.healthCheckInFlight || !this.isCurrentAttempt(attempt)) return;
    const client = this.client;
    if (client === undefined) return;
    this.healthCheckInFlight = true;
    let healthy = false;
    try {
      healthy = await client.health();
    } catch {
      healthy = false;
    } finally {
      this.healthCheckInFlight = false;
    }
    if (!this.isCurrentAttempt(attempt)) return;
    this.missedHealthChecks = healthy ? 0 : this.missedHealthChecks + 1;
    if (this.missedHealthChecks >= 3) await this.handleServiceFailure();
  }

  private async handleServiceFailure(): Promise<void> {
    if (!this.desired || this.failureInProgress) return;
    this.failureInProgress = true;
    await this.enterFallback(true, true);
    this.failureInProgress = false;
  }

  private async enterFallback(
    allowRestart: boolean,
    removeRendezvous: boolean,
  ): Promise<void> {
    const failedSidecar = this.sidecar;
    this.attempt += 1;
    this.stopHealthChecks();
    const client = this.client;
    this.client = undefined;
    if (removeRendezvous && failedSidecar !== undefined) {
      this.options.sidecars.removeRendezvousIfMatching(failedSidecar.rendezvous);
    }
    this.sidecar = undefined;
    this.restoreOriginalAudioAndPlayback();
    this.setState("original_fallback");
    if (client !== undefined) {
      try { await client.close(); } catch { /* failure path */ }
    }

    if (allowRestart && this.desired && !this.restartUsed) {
      this.restartUsed = true;
      this.restartTimer = this.options.scheduler.setTimeout(() => {
        this.restartTimer = undefined;
        void this.restartAfterFailure();
      }, 1000);
    }
  }

  private async restartAfterFailure(): Promise<void> {
    const current = this.currentOpen;
    if (!this.desired || current === undefined) return;
    this.currentOpen = {
      ...current,
      media_time: this.options.player.currentMediaTime(),
      generation_id: nextGeneration(current.generation_id),
    };
    this.options.onGenerationChange?.(this.currentOpen.generation_id);
    try {
      await this.connectAttempt();
    } catch {
      if (!this.desired) return;
      this.options.onError?.("sidecar_unavailable");
      await this.enterFallback(false, true);
    }
  }

  private beginProtection(): void {
    if (this.protectionActive) return;
    this.wasPausedBeforeProtection = this.options.player.isPaused();
    this.options.player.pause();
    this.protectionActive = true;
  }

  private endProtection(): void {
    if (!this.protectionActive) return;
    if (this.wasPausedBeforeProtection) this.options.player.pause();
    else this.options.player.resume();
    this.protectionActive = false;
  }

  private restoreOriginalAudioAndPlayback(): void {
    if (this.originalAudio !== undefined) {
      restoreOriginalAudio(this.options.player, this.originalAudio);
    }
    this.endProtection();
  }

  private cancelTimers(): void {
    this.stopHealthChecks();
    if (this.restartTimer !== undefined) {
      this.options.scheduler.clearTimeout(this.restartTimer);
      this.restartTimer = undefined;
    }
  }

  private stopHealthChecks(): void {
    if (this.healthTimer !== undefined) {
      this.options.scheduler.clearInterval(this.healthTimer);
      this.healthTimer = undefined;
    }
    this.healthCheckInFlight = false;
    this.missedHealthChecks = 0;
  }

  private isCurrentAttempt(attempt: number): boolean {
    return this.desired && attempt === this.attempt;
  }

  private setState(state: SessionPhase): void {
    this.currentState = state;
    this.options.onStateChange?.(state);
  }
}

function nextGeneration(value: number): number {
  if (!Number.isSafeInteger(value) || value < 0 || value === Number.MAX_SAFE_INTEGER) {
    throw new RangeError("generation exhausted");
  }
  return value + 1;
}
