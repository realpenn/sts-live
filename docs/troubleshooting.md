# 故障排查

## IINA 看不到插件

1. 确认 IINA 版本为 1.4.4；
2. 重新运行 `scripts/install-local.sh --dry-run` 检查路径；
3. 运行实际安装，确认插件目录中存在 `com.realpenn.sts-live.iinaplugin` 开发链接；
4. 完全退出并重新打开 IINA，在插件设置中启用 STS Live。

打包安装时，确认 `.artifacts/sts-live.iinaplgz` 非空，并使用 IINA 安装该文件。`.iinaplgz` 不包含模型数据，sidecar 和模型仍须安装到插件 `@data` 目录。

## 本地服务不可用

检查以下文件均属于当前用户，且目录权限没有向其他用户开放：

```text
@data/bin/sts-live-sidecar
@data/models/
@data/run/
```

sidecar 需要 `/opt/homebrew/bin/ffmpeg`、`/opt/homebrew/bin/ffprobe` 和 Homebrew ONNX Runtime。运行 `.artifacts/release-data/bin/sts-live-sidecar --version` 可验证二进制能否启动。不要手工复用旧的 `sidecar.json`；它包含一次性令牌，陈旧文件应由有所有权的 sidecar 清理。

## 模型校验失败

- `model artifact not found`：`--models-dir` 应指向包含组件子目录的根目录；
- `model checksum mismatch`：删除该本地工件并通过模型准备流程重新生成，禁止修改 manifest 来迁就未知文件；
- `converted YAMNet runtime not found`：确保 `yamnet-coreml-f32/` 下存在 `YAMNet.mlpackage` 或 `YAMNet.mlmodelc`；
- `selected separator is not ready`：仅可安装 manifest 中状态为 `ready` 的选定分离器。

安装器在全部校验完成前不会替换现有模型。

## 无法连接 Gemini

先使用无回显脚本重新配置正式 API Key，或在 IINA 菜单中选择“设置或更新 Gemini API Key…”：

```bash
scripts/configure-api-key.sh
```

正式凭据路径固定为 `~/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env`。源码验收可执行 `scripts/configure-api-key.sh --project` 写入仓库根目录 `.env`；验收脚本优先读取仓库 `.env`，仅在其不存在时读取正式路径。不要把 Key 作为环境变量、命令行参数粘贴到终端，也不要写入日志。

出现“权限不安全”时执行：

```bash
chmod 700 "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live"
chmod 600 "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env"
```

若文件是符号链接、所有者不是当前用户，或 `GEMINI_API_KEY` 缺失、重复或为空，请删除异常文件后重新运行配置脚本。仓库 `.env` 存在但无效时会因其优先级而阻止源码验收；修复或删除该文件后，验收脚本才会读取正式路径。程序不会从旧 Keychain 条目、进程环境变量或命令行参数自动回退。

常见状态：

- `authentication_failed`：`.env` 缺失、格式或权限不合规、Key 失效，或 ephemeral token 兑换被拒；
- `translation_unavailable`：网络、限流、会话恢复或翻译输出暂时不可用；
- `unsupported_speed`：播放速度不是 1.0，系统立即使用日语原声；
- `session_in_use`：已有另一个 IINA 播放器会话占用 sidecar。

连续故障时，系统先进入最长 15 秒保护暂停，再切回日语原声；缓冲恢复至目标水位后只在安全对白间隙切回中文。

## 删除或迁移凭据

删除 `.env` 即清除对应位置的凭据：

```bash
rm "$HOME/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env"
rm .env  # 仅删除当前仓库的源码验收凭据
```

旧版本曾使用 Keychain service `sts-live.gemini`、account `api-key`。现行程序不会读取或自动迁移该条目。确认新版 `.env` 已可用后，用户可自行在“钥匙串访问”中搜索 service `sts-live.gemini`、account `api-key` 并删除；程序不会主动删除旧条目。

## 没有声音、声音错位或 seek 后异常

- 确认 IINA 播放速度为 1.0；
- 暂停后继续，观察是否恢复缓冲；
- seek 会取消旧 generation 的解码、翻译、缓存写入和播放，短暂重新缓冲属于预期；
- 若旧音频仍出现，请保留时间点和稳定错误码，不要附完整媒体、音频或转写。

## 安全地提供诊断

诊断模式默认关闭。需要收集时仅短时开启，复现后立即关闭，并先执行：

```bash
scripts/security-scan.sh /path/to/diagnostics
```

扫描未通过时不要上传文件。即使扫描通过，也应人工确认其中没有完整转写、媒体路径中的私人信息或可识别音频内容。
