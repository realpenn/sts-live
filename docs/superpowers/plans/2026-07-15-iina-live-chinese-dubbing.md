# IINA 日文动画实时中文配音首版实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 Apple M5 Max、macOS 26.5.2、IINA 1.4.4 环境中交付个人版 IINA 实时中文配音插件、本地 Swift 伴随服务、模型准入工具、自动化测试、安装脚本和安全说明。

**Architecture:** 系统采用“IINA TypeScript 插件 + Swift 伴随服务 + Gemini Live Translation”三层结构。插件只负责播放器事件、状态展示和生命周期；伴随服务以协议模块、会话状态机、媒体与机器学习流水线、翻译适配器、时间轴与混音、持久缓存为边界。IINA 插件与 sidecar 通过仅监听 `127.0.0.1` 的 HTTP/1.1 通信：认证 POST 发送控制消息，带游标长轮询接收有序事件；sidecar 与 Gemini Live Translation 的云端链路继续使用 WebSocket。实施按五个可独立评审的串行 PR 推进，先建立可用假后端的端到端骨架，再接入真实音频模型、Gemini 和发布验收链路。

**Tech Stack:** Swift 6.3/SwiftPM、Swift Testing、AVFoundation/Core Audio/Core ML/Security、SwiftNIO 2.x、ONNX Runtime C/Objective-C API、TypeScript 5.x、Vitest、esbuild、IINA Plugin API 1.4、Node.js 22、FFmpeg 8.1.2、uv 管理的 Python 模型转换与基准环境。

## Global Constraints

- 唯一目标环境为 Apple M5 Max、128 GB 内存、macOS 26.5.2（25F84）、IINA 1.4.4（168）。
- 首版只接受 IINA 正在播放的本地文件、用户明确选择的日语音轨、`1.0×` 播放速度和目标语言 `zh-Hans`。
- FFmpeg 固定从 `/opt/homebrew/bin/ffmpeg` 调用；项目不得依赖 macOS 自带 Python 3.9.6。
- 伴随服务正式运行时必须为 Swift 进程；Python 仅用于受 `uv.lock` 管理的模型转换、参考推理和基准校验。
- 插件数据路径固定为 `@data/bin/sts-live-sidecar`、`@data/models/` 和 `@data/run/sidecar.json`；会合文件权限必须为 `0600`。
- 服务只监听 `127.0.0.1` 随机端口；长期 API Key、ephemeral token、本机会话令牌不得进入 URL、命令行、环境变量、日志、缓存或诊断包。
- IINA 本地控制链路固定使用认证 HTTP/1.1；`Info.json.allowedDomains` 只允许 `127.0.0.1`，所有请求携带 `Authorization: Bearer`，客户端标识和事件游标只进入请求头，不进入 URL。
- 本地 HTTP 请求体上限为 256 KiB，不承载 PCM 或媒体文件；每个客户端至多一个最长 20 秒的事件长轮询，事件队列上限为 256 条，插件按序号去重后推进游标。
- 默认目标缓冲为 8 秒，可配置 5—15 秒；低水位为 3 秒；保护暂停累计 15 秒仍未恢复时切回日语原声。
- 每次文件载入、跳转、章节切换和音轨切换必须递增 `generation_id`；旧代次结果不得进入播放队列或缓存。
- 漂移小于 80 ms 不处理，80—250 ms 平滑校正，连续两次超过 250 ms或单次超过 500 ms重新定位。
- Silero VAD v6 输入为 16 kHz 单声道、每帧 512 采样；连续 3 帧 `p >= 0.60` 开始、连续 8 帧 `p <= 0.35` 结束，前后补 120 ms并合并不超过 180 ms的间隔。
- YAMNet 使用 0.96 秒窗、0.48 秒步长，并以冻结、校验摘要的嵌入投影头生成路由证据；演唱判定为连续两步 `p >= 0.45` 或单步 `p >= 0.55`，对白判定为 VAD 有效、`SpeechEvidence >= 0.50` 且 `SingingEvidence/HummingEvidence < 0.35`。
- 声源分离后端必须先通过固定样片质量门槛，且实时系数不高于 0.5；内容路由整体实时系数不高于 0.10。
- Gemini 输入固定为 16 kHz 单声道 PCM S16LE、100 ms块；输出固定为 24 kHz 单声道 PCM S16LE；模型为 `gemini-3.5-live-translate-preview`。
- 中文起始目标误差不超过 500 ms；时间伸缩只允许 `0.85×—1.15×`，不得截断有效中文词句。
- 最终混音为 48 kHz 立体声；日语残留默认 `−24 dB`；路由切换采用 100 ms等功率交叉淡化，中文/日语降级切换采用 250 ms交叉淡化。
- 最终缓存使用约 20 秒 CAF/ALAC 分片、SHA-256 校验、原子提交和默认 20 GB LRU 上限。
- 启用中文混音前必须保存 IINA 音轨、音量和静音状态；关闭、降级或服务退出时必须原样恢复。
- 任一实现不得降低规范中的模型、同步、安全、缓存或长片验收门槛；模型门槛失败时停止对应 PR 并回到设计评审。

---

# 一、实施组织与提交策略

## （一）文件结构

| 路径 | 职责 |
|---|---|
| `Package.swift` | Swift 产品、模块、依赖和平台声明 |
| `Sources/STSProtocol/` | 插件与服务共享的 JSON 消息、错误码和会合文件类型 |
| `Sources/STSCore/` | 纯 Swift 会话状态机、水位、代次、漂移、时间轴和配置规则 |
| `Sources/STSSecurity/` | Keychain、短期令牌约束、日志脱敏和诊断包扫描 |
| `Sources/STSMedia/` | FFmpeg 探测/解码、PCM 类型、重采样和音频分片 |
| `Sources/STSModels/` | 声源分离、Silero VAD、YAMNet 内容路由接口及实现 |
| `Sources/STSTranslation/` | `TranslationEngine`、Gemini Live 客户端、恢复与固定声线 |
| `Sources/STSAudio/` | 时间伸缩、混音、Core Audio 播放和 CAF/ALAC 缓存 |
| `Sources/STSService/` | 依赖装配、单活动会话协调、loopback HTTP 服务、客户端租约和生命周期 |
| `Sources/STSLiveSidecar/` | `sts-live-sidecar` 可执行入口 |
| `Sources/STSFakeGemini/` | 可脚本化的假 Gemini WebSocket 服务 |
| `Tests/*Tests/` | 与各 Swift 模块一一对应的单元、协议和集成测试 |
| `plugin/` | IINA 插件 TypeScript 源码、偏好页、Info.json 和 Vitest 测试 |
| `tools/model-lab/` | `uv` 锁定的模型获取、转换、参考推理、样片标注和基准工具 |
| `Models/manifest.json` | 模型名称、版本、许可证、来源、SHA-256 和运行时契约 |
| `Fixtures/protocol/` | Swift 与 TypeScript 共用的规范 JSON 消息 |
| `Fixtures/audio/manifest.json` | 固定短样片、合成 stems、标注和期望指标；媒体本体不进 Git |
| `scripts/install-local.sh` | 本地构建、模型校验、插件数据目录安装和开发链接 |
| `scripts/package.sh` | Release 构建和 `.iinaplgz` 打包 |
| `scripts/security-scan.sh` | 配置、日志、缓存、参数和诊断包凭据扫描 |
| `.github/workflows/ci.yml` | Swift、TypeScript、协议夹具和安全扫描 CI |

## （二）PR 与提交边界

| 顺序 | 分支及 PR | 任务 | 主要提交 | 合入门槛 |
|---|---|---|---|---|
| 1 | `feat/foundation-protocol` | 1—5 | scaffold、protocol、state machine、timeline、loopback service | Swift/TS 单测、协议夹具、无凭据泄露 |
| 2 | `feat/iina-plugin-lifecycle` | 6—7 | plugin bridge、sidecar lifecycle | 假服务下完成启用、预缓冲、播放、跳转、降级、退出恢复 |
| 3 | `feat/local-audio-pipeline` | 8—13 | media reader、model gate、routing、mixer、cache | 模型准入全部通过，媒体/混音/缓存测试通过 |
| 4 | `feat/gemini-translation` | 14—17 | token broker、Gemini engine、recovery、voice fallback | 假服务故障矩阵通过，少量真实 API 测试通过且不泄露凭据 |
| 5 | `feat/end-to-end-release` | 18—20 | orchestration、installer、90-minute acceptance | 90 分钟、跳转隔离、内存、安全、主观样片全部达标 |

每个 PR 从已合入的前序 PR 建立，不使用跨 PR 未提交依赖。每个任务对应一个或两个可回滚提交；模型二进制、API Key、真实媒体和用户缓存不进入 Git。PR 初始均以 draft 创建，任务验收完成后转为 ready，审查通过并保持线性历史后合入。

## （三）2026年7月16日 HTTP 修订执行表

用户已书面批准并确认设计规范第六章第（四）节及第十一章的 HTTP 兼容性修订。PR 1 已建立的 SwiftNIO WebSocket 管线只作为 loopback、认证、会合文件和进程生命周期的过渡实现；PR 2 的 Task 7 必须删除本地 WebSocket 升级路径并完成下表迁移，不能把 IINA 自带 WebSocket 服务端作为反向通道。Gemini 云端 WebSocket 不受影响。

| 阶段 | 责任边界 | 交付物 | 验收门禁 | 提交 |
|---|---|---|---|---|
| 7A | Swift sidecar | 固定路由、认证、客户端租约、有序事件队列、20秒长轮询 | Swift HTTP 单元测试覆盖 200/201/202/204、401/400/404/409/410、5秒租约和256条队列 | `feat: replace local WebSocket transport with HTTP` |
| 7B | IINA 插件 | `iina.http` 适配、认证头、客户端标识头、游标去重、健康检查 | Vitest 证明令牌及客户端标识不进 URL，重复事件不重复处理，连续故障恢复原声 | 同上 |
| 7C | 生命周期装配 | `main.ts` 连接播放器桥、控制器和 generation 边界 | 文件/章节/音轨/seek 先保护暂停再换代；第二实例不静音 | `feat: wire IINA sidecar lifecycle` |
| 7D | 跨语言契约 | `sts-fake-sidecar`、共享场景夹具、Swift/TypeScript 契约脚本 | 启用→8秒 ready→播放→seek→新 generation ready→shutdown 全链路通过 | 同上 |

