import {
  IINAHTTPHealthProbe,
  IINAHTTPSidecarClientFactory,
  type HTTPPort,
  type HTTPRequestOptions,
  type HTTPResponse,
} from "./client";
import { installMenu, type MenuAPI, type MenuItem } from "./menu";
import {
  makeSessionOpen,
  PlayerStateBridge,
  validateStart,
  type EventSource,
  type GenerationBoundary,
  type PlayerSnapshotSource,
  type RepeatingTimer,
  type StartSnapshot,
} from "./player-state";
import type {
  ClientMessage,
  SessionOpen,
  SessionPhase,
  StableError,
} from "./protocol";
import {
  SessionController,
  type PlayerSessionPort,
  type SessionScheduler,
} from "./session-controller";
import { readSettings, type Settings, type VoiceMode } from "./settings";
import { SidecarManager } from "./sidecar";
import { PLUGIN_VERSION } from "./version";

export interface RuntimeController {
  readonly state: SessionPhase;
  enable(open: SessionOpen): Promise<void>;
  disable(): Promise<void>;
  relocate(mediaTime: number): Promise<void>;
  reopen(open: SessionOpen): Promise<void>;
  send(message: ClientMessage): Promise<void>;
}

export interface RuntimeBridge {
  start(): void;
  stop(): void;
  setGeneration(generation: number): void;
}

export type PluginRuntimeOptions = {
  controller: RuntimeController;
  bridge: RuntimeBridge;
  prepareStart(): SessionOpen | undefined;
  currentMediaTime(): number;
  currentSpeed(): number;
  onStatusChange(status: string): void;
  showOSD(message: string): void;
  refreshMenu(): void;
};

export class PluginRuntime {
  private isEnabled = false;
  private statusText = "关闭";

  constructor(private readonly options: PluginRuntimeOptions) {}

  get enabled(): boolean {
    return this.isEnabled;
  }

  get status(): string {
    return this.statusText;
  }

  async toggleEnabled(): Promise<void> {
    if (this.isEnabled) {
      await this.disable("实时中文配音已关闭");
      return;
    }

    const open = this.options.prepareStart();
    if (open === undefined) return;
    this.isEnabled = true;
    this.setStatus("等待本地服务");
    this.options.showOSD("正在准备实时中文配音服务…");
    await this.options.controller.enable(open);
    if (!this.isEnabled) return;
    this.options.bridge.start();
    this.handleStateChange(this.options.controller.state);
  }

  handleStateChange(state: SessionPhase): void {
    if (state === "off" && this.isEnabled) {
      this.isEnabled = false;
      this.options.bridge.stop();
    }
    this.setStatus(STATUS_LABELS[state]);
  }

  handleError(code: StableError, userMessage?: string): void {
    this.options.showOSD(userMessage ?? ERROR_LABELS[code]);
  }

  handleGenerationChange(generation: number): void {
    this.options.bridge.setGeneration(generation);
  }

  handleGenerationBoundary(boundary: GenerationBoundary): void {
    if (!this.isEnabled) return;
    if (boundary === "seek") {
      void this.options.controller.relocate(this.options.currentMediaTime());
      return;
    }

    const open = this.options.prepareStart();
    if (open === undefined) {
      void this.disable();
      return;
    }
    void this.options.controller.reopen(open);
  }

  handlePlayerStateChange(): void {
    if (!this.isEnabled || this.options.currentSpeed() === 1) return;
    void this.disable(
      "播放速度变化，已恢复日语原声；实时中文配音仅支持 1.0×",
    );
  }

  async shutdown(): Promise<void> {
    if (!this.isEnabled) return;
    await this.disable();
  }

  private async disable(osd?: string): Promise<void> {
    this.isEnabled = false;
    this.options.bridge.stop();
    await this.options.controller.disable();
    this.setStatus("关闭");
    if (osd !== undefined) this.options.showOSD(osd);
  }

  private setStatus(status: string): void {
    this.statusText = status;
    this.options.onStatusChange(status);
    this.options.refreshMenu();
  }
}

const STATUS_LABELS: Record<SessionPhase, string> = {
  off: "关闭",
  connecting: "连接本地服务",
  prebuffering: "预缓冲",
  synchronized: "同步播放",
  user_paused: "用户暂停",
  relocating: "重新定位",
  protection_paused: "保护暂停",
  original_fallback: "日语原声降级",
};

const ERROR_LABELS: Record<StableError, string> = {
  unsupported_source: "仅支持 IINA 正在播放的本地文件",
  non_japanese_track: "请选择或明确确认一个日语音轨",
  unsupported_speed: "实时中文配音仅支持 1.0× 播放速度",
  sidecar_unavailable: "本地实时配音服务不可用",
  decode_failed: "媒体音频解码失败",
  model_gate_failed: "本地音频模型未通过准入检查",
  authentication_failed: "本地服务认证失败",
  translation_unavailable: "实时翻译暂不可用",
  cache_corrupt: "当前视频缓存损坏",
  session_in_use: "另一个 IINA 播放器正在使用实时中文配音",
};

