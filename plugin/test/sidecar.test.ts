import { describe, expect, it, vi } from "vitest";

import {
  SidecarLaunchError,
  SidecarManager,
  type SidecarFileSystem,
  type SidecarUtilities,
} from "../src/sidecar";
import type { Rendezvous } from "../src/protocol";

const rendezvous: Rendezvous = {
  port: 41_231,
  process_id: 1234,
  session_token: "local-secret",
};

function pendingProcess(): Promise<{ status: number; stdout: string; stderr: string }> {
  return new Promise(() => undefined);
}

function utilities(overrides: Partial<SidecarUtilities> = {}): SidecarUtilities {
  return {
    resolvePath: (path) => path.replace("@data", "/plugin-data"),
    fileInPath: () => true,
    exec: vi.fn(() => pendingProcess()),
    ...overrides,
  };
}

function fileSystem(readResults: Array<string | undefined> = []): SidecarFileSystem & {
  deleted: string[];
} {
  const deleted: string[] = [];
  return {
    deleted,
    read: vi.fn(() => readResults.shift()),
    delete: vi.fn((path) => { deleted.push(path); }),
  };
}

describe("SidecarManager", () => {
  it("opens the sidecar dotenv configuration window", async () => {
    const utils = utilities({
      exec: vi.fn(async () => ({ status: 0, stdout: "", stderr: "" })),
    });
    const manager = new SidecarManager({
      utils,
      files: fileSystem(),
      health: { check: vi.fn() },
      wait: vi.fn(),
      log: vi.fn(),
    });

    await expect(manager.configureAPIKey()).resolves.toBe(true);
    expect(utils.exec).toHaveBeenCalledWith(
      "/plugin-data/bin/sts-live-sidecar",
      ["--configure-api-key", "--data-root", "/plugin-data"],
      undefined,
      expect.any(Function),
      expect.any(Function),
    );
  });

  it("reports false when the dotenv configuration window is cancelled", async () => {
    const utils = utilities({
      exec: vi.fn(async () => ({ status: 2, stdout: "", stderr: "" })),
    });
    const manager = new SidecarManager({
      utils,
      files: fileSystem(),
      health: { check: vi.fn() },
      wait: vi.fn(),
      log: vi.fn(),
    });

    await expect(manager.configureAPIKey()).resolves.toBe(false);
  });

  it("redacts and reports false when the configuration process cannot launch", async () => {
    const logs: string[] = [];
    const utils = utilities({
      exec: vi.fn(async () => {
        throw new Error("Authorization: Bearer configure-secret");
      }),
    });
    const manager = new SidecarManager({
      utils,
      files: fileSystem(),
      health: { check: vi.fn() },
      wait: vi.fn(),
      log: (_level, message) => logs.push(message),
    });

    await expect(manager.configureAPIKey()).resolves.toBe(false);
    expect(logs).toEqual(["Authorization: Bearer [REDACTED]"]);
  });

  it("reports a stable error when the installed binary is missing", async () => {
    const manager = new SidecarManager({
      utils: utilities({ fileInPath: () => false }),
      files: fileSystem(),
      health: { check: vi.fn() },
      wait: vi.fn(),
      log: vi.fn(),
    });

    await expect(manager.start()).rejects.toEqual(
      expect.objectContaining<Partial<SidecarLaunchError>>({
        code: "sidecar_unavailable",
      }),
    );
  });

  it("reuses an authenticated healthy rendezvous without spawning", async () => {
    const utils = utilities();
    const health = { check: vi.fn(async () => true) };
    const manager = new SidecarManager({
      utils,
      files: fileSystem([JSON.stringify(rendezvous)]),
      health,
      wait: vi.fn(),
      log: vi.fn(),
    });

    const handle = await manager.start();

    expect(handle.rendezvous).toEqual(rendezvous);
    expect(handle.spawned).toBe(false);
    expect(handle.exited).toBeUndefined();
    expect(health.check).toHaveBeenCalledWith(rendezvous);
    expect(utils.exec).not.toHaveBeenCalled();
  });

  it("spawns with only the rendezvous argument, polls, and authenticates health", async () => {
    const utils = utilities();
    const files = fileSystem([
      undefined,
      undefined,
      JSON.stringify(rendezvous),
    ]);
    const health = { check: vi.fn(async () => true) };
    const logs: Array<{ level: string; message: string }> = [];
    const manager = new SidecarManager({
      utils,
      files,
      health,
      wait: vi.fn(async () => undefined),
      log: (level, message) => logs.push({ level, message }),
    });

    const handle = await manager.start();

    expect(utils.exec).toHaveBeenCalledOnce();
    const [binary, args, cwd, stdout, stderr] = vi.mocked(utils.exec).mock.calls[0];
    expect(binary).toBe("/plugin-data/bin/sts-live-sidecar");
    expect(args).toEqual(["--rendezvous", "/plugin-data/run/sidecar.json"]);
    expect(cwd).toBeUndefined();
    stdout?.("Authorization: Bearer local-secret");
    stderr?.('{"session_token":"local-secret"}');
    expect(logs).toEqual([
      { level: "info", message: "Authorization: Bearer [REDACTED]" },
      { level: "error", message: '{"session_token":"[REDACTED]"}' },
    ]);
    expect(handle).toEqual(expect.objectContaining({ rendezvous, spawned: true }));
    expect(handle.exited).toBeInstanceOf(Promise);
    expect(health.check).toHaveBeenCalledWith(rendezvous);
  });

  it("deletes an unhealthy stale rendezvous before starting a replacement", async () => {
    const stale = { ...rendezvous, process_id: 12 };
    const replacement = { ...rendezvous, process_id: 13, session_token: "replacement" };
    const files = fileSystem([
      JSON.stringify(stale),
      JSON.stringify(stale),
      JSON.stringify(replacement),
    ]);
    const health = {
      check: vi.fn()
        .mockResolvedValueOnce(false)
        .mockResolvedValueOnce(true),
    };
    const utils = utilities();
    const manager = new SidecarManager({
      utils,
      files,
      health,
      wait: vi.fn(async () => undefined),
      log: vi.fn(),
    });

    expect((await manager.start()).rendezvous).toEqual(replacement);
    expect(files.deleted).toEqual(["/plugin-data/run/sidecar.json"]);
    expect(utils.exec).toHaveBeenCalledOnce();
  });

  it("only removes a rendezvous still owned by the failed process", () => {
    const replacement = { ...rendezvous, process_id: 999 };
    const files = fileSystem([
      JSON.stringify(replacement),
      JSON.stringify(rendezvous),
    ]);
    const manager = new SidecarManager({
      utils: utilities(),
      files,
      health: { check: vi.fn() },
      wait: vi.fn(),
      log: vi.fn(),
    });

    expect(manager.removeRendezvousIfMatching(rendezvous)).toBe(false);
    expect(manager.removeRendezvousIfMatching(rendezvous)).toBe(true);
    expect(files.deleted).toEqual(["/plugin-data/run/sidecar.json"]);
  });

  it("rejects malformed or unauthenticated rendezvous until timeout", async () => {
    const manager = new SidecarManager({
      utils: utilities(),
      files: fileSystem(["{}", "not json", JSON.stringify(rendezvous)]),
      health: { check: vi.fn(async () => false) },
      wait: vi.fn(async () => undefined),
      log: vi.fn(),
      maxPollAttempts: 3,
    });

    await expect(manager.start()).rejects.toEqual(
      expect.objectContaining({ code: "sidecar_unavailable" }),
    );
  });

  it("redacts a process launch rejection before logging it", async () => {
    const logs: string[] = [];
    const manager = new SidecarManager({
      utils: utilities({
        exec: vi.fn(async () => {
          throw new Error("Authorization: Bearer leaked-token");
        }),
      }),
      files: fileSystem(),
      health: { check: vi.fn() },
      wait: vi.fn(async () => undefined),
      log: (_level, message) => logs.push(message),
      maxPollAttempts: 2,
    });

    await expect(manager.start()).rejects.toEqual(
      expect.objectContaining({ code: "sidecar_unavailable" }),
    );
    expect(logs).toEqual(["Authorization: Bearer [REDACTED]"]);
  });

  it("does not report a losing duplicate launcher as the healthy sidecar exiting", async () => {
    const files = fileSystem([
      undefined,
      JSON.stringify(rendezvous),
      JSON.stringify(rendezvous),
    ]);
    const health = { check: vi.fn(async () => true) };
    const manager = new SidecarManager({
      utils: utilities({
        exec: vi.fn(async () => ({ status: 1, stdout: "", stderr: "already running" })),
      }),
      files,
      health,
      wait: vi.fn(async () => undefined),
      log: vi.fn(),
    });

    const handle = await manager.start();
    let reportedExit = false;
    void handle.exited?.then(() => { reportedExit = true; });
    await Promise.resolve();
    await Promise.resolve();

    expect(reportedExit).toBe(false);
    expect(health.check).toHaveBeenCalledTimes(2);
  });

  it("reports the spawned sidecar exit after its rendezvous disappears", async () => {
    const process = new DeferredProcess();
    const manager = new SidecarManager({
      utils: utilities({ exec: vi.fn(() => process.promise) }),
      files: fileSystem([
        undefined,
        JSON.stringify(rendezvous),
        undefined,
      ]),
      health: { check: vi.fn(async () => true) },
      wait: vi.fn(async () => undefined),
      log: vi.fn(),
    });
    const handle = await manager.start();
    const result = { status: 1, stdout: "", stderr: "crashed" };

    process.resolve(result);

    await expect(handle.exited).resolves.toEqual(result);
  });
});

class DeferredProcess {
  readonly promise: Promise<{ status: number; stdout: string; stderr: string }>;
  resolve!: (result: { status: number; stdout: string; stderr: string }) => void;

  constructor() {
    this.promise = new Promise((resolve) => { this.resolve = resolve; });
  }
}