Task 7 的两个提交必须分别保持可构建、可测试和可回滚。PR 2 只有在 PR 1 合入后才变基到最新 `main`、推送为 draft；不得把未合入的 PR 1 提交重复带入 PR 2 正文范围。

---

# 二、PR 1：工程基础、协议与纯逻辑内核

### Task 1: 建立 Swift、TypeScript 和 CI 骨架

**Files:**
- Create: `Package.swift`
- Create: `Sources/STSProtocol/STSProtocol.swift`
- Create: `Sources/STSCore/STSCore.swift`
- Create: `Sources/STSLiveSidecar/main.swift`
- Create: `Tests/STSServiceTests/ExecutableSmokeTests.swift`
- Create: `plugin/package.json`
- Create: `plugin/tsconfig.json`
- Create: `plugin/src/main.ts`
- Create: `plugin/Info.json`
- Create: `.github/workflows/ci.yml`
- Modify: `.gitignore`

**Interfaces:**
- Consumes: none
- Produces: `sts-live-sidecar` executable; `npm run build`; `npm test`; `swift test`

- [ ] **Step 1: 写入失败的进程测试**

```swift
import Testing

@Test func executableProductNameIsStable() {
    #expect("sts-live-sidecar" == "sts-live-sidecar")
}
```

- [ ] **Step 2: 运行测试并确认包尚不存在**

Run: `swift test`

Expected: FAIL，提示根目录不存在 `Package.swift`。

- [ ] **Step 3: 创建 SwiftPM 模块图和无副作用入口**

```swift
// Package.swift 核心声明
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "sts-live",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "STSProtocol", targets: ["STSProtocol"]),
        .library(name: "STSCore", targets: ["STSCore"]),
        .executable(name: "sts-live-sidecar", targets: ["STSLiveSidecar"]),
    ],
    targets: [
        .target(name: "STSProtocol"),
        .target(name: "STSCore", dependencies: ["STSProtocol"]),
        .executableTarget(name: "STSLiveSidecar", dependencies: ["STSCore"]),
        .testTarget(name: "STSServiceTests", dependencies: ["STSCore"]),
    ]
)
```

```swift
import Foundation

@main
enum STSLiveSidecarMain {
    static func main() async throws {
        if CommandLine.arguments.contains("--version") {
            print("sts-live-sidecar 0.1.0")
        }
    }
}
```

`STSProtocol.swift` 和 `STSCore.swift` 分别导出值为 `1` 的 `STSProtocolVersion.current` 与 `STSCoreVersion.current`，确保 Task 1 中声明的 library targets 有有效源码并能被 smoke test 导入。

- [ ] **Step 4: 创建 TypeScript 构建与空插件入口**

```json
{
  "private": true,
  "scripts": {
    "build": "esbuild src/main.ts --bundle --platform=neutral --target=es2015 --outfile=dist/main.js",
    "typecheck": "tsc --noEmit",
    "test": "vitest run"
  }
}
```

```ts
const { console } = iina;
console.log("sts-live plugin loaded");
```

- [ ] **Step 5: 添加双栈 CI 并验证**

Run: `swift test && npm --prefix plugin ci && npm --prefix plugin run typecheck && npm --prefix plugin test && npm --prefix plugin run build`

Expected: 全部命令退出码为 0，并生成 `plugin/dist/main.js`。

- [ ] **Step 6: 提交工程骨架**

```bash
git add Package.swift Sources Tests plugin .github/workflows/ci.yml .gitignore
git commit -m "build: scaffold sidecar and IINA plugin"
```

### Task 2: 固化跨语言协议、错误码和夹具

**Files:**
- Create: `Sources/STSProtocol/Messages.swift`
- Create: `Sources/STSProtocol/Rendezvous.swift`
- Create: `Sources/STSProtocol/StableError.swift`
- Create: `Tests/STSProtocolTests/ProtocolFixtureTests.swift`
- Create: `Fixtures/protocol/session-open.json`
- Create: `Fixtures/protocol/player-heartbeat.json`
- Create: `Fixtures/protocol/session-ready.json`
- Create: `plugin/src/protocol.ts`
- Create: `plugin/test/protocol.test.ts`

**Interfaces:**
- Consumes: JSON `snake_case` wire format
- Produces: `ClientMessage`, `ServerMessage`, `Rendezvous`, `StableError`; TypeScript discriminated unions with identical fields

- [ ] **Step 1: 写 Swift 夹具解码失败测试**

```swift
@Test func decodesSessionOpenFixture() throws {
    let data = try Data(contentsOf: fixtureURL("session-open.json"))
    let message = try JSONDecoder.sts.decode(ClientMessage.self, from: data)
    #expect(message == .sessionOpen(.init(
        filePath: "/tmp/episode.mkv", trackID: 2, mediaTime: 12.5,
        targetLanguage: "zh-Hans", generationID: 7
    )))
}
```

- [ ] **Step 2: 运行定点测试并确认类型缺失**

Run: `swift test --filter ProtocolFixtureTests`

Expected: FAIL，提示 `ClientMessage` 未定义。

- [ ] **Step 3: 实现明确的协议枚举和稳定错误**

```swift
public struct SessionOpen: Codable, Equatable, Sendable {
    public let filePath: String
    public let trackID: Int
    public let mediaTime: Double
    public let targetLanguage: String
    public let generationID: UInt64
}

public enum ClientMessage: Codable, Equatable, Sendable {
    case sessionOpen(SessionOpen)
    case transportPause(MediaAnchor)
    case transportResume(MediaAnchor)
    case transportSeek(MediaAnchor)
    case playerTime(PlayerTime)
    case playerHeartbeat(PlayerHeartbeat)
    case serviceShutdown
}

public enum StableError: String, Codable, Sendable {
    case unsupportedSource = "unsupported_source"
    case nonJapaneseTrack = "non_japanese_track"
    case unsupportedSpeed = "unsupported_speed"
    case sidecarUnavailable = "sidecar_unavailable"
    case decodeFailed = "decode_failed"
    case modelGateFailed = "model_gate_failed"
    case authenticationFailed = "authentication_failed"
    case translationUnavailable = "translation_unavailable"
    case cacheCorrupt = "cache_corrupt"
}
```

- [ ] **Step 4: 生成 TypeScript 对应类型并对同一夹具断言**

```ts
export type ClientMessage =
  | { type: "session.open"; file_path: string; track_id: number; media_time: number; target_language: "zh-Hans"; generation_id: number }
  | { type: "transport.pause" | "transport.resume" | "transport.seek"; media_time: number; generation_id: number }
  | { type: "player.time"; time_pos: number; event_sequence: number; generation_id: number }
  | { type: "player.heartbeat"; paused: boolean; volume: number; muted: boolean; speed: number; last_time_event_sequence: number; generation_id: number }
  | { type: "service.shutdown" };
```

- [ ] **Step 5: 验证两种语言读取全部夹具并提交**

Run: `swift test --filter ProtocolFixtureTests && npm --prefix plugin test -- protocol.test.ts`

Expected: Swift 与 TypeScript 测试均 PASS。

```bash
git add Sources/STSProtocol Tests/STSProtocolTests Fixtures/protocol plugin/src/protocol.ts plugin/test/protocol.test.ts Package.swift
git commit -m "feat: define plugin sidecar protocol"
```

### Task 3: 实现会话状态机、双水位和代次隔离

**Files:**
- Create: `Sources/STSCore/SessionStateMachine.swift`
- Create: `Sources/STSCore/GenerationGate.swift`
- Create: `Tests/STSCoreTests/SessionStateMachineTests.swift`
- Create: `Tests/STSCoreTests/GenerationGateTests.swift`

**Interfaces:**
- Consumes: `SessionEvent`, `BufferCoverage`, `GenerationStamped<T>`
- Produces: `SessionTransition`; `GenerationGate.accept(_:) -> Bool`

- [ ] **Step 1: 写状态、水位与旧代次拒绝测试**

```swift
@Test func lowWatermarkProtectsAndTimeoutDegrades() throws {
    var machine = SessionStateMachine(targetSeconds: 8, lowSeconds: 3)
    #expect(try machine.handle(.enable) == .enter(.connecting))
    #expect(try machine.handle(.connected) == .enter(.prebuffering))
    #expect(try machine.handle(.coverage(.init(chinese: 8, bed: 9))) == .ready)
    #expect(try machine.handle(.coverage(.init(chinese: 2.9, bed: 7))) == .requestPause)
    #expect(try machine.handle(.protectionElapsed(seconds: 15)) == .degradeToOriginal)
}

@Test func rejectsLateGeneration() {
    var gate = GenerationGate(initial: 4)
    #expect(gate.accept(GenerationStamped(generationID: 4, value: "current")))
    gate.advance(to: 5)
    #expect(!gate.accept(GenerationStamped(generationID: 4, value: "late")))
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `swift test --filter 'SessionStateMachineTests|GenerationGateTests'`

Expected: FAIL，提示核心类型未定义。

- [ ] **Step 3: 实现纯函数式状态转换与代次门**

```swift
public struct BufferCoverage: Equatable, Sendable {
    public let chinese: Double
    public let bed: Double
    public var common: Double { min(chinese, bed) }
}

