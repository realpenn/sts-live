# STS Live

STS Live 是面向 IINA 1.4.4 的本机日语动画实时简体中文配音插件。IINA 插件负责播放器控制，本机 Swift sidecar 负责媒体解码、人声分离、对白路由、缓存和 Core Audio 输出；只有判定为对白的 PCM 会发送给 Gemini Live Translation。

当前版本是个人本机发行版，目标环境为 Apple Silicon、macOS 15 或更高版本。首次使用前请阅读[安装说明](docs/installation.md)、[安全与隐私](docs/security-and-privacy.md)和[故障排查](docs/troubleshooting.md)。

## 工作流程

```text
IINA → 本机 loopback 控制 → FFmpeg → HTDemucs → Silero VAD/YAMNet
                                             ├─ 歌曲/非对白：保留原声
                                             └─ 对白：Gemini 翻译音频
                                                       ↓
                         时间轴调度 → 混音 → 本地 ALAC 缓存 → Core Audio
```

默认目标缓冲为 8 秒，低水位为 3 秒。连续故障超过 15 秒后自动切回日语原声；中文缓冲恢复后，只在安全的对白间隙切回中文。任一时刻只允许一个活动播放器会话。

## 快速开始

准备 Xcode、IINA 1.4.4、Node.js 22、FFmpeg、ONNX Runtime，以及经 `Models/manifest.json` 校验的本地模型目录。安装脚本不会下载运行时可执行文件或模型，也不会创建 LaunchAgent/Login Item。

```bash
scripts/install-local.sh --dry-run
scripts/install-local.sh --models-dir /absolute/path/to/models
```

安装后使用无回显配置脚本设置 Gemini API Key：

```bash
scripts/configure-api-key.sh
```

脚本默认将凭据写入正式路径 `~/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env`；包含该文件的目录权限为 `0700`，文件权限为 `0600`。IINA 菜单中的“设置或更新 Gemini API Key…”使用同一正式路径。程序不会从旧 Keychain 条目、进程环境变量或命令行参数回退读取 API Key。

```bash
chmod 700 "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live"
chmod 600 "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env"
```

从源码验收时，可单独配置仓库根目录 `.env`。验收脚本优先读取仓库 `.env`，仅在其不存在时读取正式路径：

```bash
scripts/configure-api-key.sh --project
scripts/run-acceptance.sh --mode real-api-smoke --minutes 3
```

`.env` 受当前 macOS 账户权限和 FileVault 状态保护；同一账户下具备文件读取权限的进程仍可能读取凭据。删除对应 `.env` 即清除该位置的凭据。详细修复、删除和迁移命令见[安装说明](docs/installation.md)和[故障排查](docs/troubleshooting.md)。配置完成后，打开本地媒体并启用中文配音。

创建可分发插件包和本机数据载荷：

```bash
scripts/package.sh --models-dir /absolute/path/to/models
```

产物为 `.artifacts/sts-live.iinaplgz` 和 `.artifacts/release-data/`。详细目录约定及模型布局见[安装说明](docs/installation.md)。

## 开发验证

```bash
swift test --disable-sandbox
npm --prefix plugin ci
npm --prefix plugin test
npm --prefix plugin run typecheck
npm --prefix plugin run build
bash Tests/ScriptsTests/Task19Tests.sh
scripts/security-scan.sh .
```

真实 API 验收可能产生费用，只有验收脚本显示费用提示且用户在交互中明确确认后，才允许执行长片测试。

## 数据边界

- 本机保留：视频、原始音轨、分离后的底轨、模型、缓存、诊断数据和长期 API Key。
- 云端发送：选定对白的 16 kHz 单声道 PCM，以及 Gemini 会话所需的最小配置。
- 云端不发送：视频画面、完整媒体文件、歌曲/非对白音频、本地缓存和长期 API Key。
- 诊断模式默认关闭；日志必须通过凭据脱敏，并禁止记录完整音频或完整转写。

本项目的实现和验收以 [`docs/superpowers/specs/2026-07-15-iina-live-chinese-dubbing-design.md`](docs/superpowers/specs/2026-07-15-iina-live-chinese-dubbing-design.md) 为书面规范。
