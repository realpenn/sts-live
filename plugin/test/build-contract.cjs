const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { Script } = require("node:vm");

const bundlePath = join(__dirname, "..", "dist", "main.js");
const bundle = readFileSync(bundlePath, "utf8");

const script = new Script(bundle, { filename: "dist/main.js" });
const menuTitles = [];
const preferenceDefaults = {
  targetBufferSeconds: 8,
  japaneseResidualDB: -24,
  voiceMode: "characterized",
  cacheLimitGB: 20,
  transcriptionEnabled: true,
  diagnosticsEnabled: false,
};
const noop = () => {};
const iina = {
  console: { log: noop, error: noop },
  core: {
    audio: {
      id: 1,
      volume: 100,
      muted: false,
      tracks: [],
      currentTrack: null,
    },
    status: {
      idle: false,
      paused: true,
      position: 0,
      speed: 1,
      url: "file:///tmp/test.mkv",
    },
    pause: noop,
    resume: noop,
    osd: noop,
  },
  event: {
    on: (event) => event,
    off: noop,
  },
  file: {
    read: () => "",
    delete: noop,
  },
  http: {
    get: async () => ({ statusCode: 200 }),
    post: async () => ({ statusCode: 200 }),
  },
  menu: {
    item: (title, action, options) => ({ title, action, options }),
    separator: () => ({ title: "separator" }),
    addItem: (item) => menuTitles.push(item.title),
    forceUpdate: noop,
  },
  preferences: {
    get: (key) => preferenceDefaults[key],
    set: noop,
    sync: noop,
  },
  utils: {
    ask: () => false,
    exec: async () => ({ status: 0, stdout: "", stderr: "" }),
    fileInPath: () => false,
    open: () => false,
    resolvePath: (path) => path,
  },
};

script.runInNewContext({
  clearInterval,
  clearTimeout,
  iina,
  Promise,
  setInterval,
  setTimeout,
});

assert(menuTitles.includes("启用实时中文配音"));
assert(menuTitles.includes("设置或更新 Gemini API Key…"));
process.stdout.write("IINA classic-script bundle contract passed\n");