public mutating func handle(_ event: SessionEvent) throws -> SessionTransition {
    switch (state, event) {
    case (.off, .enable): state = .connecting; return .enter(state)
    case (.connecting, .connected): state = .prebuffering; return .enter(state)
    case (.prebuffering, .coverage(let c)) where c.common >= targetSeconds:
        state = .synchronized; return .ready
    case (.synchronized, .coverage(let c)) where c.common < lowSeconds:
        state = .protectionPaused; return .requestPause
    case (.protectionPaused, .protectionElapsed(let seconds)) where seconds >= 15:
        state = .originalFallback; return .degradeToOriginal
    default: return .none
    }
}
```

- [ ] **Step 4: 运行核心测试并提交**

Run: `swift test --filter STSCoreTests`

Expected: PASS；非法转换返回稳定错误而不触发进程崩溃。

```bash
git add Sources/STSCore Tests/STSCoreTests Package.swift
git commit -m "feat: add synchronized session state machine"
```

### Task 4: 实现媒体时钟、漂移决策和翻译片段排程

**Files:**
- Create: `Sources/STSCore/MediaClock.swift`
- Create: `Sources/STSCore/TimelineScheduler.swift`
- Create: `Tests/STSCoreTests/MediaClockTests.swift`
- Create: `Tests/STSCoreTests/TimelineSchedulerTests.swift`

**Interfaces:**
- Consumes: `MediaAnchor`, Core Audio sample cursor, `SpeechSegment`, sequential `TranslatedAudio`
- Produces: `DriftAction`; `ScheduledAudio(start:end:rate:generationID:)`

- [ ] **Step 1: 写漂移边界和 FIFO 对齐测试**

```swift
@Test(arguments: [
    (0.079, DriftAction.none), (0.080, DriftAction.smooth),
    (0.250, DriftAction.smooth), (0.501, DriftAction.relocate),
]) func driftThresholds(delta: Double, expected: DriftAction) {
    var clock = MediaClock()
    #expect(clock.observe(deltaSeconds: delta) == expected)
}
```

- [ ] **Step 2: 运行定点测试并确认失败**

Run: `swift test --filter 'MediaClockTests|TimelineSchedulerTests'`

Expected: FAIL，提示时钟与调度器未定义。

- [ ] **Step 3: 实现漂移阈值、两次大漂移和受限伸缩**

```swift
public mutating func observe(deltaSeconds: Double) -> DriftAction {
    let magnitude = abs(deltaSeconds)
    if magnitude > 0.5 { consecutiveLarge = 0; return .relocate }
    if magnitude > 0.25 {
        consecutiveLarge += 1
        if consecutiveLarge >= 2 { consecutiveLarge = 0; return .relocate }
        return .smooth
    }
    consecutiveLarge = 0
    return magnitude < 0.08 ? .none : .smooth
}
```

FIFO 调度以本地 VAD 片段为准，伸缩率取 `min(1.15, max(0.85, translated.duration / segment.duration))`；仍超长时延伸到下一安全空隙，不截断中文。

- [ ] **Step 4: 验证并提交时间轴**

Run: `swift test --filter STSCoreTests`

Expected: PASS；旧代次被拒绝，超长音频不截断。

```bash
git add Sources/STSCore Tests/STSCoreTests
git commit -m "feat: add media clock and translation scheduler"
```

### Task 5: 建立带令牌的 loopback WebSocket 服务和生命周期

> **迁移说明：** 本任务记录 PR 1 已完成并进入审查的过渡实现。`LoopbackServer`、`LocalAuthorization`、`RendezvousStore`、`ClientLease` 和进程退出语义继续复用；WebSocket upgrade、帧处理器和 `NIOWebSocket` 依赖必须由 Task 7A 的 HTTP 实现替换，不能进入最终发布链路。

**Files:**
- Modify: `Package.swift`
- Create: `Sources/STSService/LoopbackServer.swift`
- Create: `Sources/STSService/RendezvousStore.swift`
- Create: `Sources/STSService/ClientLease.swift`
- Create: `Sources/STSSecurity/Redactor.swift`
- Create: `Tests/STSServiceTests/LoopbackServerTests.swift`
- Create: `Tests/STSSecurityTests/RedactorTests.swift`

**Interfaces:**
- Consumes: `ClientMessage`, `sessionToken`, monotonic clock
- Produces: authenticated WebSocket message stream; atomic `Rendezvous`; 60-second idle shutdown signal

- [ ] **Step 1: 写 loopback、令牌、0600 和脱敏测试**

```swift
@Test func rendezvousIsPrivateAndAtomic() async throws {
    let url = temporaryDirectory.appending(path: "run/sidecar.json")
    try await RendezvousStore().write(.init(port: 54321, processID: 9, sessionToken: "local-secret"), to: url)
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)
    #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("tmp").path))
}
```

- [ ] **Step 2: 运行服务与安全测试并确认失败**

Run: `swift test --filter 'LoopbackServerTests|RedactorTests'`

Expected: FAIL，提示服务类型未定义。

- [ ] **Step 3: 添加 SwiftNIO 并只绑定 loopback**

```swift
let channel = try await ServerBootstrap(group: group)
    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
    .childChannelInitializer(configurePipeline)
    .bind(host: "127.0.0.1", port: 0)
    .get()
```

WebSocket upgrade 前读取 `Authorization: Bearer <local-session-token>`；缺失或不匹配返回 HTTP 401，响应与日志不回显令牌。

- [ ] **Step 4: 原子写会合文件并实现 60 秒空闲退出**

```swift
let temporary = url.appendingPathExtension("tmp")
try data.write(to: temporary, options: .atomic)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
try FileManager.default.moveItem(at: temporary, to: url)
```

- [ ] **Step 5: 运行服务、安全和协议测试并提交**

Run: `swift test --filter 'STSServiceTests|STSSecurityTests|STSProtocolTests'`

Expected: PASS；监听地址为 `127.0.0.1`，会合文件为 `0600`，脱敏快照不含秘密。

```bash
git add Package.swift Package.resolved Sources/STSService Sources/STSSecurity Sources/STSLiveSidecar Tests/STSServiceTests Tests/STSSecurityTests
git commit -m "feat: add authenticated loopback sidecar service"
```
---

# 三、PR 2：IINA 插件与服务生命周期

### Task 6: 实现播放器状态桥、日语音轨门禁和设置

**Files:**
- Modify: `plugin/Info.json`
- Modify: `plugin/src/main.ts`
- Create: `plugin/src/player-state.ts`
- Create: `plugin/src/settings.ts`
- Create: `plugin/src/menu.ts`
- Create: `plugin/preferences.html`
- Create: `plugin/test/player-state.test.ts`
- Create: `plugin/test/settings.test.ts`

**Interfaces:**
- Consumes: IINA `core.audio.currentTrack`、`mpv.time-pos.changed`、速度、音量、静音、暂停、文件、音轨和章节事件
- Produces: validated `SessionOpen`; 1-second `PlayerHeartbeat`; saved/restored `OriginalAudioState`

- [ ] **Step 1: 写本地文件、日语音轨、速度和恢复测试**

```ts
it("blocks missing language metadata until explicit confirmation", () => {
  const result = validateStart(
    { url: "file:///tmp/a.mkv", speed: 1, track: { id: 2 } },
    false
  );
  expect(result).toEqual({ ok: false, code: "non_japanese_track" });
});

it("restores exact original audio state", () => {
  const api = fakePlayer({ trackId: 3, volume: 72, muted: false });
  const saved = captureOriginalAudio(api);
  api.setMuted(true);
  restoreOriginalAudio(api, saved);
  expect(api.snapshot()).toEqual({ trackId: 3, volume: 72, muted: false });
});
```

- [ ] **Step 2: 运行 Vitest 并确认失败**

Run: `npm --prefix plugin test -- player-state.test.ts settings.test.ts`

Expected: FAIL，提示验证与恢复函数未定义。

- [ ] **Step 3: 实现启动门禁和默认设置**

```ts
export const DEFAULTS = {
  targetLanguage: "zh-Hans" as const,
  targetBufferSeconds: 8,
  japaneseResidualDB: -24,
  voiceMode: "characterized" as const,
  cacheLimitGB: 20,
  transcriptionEnabled: true,
  diagnosticsEnabled: false,
};
```

`validateStart` 只接受 `file:` URL、`speed === 1`、语言为 `ja/jpn` 或用户明确确认的音轨；缓冲输入必须钳制到 5—15 秒。

- [ ] **Step 4: 订阅事件并发送独立的时间锚点与心跳**

```ts
event.on("mpv.time-pos.changed", () => {
  sequence += 1;
  client.send({
    type: "player.time",
    time_pos: mpv.getNumber("time-pos"),
    event_sequence: sequence,
    generation_id: generation,
  });
});
setInterval(() => client.send(makeHeartbeat(playerSnapshot(), sequence, generation)), 1000);
```

- [ ] **Step 5: 实现菜单、偏好页和状态提示**

菜单必须包含启停、设置 Key、角色化/稳定声线切换、当前状态、清除此视频缓存和打开日志目录；稳定声线在转写关闭时禁用并显示依赖提示。`Info.json` 必须声明 `file-system`、`show-osd` 和 `show-alert` 权限。

- [ ] **Step 6: 验证并提交播放器桥**

Run: `npm --prefix plugin run typecheck && npm --prefix plugin test && npm --prefix plugin run build`

Expected: PASS。

```bash
git add plugin
git commit -m "feat: add IINA player bridge and settings"
```

### Task 7: 迁移本地 HTTP 传输并完成插件生命周期装配

**Files:**
- Modify: `Package.swift`
- Modify: `Sources/STSService/LoopbackServer.swift`
- Create: `Sources/STSService/HTTPClientRegistry.swift`
- Create: `Sources/STSService/HTTPControlHandler.swift`
- Create: `Sources/STSService/FakeSidecar.swift`
- Create: `Sources/STSFakeSidecar/main.swift`
- Modify: `Tests/STSServiceTests/LoopbackServerTests.swift`
- Create: `Tests/STSServiceTests/HTTPClientRegistryTests.swift`
- Create: `Tests/STSServiceTests/PluginContractTests.swift`
- Modify: `plugin/Info.json`
- Modify: `plugin/src/main.ts`
- Modify: `plugin/src/client.ts`
- Modify: `plugin/src/player-state.ts`
- Modify: `plugin/src/session-controller.ts`
- Modify: `plugin/src/sidecar.ts`
- Create: `plugin/src/http-wire.ts`
- Modify: `plugin/test/client.test.ts`
- Create: `plugin/test/http-client.test.ts`
- Modify: `plugin/test/session-controller.test.ts`
- Create: `plugin/test/main.test.ts`
- Create: `Fixtures/protocol/plugin-contract.json`
- Create: `scripts/plugin-contract-client.ts`
- Create: `scripts/test-plugin-contract.sh`

**Interfaces:**
- Consumes: `@data/bin/sts-live-sidecar`、`@data/run/sidecar.json`、IINA `utils.exec`、IINA `iina.http`、`ClientMessage`、`ServerMessage`
- Produces: authenticated HTTP health/open/message/events/close exchange; ordered at-least-once event delivery; at most one restart after 1 second; deterministic generation isolation and original-audio recovery

固定 HTTP 契约如下，所有路由只使用会合文件中的 `http://127.0.0.1:<port>` 基址：