export function setAPIKey(
  sidecars: Pick<SidecarManager, "configureAPIKey">,
  showOSD: (message: string) => void,
): void {
  void sidecars.configureAPIKey().then((updated) => {
    showOSD(updated
      ? "Gemini API Key 已保存到本机 .env"
      : "Gemini API Key 未更新");
  });
}

function installIINAPlugin(api: IINA.IINAGlobal): void {
  api.console.log(`sts-live plugin ${PLUGIN_VERSION} loaded`);
  let settings = loadSettings(api);
  let runtime: PluginRuntime | undefined;
  let menuController: ReturnType<typeof installMenu> | undefined;

  const player = makePlayerPort(api);
  const scheduler = makeScheduler();
  const http = makeHTTPPort(api.http);
  const sidecars = new SidecarManager({
    utils: {
      resolvePath: (path) => api.utils.resolvePath(path),
      fileInPath: (path) => api.utils.fileInPath(path),
      exec: (file, args, cwd, stdoutHook, stderrHook) => api.utils.exec(
        file,
        args,
        cwd ?? null,
        stdoutHook ?? null,
        stderrHook ?? null,
      ),
    },
    files: {
      read: (path) => api.file.read(path),
      delete: (path) => api.file.delete(path),
    },
    health: new IINAHTTPHealthProbe(http),
    wait: (milliseconds) => new Promise<void>((resolve) => {
      setTimeout(resolve, milliseconds);
    }),
    log: (level, message) => {
      if (level === "error") api.console.error(message);
      else api.console.log(message);
    },
  });
  const clients = new IINAHTTPSidecarClientFactory(http);
  const controller = new SessionController({
    player,
    scheduler,
    sidecars,
    clients,
    onStateChange: (state) => runtime?.handleStateChange(state),
    onError: (code, message) => runtime?.handleError(code, message),
    onGenerationChange: (generation) => runtime?.handleGenerationChange(generation),
  });
  const bridge = new PlayerStateBridge({
    events: makeEventSource(api.event),
    timer: scheduler,
    snapshot: makePlayerSnapshot(api),
    generation: 0,
    send: (message) => { void controller.send(message); },
    onGenerationBoundary: (boundary) => runtime?.handleGenerationBoundary(boundary),
    onPlayerStateChange: () => runtime?.handlePlayerStateChange(),
  });

  runtime = new PluginRuntime({
    controller,
    bridge,
    prepareStart: () => prepareStart(api),
    currentMediaTime: () => api.core.status.position ?? 0,
    currentSpeed: () => api.core.status.speed,
    onStatusChange: () => undefined,
    showOSD: (message) => api.core.osd(message),
    refreshMenu: () => menuController?.refresh(),
  });

  const menuAPI: MenuAPI = {
    item: (title, action, options) => (
      api.menu.item(title, action, options) as unknown as MenuItem
    ),
    separator: () => api.menu.separator() as unknown as MenuItem,
    addItem: (item) => api.menu.addItem(item as unknown as IINA.MenuItem),
    forceUpdate: () => api.menu.forceUpdate(),
  };
  menuController = installMenu(
    menuAPI,
    () => ({
      enabled: runtime?.enabled ?? false,
      voiceMode: settings.voiceMode,
      transcriptionEnabled: settings.transcriptionEnabled,
      status: runtime?.status ?? "关闭",
    }),
    {
      toggleEnabled: () => { void runtime?.toggleEnabled(); },
      openSettings: () => {
        api.core.osd("请在 IINA 设置 > 插件 > STS Live > 偏好设置中调整");
      },
      setAPIKey: () => {
        setAPIKey(sidecars, (message) => api.core.osd(message));
      },
      setVoiceMode: (mode) => {
        settings = applyVoiceMode(api, settings, mode);
        menuController?.refresh();
      },
      clearCurrentVideoCache: () => {
        api.core.osd("本地服务连接后可清除此视频缓存");
      },
      openLogs: () => {
        if (!api.utils.open("@data/logs")) api.core.osd("诊断日志目录尚未创建");
      },
    },
  );

  api.event.on("iina.window-loaded", () => {
    settings = loadSettings(api);
    menuController?.refresh();
  });
  api.event.on("iina.window-main.changed", () => {
    settings = loadSettings(api);
    menuController?.refresh();
  });
  api.event.on("iina.window-will-close", () => { void runtime?.shutdown(); });
}

