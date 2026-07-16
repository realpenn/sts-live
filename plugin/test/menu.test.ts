import { describe, expect, it, vi } from "vitest";

import {
  installMenu,
  type MenuAPI,
  type MenuItem,
} from "../src/menu";

class FakeMenu implements MenuAPI {
  added: MenuItem[] = [];
  updates = 0;

  item(
    title: string,
    action?: () => void | null,
    options: Partial<{ enabled: boolean; selected: boolean }> = {},
  ): MenuItem {
    return {
      title,
      enabled: options.enabled ?? true,
      selected: options.selected ?? false,
      action: action ?? (() => undefined),
    };
  }

  separator(): MenuItem {
    return this.item("---");
  }

  addItem(item: MenuItem): void {
    this.added.push(item);
  }

  forceUpdate(): void {
    this.updates += 1;
  }
}

describe("plugin menu", () => {
  it("installs every approved action and exposes current status", () => {
    const menu = new FakeMenu();
    const actions = {
      toggleEnabled: vi.fn(),
      openSettings: vi.fn(),
      setAPIKey: vi.fn(),
      setVoiceMode: vi.fn(),
      clearCurrentVideoCache: vi.fn(),
      openLogs: vi.fn(),
    };
    const controller = installMenu(menu, () => ({
      enabled: false,
      voiceMode: "characterized",
      transcriptionEnabled: true,
      status: "关闭",
    }), actions);

    expect(menu.added.map((item) => item.title)).toEqual([
      "启用实时中文配音",
      "打开设置…",
      "设置或更新 Gemini API Key…",
      "角色化声线",
      "稳定单声线",
      "当前状态：关闭",
      "---",
      "清除此视频缓存",
      "打开诊断日志目录",
    ]);
    menu.added[0].action();
    menu.added[4].action();
    expect(actions.toggleEnabled).toHaveBeenCalledOnce();
    expect(actions.setVoiceMode).toHaveBeenCalledWith("stable");

    controller.refresh();
    expect(menu.updates).toBe(1);
  });

  it("disables stable voice and explains its transcript dependency", () => {
    const menu = new FakeMenu();
    installMenu(menu, () => ({
      enabled: true,
      voiceMode: "characterized",
      transcriptionEnabled: false,
      status: "同步播放",
    }), {
      toggleEnabled: vi.fn(),
      openSettings: vi.fn(),
      setAPIKey: vi.fn(),
      setVoiceMode: vi.fn(),
      clearCurrentVideoCache: vi.fn(),
      openLogs: vi.fn(),
    });

    const stable = menu.added[4];
    expect(stable.title).toBe("稳定单声线（需开启输入、输出转写）");
    expect(stable.enabled).toBe(false);
  });
});