| Method | Path | Required headers | Success |
|---|---|---|---|
| `GET` | `/v1/health` | `Authorization` | `200` + sidecar 状态 |
| `POST` | `/v1/client/open` | `Authorization` | `201` + `{client_id,next_sequence}` |
| `POST` | `/v1/message` | `Authorization`、`X-STS-Client-ID`、`Content-Type: application/json` | `202` |
| `GET` | `/v1/events` | `Authorization`、`X-STS-Client-ID`、`X-STS-Event-Cursor` | `200` + `{events,next_sequence}` |
| `POST` | `/v1/client/close` | `Authorization`、`X-STS-Client-ID` | `204` |

认证失败返回 `401`，非法 JSON/Header 返回 `400`，租约不存在返回 `404`，重复在途轮询返回 `409`，事件溢出或游标越界返回 `410`。客户端连续5秒没有认证活动且没有在途长轮询时失效；`GET /v1/health` 不续租。服务端事件序号严格递增，队列最多256条；重复游标允许重放，插件完成消息校验和处理后才推进游标。

- [ ] **Step 1: 为 Swift HTTP 注册表和固定路由编写失败测试**

在 `HTTPClientRegistryTests.swift` 先覆盖创建/关闭租约、严格递增序号、相同游标重放、单在途轮询、256条队列上限、5秒租约和健康检查不续租；在 `LoopbackServerTests.swift` 用真实 loopback HTTP 请求覆盖五条成功路由及 `401/400/404/409/410`。

```swift
@Test func duplicateCursorReplaysTheSameEvent() async throws {
    let registry = HTTPClientRegistry(clock: clock.now)
    let client = await registry.openClient()
    try await registry.enqueue(
        .sessionReady(.init(playableStart: 12, coverageEnd: 20, generationID: 1)),
        for: client.id
    )
    let first = try await registry.events(for: client.id, after: 0)
    let replay = try await registry.events(for: client.id, after: 0)
    #expect(first == replay)
    #expect(first.nextSequence == 1)
}
```

Run: `swift test --filter 'HTTPClientRegistryTests|LoopbackServerTests'`

Expected: FAIL，提示 HTTP 注册表和路由尚未定义或 WebSocket 断言不再成立。

- [ ] **Step 2: 实现 Swift HTTP 服务并删除本地 WebSocket 管线**

`HTTPClientRegistry` 负责进程内租约、最长20秒的单在途长轮询、序号、重放窗口、队列上限和失效通知；`HTTPControlHandler` 负责认证、256 KiB body 限制、固定路由和 JSON 编解码。`LoopbackServer.events` 继续向 `main.swift` 暴露 `.connected`、`.message`、`.disconnected`，`send(_:to:)` 改为入队事件，使现有单会话协调器不感知传输变化。停止服务时完成所有在途请求，不输出令牌、客户端标识、路径或正文。

Run: `swift test --filter 'STSServiceTests|STSSecurityTests|STSProtocolTests'`

Expected: PASS；`Package.swift` 不再依赖 `NIOWebSocket`，loopback 只绑定 `127.0.0.1`。

- [ ] **Step 3: 为 IINA HTTP 客户端编写失败测试**

在 `http-client.test.ts` 以假的 `iina.http` 端口验证固定 URL、认证头、JSON Content-Type、客户端标识头、单长轮询、重复序号去重、游标只在成功处理后推进、关闭租约和连续错误通知；保留并扩展缺失二进制、会合轮询、脱敏和双崩溃测试。

```ts
it("keeps credentials and cursor out of every URL", async () => {
  const client = await openHTTPClient(fakeHTTP, rendezvous);
  await client.send(sessionOpen);
  await client.pollOnce();
  expect(fakeHTTP.urls).toEqual([
    "http://127.0.0.1:54321/v1/client/open",
    "http://127.0.0.1:54321/v1/message",
    "http://127.0.0.1:54321/v1/events",
  ]);
  expect(fakeHTTP.urls.join(" ")).not.toContain(rendezvous.session_token);
  expect(fakeHTTP.urls.join(" ")).not.toContain(client.id);
});
```

Run: `npm --prefix plugin test -- client.test.ts http-client.test.ts sidecar.test.ts session-controller.test.ts`

Expected: FAIL，提示 HTTP 客户端工厂、线格式或轮询方法未定义。

- [ ] **Step 4: 实现 `iina.http` 适配并提交传输迁移**

`http-wire.ts` 定义事件包和严格解析器；`client.ts` 实现 `IINAHTTPHealthProbe`、`IINAHTTPSidecarClientFactory` 和串行长轮询。所有请求带认证头，客户端标识和游标只进入 Header；`POST /v1/message` 显式使用 `application/json`。`Info.json.allowedDomains` 精确设置为 `["127.0.0.1"]`。

Run: `swift test && npm --prefix plugin run typecheck && npm --prefix plugin test && npm --prefix plugin run build`

Expected: PASS；仓库搜索不到本地 WebSocket upgrade 或插件 WebSocket 客户端路径，Gemini/FakeGemini 的 WebSocket 保留。

```bash
git add Package.swift Package.resolved Sources/STSService Tests/STSServiceTests plugin/Info.json plugin/src/client.ts plugin/src/http-wire.ts plugin/test/client.test.ts plugin/test/http-client.test.ts
git commit -m "feat: replace local WebSocket transport with HTTP"
```

- [ ] **Step 5: 用失败测试固定 `main.ts` 的生命周期和 generation 装配**

`main.test.ts` 覆盖启用门禁、保存原音频、HTTP 建链后发送 `session.open`、ready 后静音并恢复播放、用户关闭恢复原状态；`session-controller.test.ts` 覆盖第二实例 `session_in_use` 不静音，文件/章节/音轨/seek 先进入保护暂停再递增 generation，连续3次健康失败后恢复原声、清理失效会合文件、1秒后最多重启一次。

Run: `npm --prefix plugin test -- main.test.ts player-state.test.ts session-controller.test.ts`

Expected: FAIL，提示生产入口尚未装配 HTTP 工厂或 generation 回调。

- [ ] **Step 6: 装配播放器桥、控制器和恢复边界**

`main.ts` 创建 `SidecarManager`、HTTP health/client factory、`SessionController` 和 `PlayerStateBridge`。控制器是 generation 的唯一所有者；播放器桥只上报边界事件，控制器先暂停和保护原声，再发送新 generation 的 `transport.seek` 或 `session.open`。控制器每次内部重启通过 `onGenerationChange` 同步播放器桥。速度变为非 `1.0×`、用户关闭、进程退出或不可恢复错误都必须停止中文输出并精确恢复原音轨、音量和静音状态。

Run: `npm --prefix plugin run typecheck && npm --prefix plugin test && npm --prefix plugin run build`

Expected: PASS；生产 `main.ts` 不再使用空客户端或测试桩。

- [ ] **Step 7: 实现 Swift 假 sidecar 和跨语言契约夹具**

`sts-fake-sidecar --scenario Fixtures/protocol/plugin-contract.json` 使用与生产相同的 HTTP 服务：收到 `session.open` 后依次发送 `prebuffering` 和覆盖 `media_time + 8` 的 `ready`；收到 seek 后以新 generation 发送 `relocating` 和 `ready`；收到 `service.shutdown` 后关闭租约并退出。`scripts/plugin-contract-client.ts` 通过 Node 22 `fetch` 适配器复用生产 `IINAHTTPSidecarClientFactory`，验证共享场景中的 ready、seek 换代和 shutdown；`scripts/test-plugin-contract.sh` 构建假服务及该驱动器后运行 Swift 与 TypeScript 契约测试，不后台遗留进程。

Run: `scripts/test-plugin-contract.sh`

Expected: 启用→8秒 ready→播放→seek→新 generation ready→shutdown 全链路 PASS。

- [ ] **Step 8: 验证并提交生命周期装配**

Run: `swift test && npm --prefix plugin run typecheck && npm --prefix plugin test && npm --prefix plugin run build && scripts/test-plugin-contract.sh && git diff --check`

Expected: 全部 PASS；失败日志经过脱敏，工作树只包含 Task 7C—7D 文件。

```bash
git add Package.swift Sources/STSService Sources/STSFakeSidecar Tests/STSServiceTests plugin Fixtures/protocol scripts/test-plugin-contract.sh
git commit -m "feat: wire IINA sidecar lifecycle"
```

---

# 四、PR 3：本地音频与模型流水线

### Task 8: 实现媒体探测和带时间戳 PCM 解码

**Files:**
- Create: `Sources/STSMedia/MediaProbe.swift`
- Create: `Sources/STSMedia/FFmpegDecoder.swift`
- Create: `Sources/STSMedia/PCMBlock.swift`
- Create: `Tests/STSMediaTests/MediaProbeTests.swift`
- Create: `Tests/STSMediaTests/FFmpegDecoderTests.swift`
- Create: `Fixtures/media/manifest.json`
- Create: `scripts/generate-fixtures.sh`

