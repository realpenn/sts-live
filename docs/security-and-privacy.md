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

长期 API Key 只存储在 macOS Keychain。sidecar 通过官方 AuthTokenService 兑换受约束、单次使用、最长 30 分钟的 ephemeral token：

- HTTPS 兑换请求使用 `x-goog-api-key` 请求头；
- Live WebSocket 使用 `Authorization: Token <ephemeral-token>` 请求头；
- 两类凭据都不进入 URL、环境变量、命令行参数、插件偏好或会合文件；
- 进程内 Secret 在使用后清零；日志和错误消息统一脱敏。

本机插件与 sidecar 只通过 `127.0.0.1` 随机端口通信。每次 sidecar 生命周期生成一次性本机会话令牌，`sidecar.json` 以原子方式写入且权限为 `0600`；所有控制请求都必须携带 Bearer 认证。

## 本机存储

- 模型和 sidecar：IINA 插件 `.data/com.realpenn.sts-live/`；
- 运行时会合文件：`run/sidecar.json`，正常退出时删除；
- 配音缓存：本机约 20 秒 ALAC/CAF 分片，SHA-256 校验、原子提交，默认 20 GB LRU；
- API Key：macOS Keychain，不随缓存或插件目录迁移。

清理缓存不会删除 Keychain 凭据；删除插件目录也不等同于删除 Keychain 项。需要彻底移除时，请同时在“钥匙串访问”中删除 service `sts-live.gemini`、account `api-key`。

## 诊断与扫描

诊断模式默认关闭。开启后仍不得输出凭据、完整控制请求正文、完整转写、音频内容或 Gemini 原始帧。共享日志或诊断包前运行：

```bash
scripts/security-scan.sh /path/to/diagnostics
```

扫描器只报告受影响文件名，不回显疑似凭据内容；发现 Google API Key、认证头、ephemeral token 或私钥时返回非零。仓库和发布步骤也运行同一扫描。

## 真实 API 与费用

离线测试和 90 分钟稳定性测试默认使用假 Gemini 服务，不产生 Gemini API 费用。真实 API 冒烟测试只读取上述 Keychain 项；未配置时必须记录 `NOT_RUN_MISSING_USER_CREDENTIAL`，不得从其他位置寻找凭据。

真实 API 长片验收可能产生明显费用。验收脚本必须显示费用提示，并且只有用户在当次交互中明确确认后才能继续；环境变量、预设配置和无人值守 CI 均不得绕过确认。
