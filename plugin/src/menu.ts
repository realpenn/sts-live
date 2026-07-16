import type { VoiceMode } from "./settings";

export type MenuItem = {
  title: string;
  enabled: boolean;
  selected: boolean;
  action: () => void;
};

export interface MenuAPI {
  item(
    title: string,
    action?: () => void | null,
    options?: Partial<{ enabled: boolean; selected: boolean }>,
  ): MenuItem;
  separator(): MenuItem;
  addItem(item: MenuItem): void;
  forceUpdate(): void;
}

export type MenuState = {
  enabled: boolean;
  voiceMode: VoiceMode;
  transcriptionEnabled: boolean;
  status: string;
};

export type MenuActions = {
  toggleEnabled(): void;
  openSettings(): void;
  setAPIKey(): void;
  setVoiceMode(mode: VoiceMode): void;
  clearCurrentVideoCache(): void;
  openLogs(): void;
};

export type MenuController = {
  refresh(): void;
};

export function installMenu(
  menu: MenuAPI,
  getState: () => MenuState,
  actions: MenuActions,
): MenuController {
  const initial = getState();
  const toggle = menu.item(toggleTitle(initial.enabled), actions.toggleEnabled);
  const settings = menu.item("打开设置…", actions.openSettings);
  const apiKey = menu.item("设置或更新 Gemini API Key…", actions.setAPIKey);
  const characterized = menu.item(
    "角色化声线",
    () => actions.setVoiceMode("characterized"),
    { selected: initial.voiceMode === "characterized" },
  );
  const stable = menu.item(
    stableTitle(initial.transcriptionEnabled),
    () => {
      if (getState().transcriptionEnabled) actions.setVoiceMode("stable");
    },
    {
      enabled: initial.transcriptionEnabled,
      selected: initial.voiceMode === "stable",
    },
  );
  const status = menu.item(`当前状态：${initial.status}`, undefined, {
    enabled: false,
  });
  const separator = menu.separator();
  const clearCache = menu.item(
    "清除此视频缓存",
    actions.clearCurrentVideoCache,
  );
  const logs = menu.item("打开诊断日志目录", actions.openLogs);

  for (const item of [
    toggle,
    settings,
    apiKey,
    characterized,
    stable,
    status,
    separator,
    clearCache,
    logs,
  ]) {
    menu.addItem(item);
  }

  return {
    refresh(): void {
      const state = getState();
      toggle.title = toggleTitle(state.enabled);
      characterized.selected = state.voiceMode === "characterized";
      stable.title = stableTitle(state.transcriptionEnabled);
      stable.enabled = state.transcriptionEnabled;
      stable.selected = state.voiceMode === "stable";
      status.title = `当前状态：${state.status}`;
      menu.forceUpdate();
    },
  };
}

function toggleTitle(enabled: boolean): string {
  return enabled ? "关闭实时中文配音" : "启用实时中文配音";
}

function stableTitle(transcriptionEnabled: boolean): string {
  return transcriptionEnabled
    ? "稳定单声线"
    : "稳定单声线（需开启输入、输出转写）";
}