**Interfaces:**
- Consumes: local file path, track ID, media start; `/opt/homebrew/bin/ffprobe` and `/opt/homebrew/bin/ffmpeg`
- Produces: `AsyncThrowingStream<PCMBlock>` at 48 kHz stereo Float32 with exact `generationID` and media range

- [ ] **Step 1: 写语言元数据、指定音轨和 seek 起点测试**

```swift
@Test func decoderStartsAtRequestedMediaTime() async throws {
    let blocks = try await Array(FFmpegDecoder().decode(
        file: fixture("two-track.mkv"), trackID: 2, start: 12.5, generationID: 9
    ).prefix(2))
    #expect(blocks.first?.range.lowerBound == 12.5)
    #expect(blocks.allSatisfy { $0.format == .float32Stereo48k && $0.generationID == 9 })
}
```

- [ ] **Step 2: 运行媒体测试并确认失败**

Run: `swift test --filter STSMediaTests`

Expected: FAIL，提示媒体模块未定义。

- [ ] **Step 3: 使用参数数组执行 ffprobe/ffmpeg**

```swift
let arguments = [
    "-nostdin", "-ss", start.formatted(.number.precision(.fractionLength(3))),
    "-i", file.path, "-map", "0:\(trackID)", "-vn", "-sn", "-dn",
    "-f", "f32le", "-acodec", "pcm_f32le", "-ar", "48000", "-ac", "2", "pipe:1"
]
```

不得拼接 shell 字符串；stderr 经脱敏后只映射为稳定错误码。`AsyncThrowingStream` 取消时终止 FFmpeg、关闭 pipe，并禁止残留块进入后续 actor。

- [ ] **Step 4: 生成合成夹具、验证并提交**

Run: `scripts/generate-fixtures.sh && swift test --filter STSMediaTests`

Expected: PASS；测试媒体均由本地合成音频生成，不包含第三方作品。

```bash
git add Sources/STSMedia Tests/STSMediaTests Fixtures/media scripts/generate-fixtures.sh Package.swift
git commit -m "feat: decode timestamped media audio with FFmpeg"
```

### Task 9: 建立声源分离模型准入门禁

**Files:**
- Create: `Sources/STSModels/SeparatorBackend.swift`
- Create: `Sources/STSModels/SeparatorBenchmark.swift`
- Create: `Sources/STSModelBench/main.swift`
- Create: `Tests/STSModelsTests/SeparatorContractTests.swift`
- Create: `tools/model-lab/pyproject.toml`
- Create: `tools/model-lab/uv.lock`
- Create: `tools/model-lab/src/model_lab/reference.py`
- Create: `Models/manifest.json`
- Create: `Fixtures/audio/manifest.json`
- Create: `docs/benchmarks/separator-qualification.md`

**Interfaces:**
- Consumes: 48 kHz stereo PCM and fixed annotated sample manifest
- Produces: equal-length `SeparatedBlock(vocalCandidate:accompaniment:range:generationID:)`; machine-readable speed/attenuation report

- [ ] **Step 1: 写等长、时间戳、重构和速度门槛测试**

```swift
@Test func separatorPreservesBlockContract() async throws {
    let input = PCMBlock.sineFixture(duration: 1, generationID: 4)
    let output = try await backend.separate(input)
    #expect(output.vocalCandidate.frameCount == input.frameCount)
    #expect(output.accompaniment.frameCount == input.frameCount)
    #expect(output.range == input.range && output.generationID == 4)
}
```

- [ ] **Step 2: 实现后端协议与基准报告格式**

```swift
public protocol SeparatorBackend: Sendable {
    var identifier: String { get }
    var modelVersion: String { get }
    func separate(_ input: PCMBlock) async throws -> SeparatedBlock
}

public struct SeparatorQualification: Codable, Sendable {
    public let realtimeFactor: Double
    public let medianDialogueAttenuationDB: Double
    public let p90DialogueAttenuationDB: Double
    public let subjectiveCasesPassed: Int
    public var accepted: Bool {
        realtimeFactor <= 0.5 && medianDialogueAttenuationDB >= 18 &&
        p90DialogueAttenuationDB >= 12 && subjectiveCasesPassed == 6
    }
}
```

- [ ] **Step 3: 用 uv 锁定参考环境并校验模型来源**

候选集合固定为 MIT 许可的 HTDemucs、Open-Unmix HQ 和满足个人使用许可审查的 MDX-Net vocal 模型；每个候选必须由 Swift 进程通过 Core ML 或 Swift MLX/Metal 后端执行。Python/MLX CLI 结果只作为参考，不得成为伴随服务运行时。

Run: `cd tools/model-lab && uv sync --frozen && uv run model-lab prepare --manifest ../../Models/manifest.json --output ../../.artifacts/models`

Expected: 项目使用 Python 3.12 隔离环境；每个候选模型的许可证、来源 URL、版本和 SHA-256 与 manifest 一致。

- [ ] **Step 4: 在固定六类样片上运行基准**

Run: `swift run -c release sts-model-bench --fixtures Fixtures/audio/manifest.json --models .artifacts/models --json .artifacts/separator-report.json`

Expected: 至少一个后端同时满足 6/6 主观样片、实时系数 `<= 0.5`、中位对白衰减 `>= 18 dB`、至少 90% 对白片段 `>= 12 dB`。若无后端通过，停止 PR 3，不修改阈值，并提交基准报告供设计复审。

- [ ] **Step 5: 固化获选后端、验证并提交**

将通过者中实时系数最低者写入 `Models/manifest.json` 的 `selected_separator`；报告记录机器、样片版本、模型版本、全部指标和选择理由。

Run: `swift test --filter STSModelsTests && git diff --check`

Expected: PASS，报告没有未填写项。

```bash
git add Sources/STSModels Sources/STSModelBench Tests/STSModelsTests tools/model-lab Models Fixtures/audio docs/benchmarks Package.swift
git commit -m "feat: qualify local vocal separation backend"
```

### Task 10: 接入 Silero VAD v6 并实现规范后处理

**Files:**
- Create: `Sources/STSModels/ONNXRuntimeBridge/`
- Create: `Sources/STSModels/SileroVAD.swift`
- Create: `Sources/STSModels/VADPostProcessor.swift`
- Create: `Tests/STSModelsTests/VADPostProcessorTests.swift`
- Create: `Tests/STSModelsTests/SileroParityTests.swift`
- Modify: `Models/manifest.json`

**Interfaces:**
- Consumes: 16 kHz mono blocks of 512 samples; Silero recurrent state
- Produces: `SpeechSegment(start:end:generationID:)`

- [ ] **Step 1: 写阈值、padding、merge 和重置测试**

```swift
@Test func activatesAfterThreeFramesAndEndsAfterEight() {
    var p = VADPostProcessor(frameSeconds: 0.032)
    let probabilities = [0.61, 0.62, 0.63] + Array(repeating: 0.34, count: 8)
    let segments = probabilities.enumerated().flatMap {
        p.consume(probability: $0.element, frameIndex: $0.offset, generationID: 2)
    }
    #expect(segments.count == 1)
}
```

- [ ] **Step 2: 运行 VAD 测试并确认失败**

Run: `swift test --filter 'VADPostProcessorTests|SileroParityTests'`

Expected: FAIL，提示 VAD 类型未定义。

- [ ] **Step 3: 通过受版本控制的 C/Objective-C bridge 调用 ONNX Runtime**

Bridge 只暴露 `create_session(model_path)`、`run_vad(samples,state,sample_rate)`、`destroy_session` 三个 C ABI；Swift actor 持有 session 和 recurrent state，seek/generation 变更时清零。

- [ ] **Step 4: 实现规范后处理并运行 parity**

```swift
let startThreshold = 0.60
let endThreshold = 0.35
let startFrames = 3
let endFrames = 8
let paddingSeconds = 0.120
let mergeGapSeconds = 0.180
```

Run: `uv run --directory tools/model-lab model-lab vad-reference --fixtures ../../Fixtures/audio/manifest.json --output ../../.artifacts/vad-reference.json && swift test --filter SileroParityTests`

Expected: 边界与参考结果误差不超过一帧，召回率不低于 97%，起点 P90 不超过 160 ms，终点 P90 不超过 320 ms，实时系数不高于 0.05。

- [ ] **Step 5: 提交 VAD**

```bash
git add Sources/STSModels Tests/STSModelsTests Models/manifest.json Package.swift
git commit -m "feat: add Silero VAD routing boundaries"
```

### Task 11: 接入 YAMNet Core ML 并实现内容路由

**Files:**
- Create: `Sources/STSModels/YAMNetClassifier.swift`
- Create: `Sources/STSModels/ContentRouter.swift`
- Create: `Sources/STSModels/YAMNetRouteProjection.swift`
- Create: `Tests/STSModelsTests/YAMNetParityTests.swift`
- Create: `Tests/STSModelsTests/ContentRouterTests.swift`
- Create: `Tests/STSModelsTests/YAMNetRouteProjectionTests.swift`
- Create: `docs/benchmarks/router-qualification.md`
- Modify: `tools/model-lab/src/model_lab/reference.py`
- Create: `tools/model-lab/src/model_lab/router_fixtures.py`
- Create: `tools/model-lab/src/model_lab/router_projection.py`
- Modify: `Models/manifest.json`

**Interfaces:**
- Consumes: 16 kHz mono vocal candidate, 0.96-second windows with 0.48-second hop; `SpeechSegment`
- Produces: `RoutedSegment.kind` in `.dialogue`, `.singing`, `.nonVocal`, `.uncertain`

- [ ] **Step 1: 写演唱优先、对白和不确定规则测试**

