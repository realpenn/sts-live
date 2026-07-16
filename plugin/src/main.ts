import { PLUGIN_VERSION } from "./version";
import { installMenu, type MenuAPI, type MenuItem } from "./menu";
import {
  captureOriginalAudio,
  makeSessionOpen,
  validateStart,
  type AudioControl,
  type OriginalAudioState,
  type StartSnapshot,
} from "./player-state";
import type { SessionOpen } from "./protocol";
import { readSettings, type Settings, type VoiceMode } from "./settings";

const { console: iinaConsole } = iina;

iinaConsole.log(`sts-live plugin ${PLUGIN_VERSION} loaded`);

let settings = loadSettings();
let enabled = false;
let status = "关闭";
let preparedStart: {
  sessionOpen: SessionOpen;
  originalAudio: OriginalAudioState;
} | undefined;

const audioControl: AudioControl = {
  getTrackId: () => iina.core.audio.id,
  getVolume: () => iina.core.audio.volume,
  isMuted: () => iina.core.audio.muted,
  setTrackId: (value) => { iina.core.audio.id = value; },
  setVolume: (value) => { iina.core.audio.volume = value; },
  setMuted: (value) => { iina.core.audio.muted = value; },
};

const menuAPI: MenuAPI = {
  item(title, action, options) {
    return iina.menu.item(title, action, options) as unknown as MenuItem;
  },
  separator() {
    return iina.menu.separator() as unknown as MenuItem;
  },
  addItem(item) {
    iina.menu.addItem(item as unknown as IINA.MenuItem);
  },
  forceUpdate() {
    iina.menu.forceUpdate();
  },
};

const menuController = installMenu(
  menuAPI,
  () => ({
    enabled,
    voiceMode: settings.voiceMode,
    transcriptionEnabled: settings.transcriptionEnabled,
    status,
  }),
  {
    toggleEnabled() {
      if (enabled) {
        enabled = false;
        preparedStart = undefined;
        status = "关闭";
        iina.core.osd("实时中文配音已关闭");
      } else {
        const preparation = prepareStart();
        if (preparation === undefined) return;
        preparedStart = preparation;
        status = "等待本地服务";
        iina.core.osd("正在准备实时中文配音服务…");
      }
      menuController.refresh();
    },
    openSettings() {
      iina.core.osd("请在 IINA 设置 > 插件 > STS Live > 偏好设置中调整");
    },
    setAPIKey() {
      iina.core.osd("正在等待本地服务的安全 Keychain 输入窗口");
    },
    setVoiceMode(mode) {
      setVoiceMode(mode);
      menuController.refresh();
    },
    clearCurrentVideoCache() {
      iina.core.osd("本地服务连接后可清除此视频缓存");
    },
    openLogs() {
      if (!iina.utils.open("@data/logs")) {
        iina.core.osd("诊断日志目录尚未创建");
      }
    },
  },
);

iina.event.on("iina.window-loaded", refreshMenuFromPreferences);
iina.event.on("iina.window-main.changed", refreshMenuFromPreferences);

function loadSettings(): Settings {
  return readSettings({
    targetBufferSeconds: iina.preferences.get("targetBufferSeconds"),
    japaneseResidualDB: iina.preferences.get("japaneseResidualDB"),
    voiceMode: iina.preferences.get("voiceMode"),
    cacheLimitGB: iina.preferences.get("cacheLimitGB"),
    transcriptionEnabled: iina.preferences.get("transcriptionEnabled"),
    diagnosticsEnabled: iina.preferences.get("diagnosticsEnabled"),
  });
}

function setVoiceMode(mode: VoiceMode): void {
  settings = loadSettings();
  if (mode === "stable" && !settings.transcriptionEnabled) {
    iina.core.osd("稳定单声线需要开启输入、输出转写");
    return;
  }
  iina.preferences.set("voiceMode", mode);
  iina.preferences.sync();
  settings = { ...settings, voiceMode: mode };
  iina.core.osd(mode === "stable" ? "已选择稳定单声线" : "已选择角色化声线");
}

function refreshMenuFromPreferences(): void {
  settings = loadSettings();
  menuController.refresh();
}

function prepareStart(): {
  sessionOpen: SessionOpen;
  originalAudio: OriginalAudioState;
} | undefined {
  if (iina.core.status.idle) {
    iina.core.osd("请先打开一个本地视频文件");
    return undefined;
  }

  const snapshot = currentStartSnapshot();
  let explicitlyConfirmedJapanese = false;
  let validation = validateStart(snapshot, false);
  if (!validation.ok && validation.code === "non_japanese_track") {
    const tracks = iina.core.audio.tracks
      .map((track) => `${track.id}: ${track.formattedTitle} [${track.lang ?? "无语言标记"}]`)
      .join("\n");
    explicitlyConfirmedJapanese = iina.utils.ask(
      `当前音轨没有 ja/jpn 标记。请确认所选音轨确为日语：\n\n${tracks}`,
    );
    validation = validateStart(snapshot, explicitlyConfirmedJapanese);
  }

  if (!validation.ok) {
    const messages = {
      unsupported_source: "仅支持 IINA 正在播放的本地文件",
      unsupported_speed: "实时中文配音仅支持 1.0× 播放速度",
      non_japanese_track: "请选择或明确确认一个日语音轨",
    };
    iina.core.osd(messages[validation.code]);
    return undefined;
  }

  return {
    sessionOpen: makeSessionOpen(snapshot, explicitlyConfirmedJapanese, 0),
    originalAudio: captureOriginalAudio(audioControl),
  };
}

function currentStartSnapshot(): StartSnapshot {
  const track = iina.core.audio.currentTrack;
  return {
    url: iina.core.status.url,
    speed: iina.core.status.speed,
    mediaTime: iina.core.status.position,
    track: track
      ? { id: track.id, lang: track.lang, title: track.title }
      : null,
  };
}
