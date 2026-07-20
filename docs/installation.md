# 本机安装

## 环境要求

- Apple Silicon Mac，macOS 15 或更高版本；
- IINA 1.4.4（应用内应包含 `Contents/MacOS/iina-plugin`）；
- 完整 Xcode 工具链；
- Node.js 22 与 npm；
- `/opt/homebrew/bin/ffmpeg`、`/opt/homebrew/bin/ffprobe`；
- Homebrew ONNX Runtime；
- 已在本机准备、且与 `Models/manifest.json` SHA-256 一致的模型工件。

安装脚本不访问网络，不下载模型或运行时可执行文件，不注册 LaunchAgent/Login Item。sidecar 由插件按需启动，并在无客户端、无活动会话后自行退出。

## 模型目录

`--models-dir` 指向模型实验室的输出根目录，默认值为 `.artifacts/models`：

```text
models/
├── htdemucs-mlx-f32/
│   ├── htdemucs.safetensors
│   └── htdemucs_config.json
├── silero-vad-v6/
│   └── silero_vad.onnx
└── yamnet-coreml-f32/
    ├── yamnet.h5、yamnet.py、params.py、features.py、类别表和 LICENSE
    └── YAMNet.mlpackage/（或已编译的 YAMNet.mlmodelc/）
```

脚本先校验 manifest 中列出的每个源工件，再安装 sidecar 实际使用的扁平化运行时目录。校验失败时不会替换现有模型。

## 预览与安装

先检查所有目标路径：

```bash
scripts/install-local.sh --dry-run
```

实际安装：

```bash
scripts/install-local.sh --models-dir /absolute/path/to/models
```

默认目标为：

```text
~/Library/Application Support/com.colliderli.iina/plugins/
├── .data/com.realpenn.sts-live/
│   ├── bin/sts-live-sidecar
│   ├── models/
│   ├── .env（用户配置后存在，权限 0600）
│   └── run/sidecar.json（仅运行时存在，权限 0600）
└── plugin.iinaplugin-dev → <repository>/plugin
```

`.data/com.realpenn.sts-live`、`bin`、`models` 和 `run` 只允许当前用户访问。sidecar 和模型使用临时目录校验后再原子替换；缓存和已配置的正式 `.env` 不会因重新安装而删除。发布包不包含 `.env`。

安装脚本调用 IINA 自带的 `iina-plugin link` 建立开发链接。重启 IINA 后，在插件设置中确认 STS Live 已启用。

## API Key

推荐在仓库根目录运行以下命令：

```bash
scripts/configure-api-key.sh
```

脚本从终端无回显读取 Key，默认写入以下正式路径：

```text
~/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env
```

IINA 的“STS Live”菜单仍提供“设置或更新 Gemini API Key…”，其安全输入框写入同一文件。包含 `.env` 的目录权限应为 `0700`，文件权限应为 `0600`；程序还会拒绝符号链接、非当前用户所有者或权限更宽的文件。需要修复权限时执行：

```bash
chmod 700 "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live"
chmod 600 "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env"
```

源码验收可改为配置仓库根目录 `.env`，随后执行本次真实 API 门禁：

```bash
scripts/configure-api-key.sh --project
scripts/run-acceptance.sh --mode real-api-smoke --minutes 3
```

验收脚本优先读取仓库根目录 `.env`，仅在该文件不存在时读取正式路径。正式 sidecar 只读取正式路径。两者都不会从旧 Keychain 条目、进程环境变量、命令行参数、插件偏好或会合文件回退读取 API Key。

`.env` 的保护边界是当前 macOS 账户、文件权限和 FileVault；同一账户下具备文件读取权限的进程仍可能读取 Key。不要把 Key 写入 shell 环境、命令参数、issue、PR、日志或未经约定的其他文件。删除对应 `.env` 即清除该位置的凭据：

```bash
rm "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env"
rm .env  # 仅删除当前仓库的源码验收凭据
```

真实 API 测试的数据范围和费用提示见[安全与隐私](security-and-privacy.md)。

## 打包

```bash
scripts/package.sh --models-dir /absolute/path/to/models
```

脚本依次执行 Release sidecar 构建、`npm ci`、TypeScript 检查和插件构建、模型 SHA-256 校验、运行时数据暂存及 IINA CLI 打包，生成：

- `.artifacts/sts-live.iinaplgz`：IINA 插件；
- `.artifacts/release-data/bin/sts-live-sidecar`：Release sidecar；
- `.artifacts/release-data/models/`：已校验模型及 manifest。

`--skip-models` 只用于 CI 验证打包机械流程，产物会带有 `MODELS_SKIPPED` 标记，不得作为可发布数据载荷。