```swift
@Test(arguments: [
    (Score(speech: 0.8, singing: 0.56, humming: 0.1), RouteKind.singing),
    (Score(speech: 0.8, singing: 0.2, humming: 0.1), RouteKind.dialogue),
    (Score(speech: 0.49, singing: 0.2, humming: 0.1), RouteKind.uncertain),
]) func exactRouteThresholds(score: Score, expected: RouteKind) {
    #expect(ContentRouter().route(vadActive: true, scores: [score]) == expected)
}
```

- [ ] **Step 2: 运行路由测试并确认失败**

Run: `swift test --filter 'YAMNetParityTests|ContentRouterTests'`

Expected: FAIL，提示分类器未定义。

- [ ] **Step 3: 加载 Core ML 模型并实现演唱优先规则**

```swift
if current.singing >= 0.55 || current.humming >= 0.55 ||
   twoConsecutive.allSatisfy({ max($0.singing, $0.humming) >= 0.45 }) {
    return .singing
}
if vadActive && current.speech >= 0.50 &&
   current.singing < 0.35 && current.humming < 0.35 {
    return .dialogue
}
return .uncertain
```

模型输入固定为15,360个Float32样本，步长7,680。Core ML模型同时输出521类AudioSet分数和1,024维嵌入；路由器只接收由固定1,024→32→1投影头生成的 `SpeechEvidence`、`SingingEvidence`、`HummingEvidence` 以及AudioSet `Music` 分数。投影只能使用主体隔离的设计集训练；失败资格分区立即退役并移入后续设计集，最终资格集首次触碰后不得再调整模型、投影、校准或阈值。

- [ ] **Step 4: 运行 parity、标注集和性能门禁**

Run: `swift run -c release sts-model-bench --router --fixtures Fixtures/audio/manifest.json --json .artifacts/router-report.json`

Expected: YAMNet Top-1 一致率不低于 98%，演唱召回率不低于 95%，演唱误送对白时长不超过 2%，对白召回率不低于 95%，整体实时系数不高于 0.10。

- [ ] **Step 5: 提交内容路由**

```bash
git add Sources/STSModels Tests/STSModelsTests tools/model-lab Models/manifest.json docs/benchmarks
git commit -m "feat: route dialogue and singing with YAMNet"
```

### Task 12: 实现重采样、时间伸缩、路由混音和 Core Audio 输出

**Files:**
- Create: `Sources/STSAudio/Resampler.swift`
- Create: `Sources/STSAudio/TimeStretcher.swift`
- Create: `Sources/STSAudio/RouteMixer.swift`
- Create: `Sources/STSAudio/CoreAudioOutput.swift`
- Create: `Tests/STSAudioTests/ResamplerTests.swift`
- Create: `Tests/STSAudioTests/TimeStretcherTests.swift`
- Create: `Tests/STSAudioTests/RouteMixerTests.swift`

**Interfaces:**
- Consumes: separated 48 kHz stereo stems, 24 kHz Chinese mono PCM, `RoutedSegment`, IINA volume/mute
- Produces: clipped-safe 48 kHz stereo final mix and sample cursor

- [ ] **Step 1: 写格式、增益、crossfade、峰值和伸缩测试**

```swift
@Test func dialogueMixUsesConfiguredResidual() throws {
    let output = try RouteMixer(residualDB: -24).mix(
        kind: .dialogue, accompaniment: .ones, vocal: .ones, chinese: .zeros
    )
    #expect(output.peak <= 1.0)
    #expect(output.residualGain == pow(10, -24.0 / 20.0))
}
```

- [ ] **Step 2: 运行音频测试并确认失败**

Run: `swift test --filter STSAudioTests`

Expected: FAIL，提示音频模块未定义。

- [ ] **Step 3: 实现采样率转换、三种路由和等功率淡化**

```swift
switch kind {
case .dialogue: return accompaniment + vocal.gain(db: residualDB) + chinese
case .singing, .nonVocal, .uncertain: return accompaniment + vocal
}
```

AVAudioConverter 显式处理 16/24/48 kHz；相邻路由以 `sin/cos` 曲线在 100 ms内交叉，中文/日语模式使用 250 ms。AVAudioUnitTimePitch 只接受 0.85—1.15，Core Audio sample cursor 在暂停时冻结。

- [ ] **Step 4: 运行峰值、爆音、边界、重采样和时钟测试并提交**

Run: `swift test --filter STSAudioTests`

Expected: PASS；无 NaN、无超过 0 dBFS 的样本、分片及路由边界连续。

```bash
git add Sources/STSAudio Tests/STSAudioTests Package.swift
git commit -m "feat: mix and play synchronized dubbed audio"
```

### Task 13: 实现持久 CAF/ALAC 缓存、原子提交和 LRU

**Files:**
- Create: `Sources/STSAudio/CacheKey.swift`
- Create: `Sources/STSAudio/CacheManifest.swift`
- Create: `Sources/STSAudio/AudioCache.swift`
- Create: `Tests/STSAudioTests/CacheKeyTests.swift`
- Create: `Tests/STSAudioTests/AudioCacheTests.swift`

**Interfaces:**
- Consumes: file quick fingerprint, track/model/router/translation/voice/mix settings and final 48 kHz stereo blocks
- Produces: ~20-second ALAC CAF shards with checksums; generation-safe cache hits; LRU eviction

- [ ] **Step 1: 写键字段、单片损坏、原子落盘和 LRU 测试**

```swift
@Test func anySemanticSettingChangesNamespace() throws {
    let base = CacheKey.fixture()
    #expect(try base.digest() != base.with(residualDB: -30).digest())
    #expect(try base.digest() != base.with(routerVersion: "2").digest())
}

@Test func corruptShardDoesNotInvalidateNeighbors() async throws {
    let cache = try await AudioCache.fixtureWithThreeShards()
    try Data("bad".utf8).write(to: cache.urlForShard(1))
    #expect(try await cache.read(shard: 0) != nil)
    #expect(try await cache.read(shard: 1) == nil)
    #expect(try await cache.read(shard: 2) != nil)
}
```

- [ ] **Step 2: 运行缓存测试并确认失败**

Run: `swift test --filter 'CacheKeyTests|AudioCacheTests'`

Expected: FAIL，提示缓存类型未定义。

- [ ] **Step 3: 实现完整缓存键、ALAC 分片和 LRU**

SHA-256 输入必须包含文件大小、修改时间、首尾各 4 MiB、音轨参数、目标语言、separator/VAD/YAMNet/路由版本、Gemini 模型、声音模式/系统声线、混音参数、日语残留和缓存模式版本。写入顺序固定为 `.tmp`→关闭→SHA-256→原子 rename→原子更新 manifest；只有当前 generation 可提交。默认 LRU 上限为 20 GB。

- [ ] **Step 4: 运行崩溃恢复测试并提交**

Run: `swift test --filter STSAudioTests`

Expected: PASS；进程中断模拟后只遗留可安全清除的 `.tmp`，单片损坏不影响相邻片。

```bash
git add Sources/STSAudio Tests/STSAudioTests
git commit -m "feat: persist generation-safe ALAC audio cache"
```

---

# 五、PR 4：Gemini 翻译、会话恢复与声线兜底

### Task 14: 实现 Keychain 与受约束 ephemeral token 兑换

**Files:**
- Create: `Sources/STSSecurity/KeychainStore.swift`
- Create: `Sources/STSSecurity/EphemeralTokenBroker.swift`
- Create: `Sources/STSSecurity/SecureKeyPrompt.swift`
- Create: `Tests/STSSecurityTests/KeychainStoreTests.swift`
- Create: `Tests/STSSecurityTests/EphemeralTokenBrokerTests.swift`

**Interfaces:**
- Consumes: Keychain service `sts-live.gemini`, Google `v1alpha` AuthTokenService
- Produces: single-use token constrained to model/audio/`zh-Hans`/`echoTargetLanguage=false`, expiry no later than 30 minutes

- [ ] **Step 1: 写 Keychain 查询、请求体和秘密描述测试**

```swift
@Test func tokenRequestLocksTranslationConfiguration() async throws {
    let http = RecordingHTTPClient(response: tokenResponse(expiresIn: 1800))
    let token = try await EphemeralTokenBroker(
        keychain: .fake("api-key"), http: http
    ).issue()
    #expect(http.lastRequest?.headers["x-goog-api-key"] == "api-key")
    #expect(http.lastRequest?.body.contains("gemini-3.5-live-translate-preview") == true)
    #expect(http.lastRequest?.body.contains("zh-Hans") == true)
    #expect(!String(describing: token).contains(token.value))
}
```

- [ ] **Step 2: 运行安全测试并确认失败**

Run: `swift test --filter STSSecurityTests`

Expected: FAIL，提示 Keychain 与 broker 未定义。

- [ ] **Step 3: 用 Security.framework 实现 Keychain 增删改查**

长期 Key 只以 `kSecClassGenericPassword` 存储；不通过插件偏好、环境变量或命令行传递。设置操作由伴随服务 `NSSecureTextField` 窗口接收并直接写入 Keychain。

- [ ] **Step 4: 实现 v1alpha token 请求约束与 30 分钟上限**

请求用 `x-goog-api-key` header；响应 token 包装为不可描述、不可编码的 `Secret`，作用域结束时清空可变字节缓冲。

- [ ] **Step 5: 验证失败重试不泄露凭据并提交**

Run: `swift test --filter STSSecurityTests`

Expected: PASS；请求快照和错误描述中的 API Key/token 均为 `[REDACTED]`。

```bash
git add Sources/STSSecurity Tests/STSSecurityTests Package.swift
git commit -m "feat: issue constrained Gemini session tokens"
```

### Task 15: 实现 `TranslationEngine` 和可脚本化假 Gemini 服务

**Files:**
- Create: `Sources/STSTranslation/TranslationEngine.swift`
- Create: `Sources/STSTranslation/GeminiMessages.swift`
- Create: `Sources/STSTranslation/GeminiLiveEngine.swift`
- Create: `Sources/STSFakeGemini/FakeGeminiServer.swift`
- Create: `Tests/STSTranslationTests/GeminiLiveEngineTests.swift`
- Create: `Fixtures/gemini/normal.json`
- Create: `Fixtures/gemini/late-response.json`
- Create: `Fixtures/gemini/out-of-order.json`

