# 安全与隐私

## 云端数据范围

STS Live 在本机完成媒体读取、人声分离、VAD、歌曲/对白分类、时间轴调度、混音和缓存。只有路由器选中的对白片段会转换为 16 kHz 单声道 PCM 并发送给 Gemini Live Translation。

不会上传：

- 视频画面或完整媒体文件；
- 歌曲、纯音乐、环境声和分离后的底轨；
- 本地 ALAC/CAF 缓存；
- 长期 Gemini API Key；
- sidecar 会合文件中的本机会话令牌。

Gemini 可能返回音频与输入/输出转写；系统只将其用于当前翻译、声线状态判断和本地播放。日志禁止记录完整音频、完整转写或原始 WebSocket 帧。

## 凭据生命周期

长期 API Key 存储在固定 `.env` 文件。正式 sidecar 只读取 `~/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env`；源码验收优先读取仓库根目录 `.env`，仅在其不存在时读取正式路径。程序不从旧 Keychain 条目、进程环境变量、命令行参数、插件偏好或会合文件回退读取 API Key。

读取后的长期 Key 只用于通过官方 AuthTokenService 兑换受约束、单次使用、最长 30 分钟的 ephemeral token：

- HTTPS 兑换请求使用 `x-goog-api-key` 请求头；
- Live WebSocket 使用 `Authorization: Token <ephemeral-token>` 请求头；
- 长期 Key 不进入 Live WebSocket；两类凭据都不进入 URL、进程环境变量、命令行参数、插件偏好或会合文件；
- 进程内 Secret 在使用后清零；日志和错误消息统一脱敏。

本机插件与 sidecar 只通过 `127.0.0.1` 随机端口通信。每次 sidecar 生命周期生成一次性本机会话令牌，`sidecar.json` 以原子方式写入且权限为 `0600`；所有控制请求都必须携带 Bearer 认证。

## 本机存储

- 模型和 sidecar：IINA 插件 `.data/com.realpenn.sts-live/`；
- 运行时会合文件：`run/sidecar.json`，正常退出时删除；
- 配音缓存：本机约 20 秒 ALAC/CAF 分片，SHA-256 校验、原子提交，默认 20 GB LRU；
- API Key：正式路径 `.data/com.realpenn.sts-live/.env`，源码验收可另用仓库根目录 `.env`。

包含正式 `.env` 的目录权限固定为 `0700`，文件权限固定为 `0600`；符号链接、非当前用户所有者或更宽权限均被拒绝。该方案依赖当前 macOS 账户权限和 FileVault；同一账户下具备文件读取权限的进程可能读取 Key，不提供逐应用访问控制。

安装、打包和诊断流程不复制或收集 `.env`，仓库安全扫描也排除 `.env` 文件内容并检查其未被 Git 跟踪。清理缓存不删除凭据；删除正式 `.env` 或整个插件数据目录会清除正式凭据，删除仓库 `.env` 会清除源码验收凭据。

迁移历史：旧版本曾使用 Keychain service `sts-live.gemini`、account `api-key`。现行程序不会读取或自动迁移该条目；用户确认新版 `.env` 可用后，可自行在“钥匙串访问”中删除旧条目。

## 诊断与扫描

诊断模式默认关闭。开启后仍不得输出凭据、完整控制请求正文、完整转写、音频内容或 Gemini 原始帧。共享日志或诊断包前运行：

```bash
scripts/security-scan.sh /path/to/diagnostics
```

扫描器只报告受影响文件名，不回显疑似凭据内容；发现 Google API Key、认证头、ephemeral token 或私钥时返回非零。仓库和发布步骤也运行同一扫描。

## 真实 API 与费用

离线稳定性测试使用假 Gemini 服务，不产生 Gemini API 费用。本次真实 API 发布门禁为3分钟冒烟测试，只按上述固定 `.env` 优先级读取凭据；未配置时必须记录 `NOT_RUN_MISSING_USER_CREDENTIAL`，不得从其他位置寻找凭据。

90分钟真实 API 长片验收为可选长测，当前不作为本次收尾的必达门禁，也不得据此声称本次已完成90分钟真实长测。如后续执行，验收脚本必须显示费用提示，并且只有用户在当次交互中明确确认后才能继续；环境变量、预设配置和无人值守 CI 均不得绕过确认。