function makePlayerPort(api: IINA.IINAGlobal): PlayerSessionPort {
  return {
    getTrackId: () => api.core.audio.id,
    getVolume: () => api.core.audio.volume,
    isMuted: () => api.core.audio.muted,
    setTrackId: (value) => { api.core.audio.id = value; },
    setVolume: (value) => { api.core.audio.volume = value; },
    setMuted: (value) => { api.core.audio.muted = value; },
    isPaused: () => api.core.status.paused,
    pause: () => api.core.pause(),
    resume: () => api.core.resume(),
    currentMediaTime: () => api.core.status.position ?? 0,
  };
}

function makePlayerSnapshot(api: IINA.IINAGlobal): PlayerSnapshotSource {
  return {
    mediaTime: () => api.core.status.position ?? 0,
    paused: () => api.core.status.paused,
    volume: () => api.core.audio.volume,
    muted: () => api.core.audio.muted,
    speed: () => api.core.status.speed,
  };
}

function makeEventSource(events: IINA.API.Event): EventSource {
  const on = events.on as unknown as (event: string, callback: () => void) => string;
  return {
    on: (event, callback) => on.call(events, event, callback),
    off: (event, id) => events.off(event, id),
  };
}

function makeScheduler(): SessionScheduler & RepeatingTimer {
  return {
    setInterval: (callback, milliseconds) => setInterval(callback, milliseconds),
    clearInterval: (id) => clearInterval(id),
    setTimeout: (callback, milliseconds) => setTimeout(callback, milliseconds),
    clearTimeout: (id) => clearTimeout(id),
  };
}

function makeHTTPPort(http: IINA.API.HTTP): HTTPPort {
  const options = (value: HTTPRequestOptions) => (
    value as IINA.HTTPRequestOption<unknown>
  );
  const normalize = (value: IINA.HTTPResponse): HTTPResponse => ({
    text: value.text,
    data: value.data as unknown,
    statusCode: value.statusCode,
    reason: value.reason,
  });
  return {
    get: async (url, value) => normalize(await http.get(url, options(value))),
    post: async (url, value) => normalize(await http.post(url, options(value))),
  };
}

function loadSettings(api: IINA.IINAGlobal): Settings {
  return readSettings({
    targetBufferSeconds: api.preferences.get("targetBufferSeconds"),
    japaneseResidualDB: api.preferences.get("japaneseResidualDB"),
    voiceMode: api.preferences.get("voiceMode"),
    cacheLimitGB: api.preferences.get("cacheLimitGB"),
    transcriptionEnabled: api.preferences.get("transcriptionEnabled"),
    diagnosticsEnabled: api.preferences.get("diagnosticsEnabled"),
  });
}

function applyVoiceMode(
  api: IINA.IINAGlobal,
  settings: Settings,
  mode: VoiceMode,
): Settings {
  const current = loadSettings(api);
  if (mode === "stable" && !current.transcriptionEnabled) {
    api.core.osd("稳定单声线需要开启输入、输出转写");
    return current;
  }
  api.preferences.set("voiceMode", mode);
  api.preferences.sync();
  api.core.osd(mode === "stable" ? "已选择稳定单声线" : "已选择角色化声线");
  return { ...settings, ...current, voiceMode: mode };
}

function prepareStart(api: IINA.IINAGlobal): SessionOpen | undefined {
  if (api.core.status.idle) {
    api.core.osd("请先打开一个本地视频文件");
    return undefined;
  }

  const snapshot = currentStartSnapshot(api);
  let explicitlyConfirmedJapanese = false;
  let validation = validateStart(snapshot, false);
  if (!validation.ok && validation.code === "non_japanese_track") {
    const tracks = api.core.audio.tracks
      .map((track) => `${track.id}: ${track.formattedTitle} [${track.lang ?? "无语言标记"}]`)
      .join("\n");
    explicitlyConfirmedJapanese = api.utils.ask(
      `当前音轨没有 ja/jpn 标记。请确认所选音轨确为日语：\n\n${tracks}`,
    );
    validation = validateStart(snapshot, explicitlyConfirmedJapanese);
  }

  if (!validation.ok) {
    api.core.osd(ERROR_LABELS[validation.code]);
    return undefined;
  }
  return makeSessionOpen(snapshot, explicitlyConfirmedJapanese, 0);
}

function currentStartSnapshot(api: IINA.IINAGlobal): StartSnapshot {
  const track = api.core.audio.currentTrack as IINA.Track | null;
  return {
    url: api.core.status.url,
    speed: api.core.status.speed,
    mediaTime: api.core.status.position,
    track: track === null
      ? null
      : { id: track.id, lang: track.lang, title: track.title },
  };
}

if (typeof iina !== "undefined") {
  installIINAPlugin(iina);
}