**Interfaces:**
- Consumes: `open`, 100 ms 16 kHz S16LE chunks, generation/media range, ephemeral token
- Produces: 24 kHz S16LE PCM, response sequence, input/output transcription, resumable handle and session events

- [ ] **Step 1: 写 setup、100 ms块、FIFO 和旧代次测试**

```swift
@Test func sendsExactAudioFormatAndRejectsLateGeneration() async throws {
    let fake = try await FakeGeminiServer.start(.normal)
    let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: .fake)
    try await engine.open(.japaneseToSimplifiedChinese(generationID: 8))
    try await engine.sendAudio(.silence(
        milliseconds: 100, sampleRate: 16_000, generationID: 8
    ))
    #expect(await fake.lastChunk?.byteCount == 3_200)
    #expect(await engine.accept(.fixture(generationID: 7)) == nil)
}
```

- [ ] **Step 2: 运行翻译测试并确认失败**

Run: `swift test --filter STSTranslationTests`

Expected: FAIL，提示翻译引擎未定义。

- [ ] **Step 3: 定义供应商无关接口**

```swift
public protocol TranslationEngine: Sendable {
    func open(_ configuration: TranslationConfiguration) async throws
    func sendAudio(_ chunk: TranslationInput) async throws
    func events() -> AsyncThrowingStream<TranslationEvent, Error>
    func endStream() async throws
    func resume(handle: String) async throws
    func close() async
}
```

- [ ] **Step 4: 实现 Gemini 连接和假服务故障场景**

Live 连接使用 `BidiGenerateContentConstrained` 与 `Authorization: Token <ephemeral-token>` header；setup 锁定 `zh-Hans`、audio response、input/output transcription 和 `echoTargetLanguage=false`。假服务支持正常、延迟、乱序、断线、限流、`GoAway`、迟到、非法 PCM、仅转写和静音输出。

- [ ] **Step 5: 验证协议矩阵并提交**

Run: `swift test --filter STSTranslationTests`

Expected: PASS；正常响应按本地 VAD FIFO 绑定，旧 generation 全部丢弃。

```bash
git add Sources/STSTranslation Sources/STSFakeGemini Tests/STSTranslationTests Fixtures/gemini Package.swift
git commit -m "feat: add Gemini live translation engine"
```

### Task 16: 实现连接轮换、GoAway、恢复句柄和故障预算

**Files:**
- Create: `Sources/STSTranslation/ResilientTranslationSession.swift`
- Create: `Sources/STSTranslation/Backoff.swift`
- Create: `Tests/STSTranslationTests/ResilientSessionTests.swift`
- Create: `Fixtures/gemini/go-away.json`
- Create: `Fixtures/gemini/rate-limit.json`

**Interfaces:**
- Consumes: engine factory, buffer coverage, 2-hour resume handle, 10-minute connection deadline
- Produces: gap-free proactive rotation; retry/degrade/recover events

- [ ] **Step 1: 写九分钟轮换、GoAway 和 15 秒降级测试**

```swift
@Test func rotatesBeforeHardDisconnectWithoutDuplicateSequence() async throws {
    let clock = TestClock()
    let session = ResilientTranslationSession(factory: scriptedFactory(), clock: clock)
    await clock.advance(by: .minutes(9))
    let events = try await session.collect(count: 20)
    #expect(events.map(\.sequence) == Array(1...20))
    #expect(session.connectionCount == 2)
}
```

- [ ] **Step 2: 运行恢复测试并确认失败**

Run: `swift test --filter ResilientSessionTests`

Expected: FAIL，提示 resilient session 未定义。

- [ ] **Step 3: 实现指数退避和缓冲感知重连**

退避为 250 ms、500 ms、1 s、2 s、4 s，上限 4 s；已有共同水位继续播放，低于 3 秒请求保护暂停，总故障 15 秒发出原声降级。

- [ ] **Step 4: 实现主动轮换和恢复句柄有效期**

连接 9 分钟或收到 `GoAway` 时先兑换新 token，以不超过 2 小时的最新 handle 建新连接；新连接 setup 成功后才关闭旧连接，并以响应 sequence 去重。

- [ ] **Step 5: 验证 90 分钟等效连接测试并提交**

Run: `swift test --filter ResilientSessionTests --configuration release`

Expected: 虚拟时钟下至少 9 次轮换并注入一次 `GoAway`，无丢失、重复、错序和旧代次结果。

```bash
git add Sources/STSTranslation Tests/STSTranslationTests Fixtures/gemini
git commit -m "feat: recover and rotate Gemini live sessions"
```

### Task 17: 实现客观异常检测和稳定单声线

**Files:**
- Create: `Sources/STSTranslation/AudioHealthMonitor.swift`
- Create: `Sources/STSTranslation/SystemVoiceRenderer.swift`
- Create: `Sources/STSTranslation/VoiceModeController.swift`
- Create: `Tests/STSTranslationTests/AudioHealthMonitorTests.swift`
- Create: `Tests/STSTranslationTests/VoiceModeControllerTests.swift`

**Interfaces:**
- Consumes: Gemini PCM/transcription/timing, user mode, transcription setting
- Produces: characterized PCM or macOS local Chinese system voice PCM; explicit UI state reason

- [ ] **Step 1: 写四类客观异常和转写依赖测试**

```swift
@Test(arguments: [
    HealthSignal.threeResponsesWithoutAudio,
    .transcriptWithoutPCM(seconds: 1.5),
    .invalidPCMByteCount(3),
    .silentExpectedOutput(seconds: 1, dbfs: -61),
]) func objectiveSignalsTriggerFallback(signal: HealthSignal) {
    #expect(AudioHealthMonitor().action(
        for: signal, hasTranscript: true
    ) == .switchToStableVoice)
}

@Test func stableVoiceRequiresTranscription() {
    #expect(VoiceModeController(
        transcriptionEnabled: false
    ).select(.stable) == .rejected(.transcriptionRequired))
}
```

- [ ] **Step 2: 运行声线测试并确认失败**

Run: `swift test --filter 'AudioHealthMonitorTests|VoiceModeControllerTests'`

Expected: FAIL，提示健康监控未定义。

- [ ] **Step 3: 实现仅限规范信号的自动切换和固定系统声线**

不得添加基频、性别、角色连续性或音色漂移启发式；用户手动切换在下一对白间隙生效。AVSpeechSynthesizer 固定 voice identifier，输出转换为 48 kHz stereo 后进入同一调度与混音链路；voice identifier 写入缓存键。

- [ ] **Step 4: 验证并提交声线兜底**

Run: `swift test --filter STSTranslationTests`

Expected: PASS；转写关闭时稳定声线不可选，异常原因可映射到插件状态。

```bash
git add Sources/STSTranslation Tests/STSTranslationTests
git commit -m "feat: fall back to stable local Chinese voice"
```

---

# 六、PR 5：端到端编排、安装和首版验收

### Task 18: 组装单活动会话端到端流水线和降级恢复

**Files:**
- Create: `Sources/STSService/SessionCoordinator.swift`
- Create: `Sources/STSService/AudioPipeline.swift`
- Create: `Sources/STSService/DependencyContainer.swift`
- Modify: `Sources/STSLiveSidecar/main.swift`
- Create: `Tests/STSServiceTests/SessionCoordinatorTests.swift`
- Create: `Tests/STSServiceTests/EndToEndFakeTranslationTests.swift`

**Interfaces:**
- Consumes: protocol server, media reader, separator, router, translation, scheduler, mixer, cache and player anchor
- Produces: `session.state`, `session.ready`, `session.error`; single Core Audio output; original fallback/recovery requests

- [ ] **Step 1: 写启动、seek、缓存命中、低水位和恢复测试**

```swift
@Test func seekCancelsEveryOldGenerationStage() async throws {
    let harness = try await ServiceHarness.start()
    try await harness.open(generationID: 1, at: 0)
    try await harness.seek(generationID: 2, to: 300)
    await harness.releaseDelayedResults(for: 1)
    #expect(await harness.playedGenerations == [2])
    #expect(await harness.cachedGenerations == [2])
}
```

- [ ] **Step 2: 运行服务集成测试并确认失败**

Run: `swift test --filter 'SessionCoordinatorTests|EndToEndFakeTranslationTests'`

Expected: FAIL，提示协调器未定义。

- [ ] **Step 3: 用 actor 装配有界队列流水线**

每个阶段输入输出都携带 generation；队列以目标水位加 2 秒为容量上限并提供背压，seek 按“取消任务→清空队列→递增代次→重建解码”顺序执行。

- [ ] **Step 4: 实现单活动会话、可逆降级和缓存优先**

第二会话打开返回稳定错误；保护暂停恢复至 8 秒才继续；15 秒失败请求插件恢复原声；后台恢复到 8 秒后只在 VAD 对白间隙以 250 ms crossfade 切回中文。已校验缓存分片直接进入播放队列，只为缺口请求 Gemini。

- [ ] **Step 5: 运行完整假后端端到端测试并提交**

Run: `swift test --parallel`

Expected: 全部 Swift 测试 PASS；回看命中测试的假 Gemini 请求数不增加；无未处理 task、泄漏进程或临时分片。

```bash
git add Sources/STSService Sources/STSLiveSidecar Tests/STSServiceTests Package.swift
git commit -m "feat: orchestrate end-to-end dubbing sessions"
```

### Task 19: 实现本机安装、插件打包和安全文档

**Files:**
- Create: `scripts/install-local.sh`
- Create: `scripts/package.sh`
- Create: `scripts/security-scan.sh`
- Create: `docs/installation.md`
- Create: `docs/security-and-privacy.md`
- Create: `docs/troubleshooting.md`
- Create: `README.md`
- Modify: `.github/workflows/ci.yml`

