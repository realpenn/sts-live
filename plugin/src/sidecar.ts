import {
  decodeRendezvous,
  type Rendezvous,
  type StableError,
} from "./protocol";
import { Redactor } from "./redactor";

export type SidecarExecResult = {
  status: number;
  stdout: string;
  stderr: string;
};

export interface SidecarUtilities {
  resolvePath(path: string): string;
  fileInPath(path: string): boolean;
  exec(
    file: string,
    args: string[],
    cwd?: string,
    stdoutHook?: (data: string) => void,
    stderrHook?: (data: string) => void,
  ): Promise<SidecarExecResult>;
}

export interface SidecarFileSystem {
  read(path: string): string | undefined;
  delete(path: string): void;
}

export interface SidecarHealthProbe {
  check(rendezvous: Rendezvous): Promise<boolean>;
}

export type SidecarLogLevel = "info" | "error";

export type SidecarHandle = {
  rendezvous: Rendezvous;
  spawned: boolean;
  exited?: Promise<SidecarExecResult>;
};

export interface SidecarManagerPort {
  start(): Promise<SidecarHandle>;
  removeRendezvousIfMatching(rendezvous: Rendezvous): boolean;
}

export type SidecarManagerOptions = {
  utils: SidecarUtilities;
  files: SidecarFileSystem;
  health: SidecarHealthProbe;
  wait(milliseconds: number): Promise<void> | void;
  log(level: SidecarLogLevel, message: string): void;
  maxPollAttempts?: number;
  pollIntervalMilliseconds?: number;
};

export class SidecarLaunchError extends Error {
  readonly code: Extract<StableError, "sidecar_unavailable"> = "sidecar_unavailable";

  constructor(message: string) {
    super(message);
    this.name = "SidecarLaunchError";
  }
}

export class SidecarManager implements SidecarManagerPort {
  private readonly binaryPath: string;
  private readonly dataRootPath: string;
  private readonly rendezvousPath: string;
  private readonly redactor = new Redactor();
  private starting: Promise<SidecarHandle> | undefined;

  constructor(private readonly options: SidecarManagerOptions) {
    this.binaryPath = options.utils.resolvePath("@data/bin/sts-live-sidecar");
    this.dataRootPath = options.utils.resolvePath("@data");
    this.rendezvousPath = options.utils.resolvePath("@data/run/sidecar.json");
  }

  async configureAPIKey(): Promise<boolean> {
    if (!this.options.utils.fileInPath(this.binaryPath)) return false;
    try {
      const result = await this.options.utils.exec(
        this.binaryPath,
        ["--configure-api-key", "--data-root", this.dataRootPath],
        undefined,
        (chunk) => this.options.log("info", this.redactor.redact(chunk)),
        (chunk) => this.options.log("error", this.redactor.redact(chunk)),
      );
      return result.status === 0;
    } catch (error) {
      this.options.log("error", this.redactor.redact(errorMessage(error)));
      return false;
    }
  }

  start(): Promise<SidecarHandle> {
    if (this.starting !== undefined) return this.starting;
    const operation = this.startInner();
    this.starting = operation;
    void operation.then(
      () => { if (this.starting === operation) this.starting = undefined; },
      () => { if (this.starting === operation) this.starting = undefined; },
    );
    return operation;
  }

  removeRendezvousIfMatching(expected: Rendezvous): boolean {
    const current = this.readRendezvous();
    if (current === undefined || !sameRendezvous(current, expected)) return false;
    this.options.files.delete(this.rendezvousPath);
    return true;
  }

  private async startInner(): Promise<SidecarHandle> {
    const existing = this.readRendezvous();
    if (existing !== undefined && await this.isHealthy(existing)) {
      this.redactor.addSecret(existing.session_token);
      return { rendezvous: existing, spawned: false };
    }
    if (existing !== undefined) this.removeRendezvousIfMatching(existing);

    if (!this.options.utils.fileInPath(this.binaryPath)) {
      throw new SidecarLaunchError(`Sidecar binary not found: ${this.binaryPath}`);
    }

    let exited = false;
    const process = this.launch();
    const observedExit = process.then((result) => {
      exited = true;
      return result;
    });

    const maxAttempts = this.options.maxPollAttempts ?? 100;
    const interval = this.options.pollIntervalMilliseconds ?? 50;
    for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
      const value = this.readRendezvous();
      if (value !== undefined) {
        this.redactor.addSecret(value.session_token);
        if (await this.isHealthy(value)) {
          return {
            rendezvous: value,
            spawned: true,
            exited: this.confirmedProcessExit(observedExit, value),
          };
        }
      }
      if (exited) break;
      if (attempt + 1 < maxAttempts) await this.options.wait(interval);
    }

    throw new SidecarLaunchError("Sidecar did not publish a healthy rendezvous");
  }

  private launch(): Promise<SidecarExecResult> {
    try {
      return this.options.utils.exec(
        this.binaryPath,
        ["--rendezvous", this.rendezvousPath],
        undefined,
        (chunk) => this.options.log("info", this.redactor.redact(chunk)),
        (chunk) => this.options.log("error", this.redactor.redact(chunk)),
      ).catch((error: unknown) => this.failedProcess(error));
    } catch (error) {
      return Promise.resolve(this.failedProcess(error));
    }
  }

  private failedProcess(error: unknown): SidecarExecResult {
    const message = this.redactor.redact(errorMessage(error));
    this.options.log("error", message);
    return { status: -1, stdout: "", stderr: message };
  }

  private confirmedProcessExit(
    processExit: Promise<SidecarExecResult>,
    selectedRendezvous: Rendezvous,
  ): Promise<SidecarExecResult> {
    return processExit.then(async (result) => {
      const current = this.readRendezvous();
      if (
        current !== undefined
        && sameRendezvous(current, selectedRendezvous)
        && await this.isHealthy(current)
      ) {
        return new Promise<SidecarExecResult>(() => undefined);
      }
      return result;
    });
  }

  private readRendezvous(): Rendezvous | undefined {
    const contents = this.options.files.read(this.rendezvousPath);
    if (contents === undefined) return undefined;
    try {
      return decodeRendezvous(JSON.parse(contents));
    } catch {
      return undefined;
    }
  }

  private async isHealthy(rendezvous: Rendezvous): Promise<boolean> {
    try {
      return await this.options.health.check(rendezvous);
    } catch {
      return false;
    }
  }
}

function sameRendezvous(left: Rendezvous, right: Rendezvous): boolean {
  return left.port === right.port
    && left.process_id === right.process_id
    && left.session_token === right.session_token;
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