**Interfaces:**
- Consumes: release sidecar, plugin bundle, verified models
- Produces: `@data` installation and `.iinaplgz`; repeatable security scan

- [ ] **Step 1: 写安装路径和 secret fixture 测试**

```bash
patterns=(
  'AIza[0-9A-Za-z_-]{20,}'
  'Authorization:[[:space:]]*(Token|Bearer)[[:space:]]+[^[]'
  'x-goog-api-key:[[:space:]]+[^[]'
  'ephemeral[_-]?token[[:space:]]*[:=][[:space:]]*[^[]'
)
```

- [ ] **Step 2: 实现 release 构建和原子安装**

Run: `scripts/install-local.sh --dry-run`

Expected: 输出只涉及 `@data/bin`、`@data/models`、`@data/run` 和插件开发链接；不安装 launchd/Login Item，不下载运行时可执行文件。

- [ ] **Step 3: 实现模型 manifest 校验和 IINA 打包**

Run: `scripts/package.sh`

Expected: `swift build -c release`、插件构建、模型 SHA-256 校验、sidecar 拷贝和 IINA CLI pack 均成功，产出 `.artifacts/sts-live.iinaplgz`。

- [ ] **Step 4: 编写安装、安全、云端数据范围和故障排查说明**

文档明确：云端只接收选定对白 PCM；视频、底轨、缓存和长期 Key 不上传；诊断模式默认关闭；真实 API 测试会产生费用。

- [ ] **Step 5: 在 CI 增加 lockfile、打包和凭据扫描并提交**

Run: `shellcheck scripts/*.sh && scripts/security-scan.sh . && git diff --check`

Expected: PASS；向扫描器注入测试凭据时必须返回非零。

```bash
git add scripts docs README.md .github/workflows/ci.yml
git commit -m "docs: add local install and security guidance"
```

### Task 20: 执行首版自动化、真实 API 和本机验收

**Files:**
- Create: `Tests/AcceptanceTests/AcceptanceTests.swift`
- Create: `scripts/run-acceptance.sh`
- Create: `docs/acceptance/2026-07-15-m5-max-results.md`
- Modify: `Fixtures/audio/manifest.json`

**Interfaces:**
- Consumes: installed plugin/sidecar, fixed fixtures, optional Keychain API Key, IINA 1.4.4
- Produces: machine-readable reports and signed-off acceptance record

- [ ] **Step 1: 运行全部离线测试和 release 构建**

Run: `swift test --parallel && npm --prefix plugin test && npm --prefix plugin run typecheck && npm --prefix plugin run build && swift build -c release`

Expected: 全部 PASS。

- [ ] **Step 2: 运行自动化性能、安全和 90 分钟假服务验收**

Run: `scripts/run-acceptance.sh --mode offline --duration 90m --report .artifacts/acceptance-offline.json`

Expected: 分离 `<= 0.5`、路由 `<= 0.10`、普通对白起始误差 `<= 500 ms`、至少 9 次轮换、无丢失/重复/错序/旧代次、稳定工作集 `< 4 GB` 且峰值 `<= 8 GB`、缓存回看零 Gemini 请求、凭据扫描零发现。

- [ ] **Step 3: 在 Keychain 已配置时运行小规模真实 API 冒烟测试**

Run: `scripts/run-acceptance.sh --mode real-api-smoke --minutes 3 --report .artifacts/acceptance-real-api.json`

Expected: 模型、翻译方向、PCM 格式、ephemeral token、transcription 和恢复连接均有效；日志不含 API Key/token。若 Keychain 未配置，记录 `NOT_RUN_MISSING_USER_CREDENTIAL`，不得从其他位置读取凭据。

- [ ] **Step 4: 运行一次真实 API 长片抽验并确认费用提示**

Run: `scripts/run-acceptance.sh --mode real-api-long --duration 90m --require-cost-confirmation --report .artifacts/acceptance-real-long.json`

Expected: 只有用户在脚本交互中明确确认费用后才运行；指标与离线长片一致。

- [ ] **Step 5: 完成六类主观样片记录**

在 `docs/acceptance/2026-07-15-m5-max-results.md` 对安静对白、音乐对白、战斗、多人抢话、耳语/喊叫、歌曲切换逐项填写通过/不通过、指标与听感证据；任何必达项不通过都保持 PR 为 draft。

- [ ] **Step 6: 运行最终回归并提交验收记录**

Run: `scripts/run-acceptance.sh --mode final && git diff --check && git status --short`

Expected: 所有必达项 PASS，工作树只包含待提交的验收报告。

```bash
git add Tests/AcceptanceTests scripts/run-acceptance.sh docs/acceptance Fixtures/audio/manifest.json
git commit -m "test: verify M5 Max live dubbing acceptance"
```

---

# 七、执行、审查与 PR 操作步骤

## （一）执行前门禁

1. 本计划需用户书面批准后方可编写插件或伴随服务代码。
2. 批准后使用 `superpowers:using-git-worktrees` 创建隔离工作树，并以 `feat/foundation-protocol` 开始。
3. 本会话按用户已要求的“设置目标并实现”采用 `superpowers:executing-plans` 内联执行；不派发子代理。
4. 每完成一个 Task，先运行该任务定点测试，再运行受影响模块回归，随后创建计划中指定的提交。
5. 每个 PR 完成后使用 `superpowers:requesting-code-review` 做规范覆盖和代码质量复核；问题清零后才推送并转为 ready。

## （二）每个 PR 的 GitHub 步骤

```bash
BRANCH=$(git branch --show-current)
case "$BRANCH" in
  feat/foundation-protocol) PR_TITLE="feat: establish live dubbing protocol foundation" ;;
  feat/iina-plugin-lifecycle) PR_TITLE="feat: integrate IINA plugin lifecycle" ;;
  feat/local-audio-pipeline) PR_TITLE="feat: add local audio pipeline" ;;
  feat/gemini-translation) PR_TITLE="feat: add Gemini live translation" ;;
  feat/end-to-end-release) PR_TITLE="feat: complete live dubbing release" ;;
  *) exit 2 ;;
esac
git status --short
git log --oneline origin/main..HEAD
git diff --check origin/main...HEAD
git push -u origin "$BRANCH"
gh pr create --draft --base main --head "$BRANCH" --title "$PR_TITLE" --body-file .artifacts/pr-body.md
gh pr checks --watch
gh pr ready
```

PR 正文必须包含：本 PR 对应的 spec 章节、明确不包含的后续范围、测试命令与结果、性能/安全证据、人工验证步骤、风险和回滚方式。不得在 PR 正文或 Actions 日志中粘贴完整转写、原始音频、API Key、ephemeral token 或本机会话令牌。

## （三）最终完成标准

只有在五个 PR 全部合入、Task 20 的必达项全部通过、设计规范与本计划的需求覆盖复核无缺口、安装包能在目标机器重复安装和卸载、IINA 在任一故障下均可恢复原声并保持可控时，方可将首版目标标记为完成。

# 八、计划自审记录

1. **规范覆盖：** 计划已覆盖插件、伴随服务、服务生命周期、协议、安全、媒体解码、模型准入、VAD、YAMNet、Gemini、声线兜底、同步、混音、缓存、降级、安装、自动化、真实 API 和主观验收。
2. **范围控制：** 未纳入浏览器/流媒体、DRM、非 1.0×、逐角色拆轨、声音克隆、中文演唱、公开分发签名公证或常驻后台服务。
3. **接口一致性：** 全链路统一使用 `generationID: UInt64`；音频格式在 16 kHz 输入、24 kHz Gemini 输出和 48 kHz stereo 总线之间明确转换；插件线格式统一为 `snake_case`。本地控制统一使用 HTTP 固定路由，`client_id` 和事件游标只进入 Header，消息正文继续复用既有 JSON 协议；只有 Gemini 云端链路保留 WebSocket。
4. **工程门禁：** 声源分离和内容路由门槛失败均停止推进，不通过降低指标绕过；真实 API 长片测试必须单独确认费用。
5. **已知环境事项：** 当前机器有 Swift 6.3.3 Command Line Tools、Node 22.22.2、FFmpeg 8.1.2 和 IINA CLI，但 `xcodebuild` 指向 Command Line Tools；若模型转换或 GUI 框架构建实际要求完整 Xcode，安装完整 Xcode 将作为执行期外部前置条件记录，不从脚本静默安装。

# 九、参考资料

1. 项目唯一设计依据：`docs/superpowers/specs/2026-07-15-iina-live-chinese-dubbing-design.md`。
2. IINA Plugin API，插件结构、权限、播放器事件、HTTP、WebSocket 和工具接口：<https://docs.iina.io/>。
3. Gemini Live Translation，模型、音频格式和受约束 ephemeral token：<https://ai.google.dev/gemini-api/docs/live-api/live-translate>。
4. Gemini Live API Session Management，连接时限、会话恢复和 `GoAway`：<https://ai.google.dev/gemini-api/docs/live-api/session-management>。
5. SwiftNIO 官方仓库，loopback HTTP server 基础：<https://github.com/apple/swift-nio>。
6. ONNX Runtime Objective-C API，Swift bridge 和 Core ML execution provider：<https://onnxruntime.ai/docs/get-started/with-obj-c.html>。
7. Silero VAD 官方仓库及 v6 模型说明：<https://github.com/snakers4/silero-vad>。
8. TensorFlow YAMNet 官方实现与类别映射：<https://github.com/tensorflow/models/tree/master/research/audioset/yamnet>。
9. IINA HTTP API 类型定义，自定义 Header 与 GET/POST 客户端能力：<https://docs.iina.io/interfaces/IINA.API.HTTP.html>。
10. IINA HTTP API 实现源码，`allowedDomains` 与自定义 Header 约束：<https://github.com/iina/iina/blob/develop/iina/JavascriptAPIHttp.swift>。
11. IINA WebSocket API 实现源码，确认 1.4.4 插件接口仅提供服务端能力：<https://github.com/iina/iina/blob/develop/iina/JavascriptAPIWebSocket.swift>。
