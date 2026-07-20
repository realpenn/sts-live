# Continuous Session Handoff Replay Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 Gemini Live 连续音频输入期间，以有界输入账本补齐恢复句柄后的命令，使主动轮换、`GoAway` 和显式恢复能够无静默丢帧地完成候选接管。

**Architecture:** `InputReplayLedger` 为发送命令分配单调序号，维护连续完成水位、句柄检查点、成功命令和固定容量；`ResilientTranslationSession` 在候选建立期间固定恢复游标，冻结发送后将检查点后的成功命令按序重放。`GeminiCandidatePromotion` 在 prepare 阶段恢复前驱本地检查点并启动候选内部接收，在 commit 前不把候选暴露为活动连接，确保重放失败可取消。

**Tech Stack:** Swift 6、Swift Concurrency actor、Swift Testing、Gemini Live WebSocket、Bash 验收脚本、IINA JavaScript 插件

## Global Constraints

- `TranslationInput` 必须保持16 kHz、单声道、16位、每块3,200字节。
- 恢复句柄最大年龄保持2小时；显式恢复入口仍只接受调用时的最新句柄。
- 候选建立后的新句柄不得仅因更新而作废当前候选。
- 重放账本硬上限为8 MiB和8192条命令；达到上限时背压，不静默丢弃。
- 候选建立时限保持30秒，故障预算保持15秒，主动轮换间隔保持9分钟。
- 现有响应序号水位、同序事件去重、代次隔离、保护暂停和原声降级语义不得回退。
- 真实 API 合并门禁为用户媒体至少3分钟严格烟测；不要求严格90分钟真实 API 长测。
- 不修改公共 HTTP 协议、Gemini 音频格式、提示词、声线策略或凭据来源。

---

## 一、文件职责

| 文件 | 动作 | 单一职责 |
| --- | --- | --- |
| `Sources/STSTranslation/InputReplayLedger.swift` | 新建 | 管理输入命令序号、完成水位、重放快照、剪枝和容量 |
| `Sources/STSTranslation/ResilientTranslationSession.swift` | 修改 | 将输入发送、恢复句柄、恢复游标和候选接管接入账本 |
| `Sources/STSTranslation/GeminiLiveEngine.swift` | 修改 | 在候选 prepare 时恢复前驱检查点，在 commit 时正式登记候选 |
| `Tests/STSTranslationTests/InputReplayLedgerTests.swift` | 新建 | 直接验证账本顺序、失败过滤、剪枝和容量 |
| `Tests/STSTranslationTests/ResilientSessionTests.swift` | 修改 | 验证连续发送、句柄更新、重试、流结束、失败回滚和清理 |
| `Sources/STSRealAPIAcceptance/main.swift` | 验证、不预设修改 | 复用现有严格并发发送与显式恢复场景；runner 的独立失败必须先有定向测试证据 |
| `.artifacts/acceptance-real-api.json` | 生成、不提交 | 保存用户媒体3分钟真实 API 验收结论 |

---

### Task 1: 有界输入重放账本

**Files:**
- Create: `Sources/STSTranslation/InputReplayLedger.swift`
- Create: `Tests/STSTranslationTests/InputReplayLedgerTests.swift`

**Interfaces:**
- Consumes: `TranslationInput`
- Produces: `InputReplayLedger.Command`、`InputReplayLedger.Reservation`、`reserve(_:)`、`finish(_:succeeded:)`、`checkpoint`、`successfulCommands(after:)`、`prune(through:)`、`removeAll()`

- [ ] **Step 1: 写入失败测试，固定连续完成水位和重放顺序**

```swift
import Foundation
import Testing
@testable import STSTranslation

@Suite struct InputReplayLedgerTests {
    @Test func checkpointStopsBeforePendingGapAndReplayUsesSubmissionOrder() throws {
        var ledger = InputReplayLedger(maximumBytes: 32_000, maximumCommands: 8)
        let first = try #require(ledger.reserve(.audio(.silence(
            mediaRange: 0.0..<0.1, segmentID: 1, generationID: 7
        ))))
        let second = try #require(ledger.reserve(.audio(.silence(
            mediaRange: 0.1..<0.2, segmentID: 2, generationID: 7
        ))))
        ledger.finish(second, succeeded: true)
        #expect(ledger.checkpoint == 0)
        ledger.finish(first, succeeded: true)
        #expect(ledger.checkpoint == 2)
        #expect(ledger.successfulCommands(after: 0).map(\.sequence) == [1, 2])
    }

    @Test func failedCommandsAreFinalizedButNeverReplayed() throws {
        var ledger = InputReplayLedger(maximumBytes: 32_000, maximumCommands: 8)
        let failed = try #require(ledger.reserve(.endStream))
        ledger.finish(failed, succeeded: false)
        #expect(ledger.checkpoint == 1)
        #expect(ledger.successfulCommands(after: 0).isEmpty)
    }
}
```

- [ ] **Step 2: 运行账本测试并确认因类型不存在而失败**

Run: `swift test --filter InputReplayLedgerTests`  
Expected: `FAIL`，编译器报告 `cannot find 'InputReplayLedger' in scope`。

- [ ] **Step 3: 实现最小账本类型**

```swift
import Foundation

struct InputReplayLedger: Sendable {
    static let productionMaximumBytes = 8 * 1024 * 1024
    static let productionMaximumCommands = 8_192

    enum Command: Equatable, Sendable {
        case audio(TranslationInput)
        case endStream
        var byteCount: Int {
            if case let .audio(input) = self { return input.pcm.count }
            return 0
        }
    }

    struct Reservation: Equatable, Sendable { let sequence: UInt64 }
    struct SequencedCommand: Equatable, Sendable {
        let sequence: UInt64
        let command: Command
    }
    private enum State: Equatable, Sendable { case pending, succeeded, failed }
    private struct Entry: Sendable { let command: Command; var state: State }

    private let maximumBytes: Int
    private let maximumCommands: Int
    private var nextSequence: UInt64 = 0
    private var entries: [UInt64: Entry] = [:]
    private var retainedBytes = 0
    private(set) var checkpoint: UInt64 = 0

    init(
        maximumBytes: Int = Self.productionMaximumBytes,
        maximumCommands: Int = Self.productionMaximumCommands
    ) {
        self.maximumBytes = maximumBytes
        self.maximumCommands = maximumCommands
    }

    mutating func reserve(_ command: Command) -> Reservation? {
        guard entries.count < maximumCommands,
              retainedBytes + command.byteCount <= maximumBytes else { return nil }
        nextSequence &+= 1
        entries[nextSequence] = Entry(command: command, state: .pending)
        retainedBytes += command.byteCount
        return Reservation(sequence: nextSequence)
    }

    mutating func finish(_ reservation: Reservation, succeeded: Bool) {
        guard var entry = entries[reservation.sequence], case .pending = entry.state else { return }
        entry.state = succeeded ? .succeeded : .failed
        entries[reservation.sequence] = entry
        while let entry = entries[checkpoint &+ 1], entry.state != .pending {
            checkpoint &+= 1
        }
    }

    func successfulCommands(after sequence: UInt64) -> [SequencedCommand] {
        entries.compactMap { key, entry in
            guard key > sequence, case .succeeded = entry.state else { return nil }
            return SequencedCommand(sequence: key, command: entry.command)
        }.sorted { $0.sequence < $1.sequence }
    }

    mutating func prune(through sequence: UInt64) {
        for key in entries.keys.filter({ $0 <= sequence }) {
            guard let entry = entries[key], entry.state != .pending else { continue }
            retainedBytes -= entry.command.byteCount
            entries.removeValue(forKey: key)
        }
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: false)
        retainedBytes = 0
        checkpoint = nextSequence
    }
}
```

- [ ] **Step 4: 增加容量、剪枝和 `endStream` 测试**

```swift
@Test func capacityRejectsBeforeSendAndPruneReleasesIt() throws {
    var ledger = InputReplayLedger(maximumBytes: 3_200, maximumCommands: 2)
    let first = try #require(ledger.reserve(.audio(.silence(
        mediaRange: 0.0..<0.1, segmentID: 1, generationID: 9
    ))))
    #expect(ledger.reserve(.audio(.silence(
        mediaRange: 0.1..<0.2, segmentID: 2, generationID: 9
    ))) == nil)
    ledger.finish(first, succeeded: true)
    ledger.prune(through: ledger.checkpoint)
    #expect(ledger.reserve(.endStream) != nil)
}
```

- [ ] **Step 5: 运行账本测试并提交**

Run: `swift test --filter InputReplayLedgerTests`  
Expected: `PASS`，3个测试通过。

```bash
git add Sources/STSTranslation/InputReplayLedger.swift Tests/STSTranslationTests/InputReplayLedgerTests.swift
git commit -m "feat: add bounded input replay ledger"
```

---

### Task 2: 候选检查点提前恢复并保持可取消

**Files:**
- Modify: `Sources/STSTranslation/GeminiLiveEngine.swift:895-935`
- Test: `Tests/STSTranslationTests/ResilientSessionTests.swift:1670-1830`

**Interfaces:**
- Consumes: `TranslationEngineCandidate.prepareForPromotion(afterResponseSequence:)`、`commitPromotion()`、`cancelPromotion()`
- Produces: prepare 后候选已恢复前驱本地绑定并在内部接收；commit 只登记正式候选；cancel 恢复前驱

- [ ] **Step 1: 写失败测试证明 prepare 后、commit 前重放音频不会覆盖前驱绑定**

在 `geminiFactoryUsesOneSetupAndTransfersPendingFIFOAtPromotion` 中，于第二候选 `prepareForPromotion` 后、`commitPromotion` 前发送第三段：

```swift
_ = await second.prepareForPromotion(afterResponseSequence: 0)
try await second.engine.sendAudio(.silence(
    mediaRange: 23.0..<23.1,
    segmentID: 22_003,
    generationID: 22
))
await second.commitPromotion()
secondConnection.deliver(candidateOutputMessage())
secondConnection.deliver(candidateOutputMessage())
secondConnection.deliver(candidateOutputMessage())
#expect([firstOutput.sourceSegmentID, secondOutput.sourceSegmentID, thirdOutput.sourceSegmentID] == [
    22_001, 22_002, 22_003,
])
```

- [ ] **Step 2: 运行该测试并确认第三段绑定缺失**

Run: `swift test --filter geminiFactoryUsesOneSetupAndTransfersPendingFIFOAtPromotion`  
Expected: `FAIL`，第三个输出无法绑定到 `22_003`，证明 commit 时恢复检查点覆盖了 prepare 后输入。

- [ ] **Step 3: 将检查点恢复从 commit 移到 prepare**

```swift
func prepare(afterResponseSequence sequence: UInt64) async -> TranslationHandoffWatermark {
    replayFloor = sequence
    checkpoint = restoresCheckpoint ? await predecessor?.freezeForHandoff() : nil
    await candidate.prepareForPromotion(
        afterResponseSequence: replayFloor,
        restoring: restoresCheckpoint ? checkpoint : nil
    )
    return TranslationHandoffWatermark(
        responseSequence: max(checkpoint?.responseSequence ?? sequence, sequence),
        emittedEventCount: checkpoint?.emittedEventCount ?? 0
    )
}

func commit() async {
    guard !completed else { return }
    completed = true
    await factory?.recordPromotion(candidate, sessionID: sessionID)
    checkpoint = nil
}
```

- [ ] **Step 4: 增加取消测试，证明 prepare 后取消会解冻前驱且不登记候选**

```swift
let second = try await factory.makeCandidate(.init(
    sessionID: sessionID,
    configuration: configuration,
    resumeHandle: "cancelled-resume"
))
_ = await second.prepareForPromotion(afterResponseSequence: 0)
await second.cancelPromotion()
try await first.engine.sendAudio(.silence(
    mediaRange: 23.0..<23.1,
    segmentID: 23_002,
    generationID: 23
))
firstConnection.deliver(candidateOutputMessage())
#expect(try await nextResilientOutput(from: &firstIterator).sourceSegmentID == 23_002)
```

随后建立第三候选并断言其恢复的 FIFO 同时包含第一候选取消前后的绑定，证明第二候选未被登记为前驱。

- [ ] **Step 5: 运行 Gemini 候选相关测试并提交**

Run: `swift test --filter geminiFactory`  
Expected: `PASS`，FIFO、quiet drain、session scope 和取消场景全部通过。

```bash
git add Sources/STSTranslation/GeminiLiveEngine.swift Tests/STSTranslationTests/ResilientSessionTests.swift
git commit -m "fix: prepare Gemini candidates before replay"
```

---

### Task 3: 会话恢复接入输入账本

**Files:**
- Modify: `Sources/STSTranslation/ResilientTranslationSession.swift:128-530,620-670,880-1120,1240-1290`
- Test: `Tests/STSTranslationTests/ResilientSessionTests.swift:680-850,1320-1475`

**Interfaces:**
- Consumes: Task 1 的 `InputReplayLedger`、Task 2 的 prepare/commit/cancel 顺序
- Produces: `StoredResumeHandle.inputCheckpoint`、私有 `RecoveryReplayCursor`、输入容量等待、`replayInputCommands(_:to:)`

- [ ] **Step 1: 将“候选建立后句柄更新”测试改为期望成功，并断言音频重放**

```swift
@Test func explicitResumeReplaysContinuousAudioAfterSupersededHandle() async throws {
    let clock = TestSessionClock()
    let old = ScriptedTranslationEngine()
    let candidate = ScriptedTranslationEngine()
    let setupGate = CancellationGate()
    let factory = ScriptedEngineFactory(
        clock: clock,
        plans: [.candidate(old), .candidate(candidate, setup: setupGate)]
    )
    let session = ResilientTranslationSession(factory: factory, clock: clock)
    try await session.open(.japaneseToSimplifiedChinese(generationID: 40))
    await old.emit(.session(generationID: 40, .resumableHandle("H1")))
    let before = TranslationInput.silence(
        mediaRange: 0.0..<0.1, segmentID: 1, generationID: 40
    )
    try await session.sendAudio(before)
    let resuming = Task { try await session.resume(handle: "H1") }
    try await factory.waitForRequestCount(2)
    await old.emit(.session(generationID: 40, .resumableHandle("H2")))
    let during = TranslationInput.silence(
        mediaRange: 0.1..<0.2, segmentID: 2, generationID: 40
    )
    try await session.sendAudio(during)
    await setupGate.open()
    try await resuming.value
    #expect(await candidate.sentInputs == [before, during])
    await session.close()
}
```

- [ ] **Step 2: 运行测试并确认现有 exact-latest 校验导致失败**

Run: `swift test --filter explicitResumeReplaysContinuousAudioAfterSupersededHandle`  
Expected: `FAIL`，`resume` 抛出 `setupRejected` 或候选没有收到重放输入。

- [ ] **Step 3: 在发送路径预留账本容量并记录结果**

```swift
private var replayLedger = InputReplayLedger()
private var replayCapacityWaiters: [CheckedContinuation<Void, Never>] = []
private var recoveryReplayCursor: RecoveryReplayCursor?

public func sendAudio(_ chunk: TranslationInput) async throws {
    let reservation = try await reserveReplayCommand(.audio(chunk))
    // 保留现有 promotionPending、代次和 active 校验。
    inFlightSends += 1
    do {
        try await active.candidate.engine.sendAudio(chunk)
        replayLedger.finish(reservation, succeeded: true)
        sendFinished()
        pruneReplayLedger()
    } catch {
        replayLedger.finish(reservation, succeeded: false)
        sendFinished()
        pruneReplayLedger()
        resumeReplayCapacityWaiters()
        if self.active?.id == active.id { await startRecovery(for: .fault) }
        throw error
    }
}
```

`endStream()` 使用同一流程预留 `.endStream`；容量不足时 `reserveReplayCommand` 等待容量，并将当前恢复升级为 `.fault` 以启动既有故障预算。

- [ ] **Step 4: 给句柄和恢复尝试绑定输入检查点**

```swift
latestHandle = StoredResumeHandle(
    value: handle,
    sessionID: sessionID,
    generationID: generationID,
    receivedAt: receivedAt,
    inputCheckpoint: replayLedger.checkpoint
)

private struct RecoveryReplayCursor: Equatable, Sendable {
    let recoveryID: UInt64
    let predecessorConnectionID: UInt64
    let handle: StoredResumeHandle
}
```

显式恢复入口保留 `latestHandle.value == handle` 校验；候选建立后只校验恢复编号、生命周期、代次、前驱连接和固定游标，不再校验 `latestHandle == expected`。

- [ ] **Step 5: 在 prepare 与 commit 之间重放成功命令**

```swift
let handoffWatermark = await candidate.prepareForPromotion(
    afterResponseSequence: startingReplayFloor
)
// 保留前驱事件水位 drain 和生命周期校验。
for item in replayLedger.successfulCommands(after: expectedResumeHandle.inputCheckpoint) {
    switch item.command {
    case let .audio(input): try await candidate.engine.sendAudio(input)
    case .endStream: try await candidate.engine.endStream()
    }
}
// 再次校验固定恢复游标和前驱身份后提交。
await candidate.commitPromotion()
```

重放失败必须执行 `cancelPromotion()`、关闭候选、清除 `promotionPending` 并唤醒等待者；不得替换 `active`。

- [ ] **Step 6: 增加重试、流结束、容量和清理测试**

先覆盖音频和流结束的原序重放：

```swift
@Test func endStreamReplaysAfterAudioInSubmissionOrder() async throws {
    let clock = TestSessionClock()
    let old = ScriptedTranslationEngine()
    let candidate = ScriptedTranslationEngine()
    let setupGate = CancellationGate()
    let factory = ScriptedEngineFactory(
        clock: clock,
        plans: [.candidate(old), .candidate(candidate, setup: setupGate)]
    )
    let session = ResilientTranslationSession(factory: factory, clock: clock)
    try await session.open(.japaneseToSimplifiedChinese(generationID: 41))
    await old.emit(.session(generationID: 41, .resumableHandle("H1")))
    let audio = TranslationInput.silence(
        mediaRange: 0.0..<0.1, segmentID: 1, generationID: 41
    )
    try await session.sendAudio(audio)
    let resuming = Task { try await session.resume(handle: "H1") }
    try await factory.waitForRequestCount(2)
    try await session.endStream()
    await setupGate.open()
    try await resuming.value
    #expect(await candidate.sentInputs == [audio])
    #expect(await candidate.endStreamCount == 1)
    await session.close()
}
```

同一句柄和更新句柄重试分别使用 `.failure(.setup)` 后接成功候选，断言 `factory.requests.map(\.resumeHandle)` 以及成功候选的 `sentInputs`：同一句柄收到全部旧检查点后命令；更新句柄只收到新检查点后的命令。失败发送测试给 `ScriptedTranslationEngine` 增加一次性 `sendError`，断言失败块不在候选 `sentInputs`。重放失败测试给候选增加一次性 `sendError`，断言候选关闭、旧连接未关闭、下一候选仍收到完整重放。容量和关闭测试使用可注入的小容量账本，断言第二个发送任务在容量释放前未完成、`close()` 后完成并抛出 `notOpen`，且下一代会话不含旧输入。

每个测试必须断言候选收到的 `sentInputs`、`endStreamCount`、候选/旧连接关闭次数和恢复事件，而非只断言任务没有抛错。测试名称固定为：`sameHandleRetryRetainsReplayCommands`、`newerHandleRetryPrunesCoveredCommands`、`failedOldSendIsNotReplayed`、`replayFailureCancelsCandidateAndKeepsPredecessor`、`replayCapacityBackpressuresAndCloseReleasesWaiter`、`closeClearsReplayStateAcrossGeneration`。

- [ ] **Step 7: 运行恢复会话测试并提交**

Run: `swift test --filter ResilientSessionTests`  
Expected: `PASS`；旧的“候选建立后句柄更新必须拒绝”测试已由连续重放成功测试替代，初始旧句柄拒绝测试仍通过。

```bash
git add Sources/STSTranslation/ResilientTranslationSession.swift Tests/STSTranslationTests/ResilientSessionTests.swift
git commit -m "fix: replay continuous input during session handoff"
```

---

### Task 4: 全量验证、真实媒体烟测和 PR 更新

**Files:**
- Verify: entire repository
- Generate: `.artifacts/acceptance-real-api.json`
- Modify only if evidence requires: acceptance documentation / Draft PR body

**Interfaces:**
- Consumes: Tasks 1-3 的完整实现
- Produces: 可复核的测试、构建、安全扫描、真实 API 报告和 Draft PR 状态

- [ ] **Step 1: 运行格式和定向测试**

```bash
swift format lint --recursive --strict Sources Tests
swift test --filter InputReplayLedgerTests
swift test --filter ResilientSessionTests
```

Expected: 全部退出码为0；如仓库没有 `swift format` 子命令，则使用项目现有格式检查命令并在验收记录中注明。

- [ ] **Step 2: 运行完整 Swift、插件和安全验证**

```bash
swift test
swift build -c release
npm --prefix iina-plugin test
npm --prefix iina-plugin run typecheck
npm --prefix iina-plugin run build
scripts/security-scan.sh Sources Tests scripts iina-plugin
```

Expected: Swift 全量测试、release 构建、插件测试/类型检查/构建和安全扫描全部通过。

- [ ] **Step 3: 使用用户媒体执行3分钟真实 API 严格烟测**

```bash
STS_REAL_API_SMOKE_MEDIA="/Users/penn/Movies/Girls.Band.Cry.S01.Repack.2024.1080p.AMZN.WEB-DL.H264.DDP2.0-ADWeb/Girls.Band.Cry.S01E04.2024.1080p.AMZN.WEB-DL.H264.DDP2.0-ADWeb.mkv" scripts/run-acceptance.sh --mode real-api-smoke --minutes 3 --report .artifacts/acceptance-real-api.json
```

Expected: 命令退出码为0；报告包含 `"status": "PASS"`、`"recovery_connection_valid": true`、`"sequence_integrity": true`、`"source_binding_valid": true`、`"no_translation_faults": true`，并且钥匙串读取无密码交互。

- [ ] **Step 4: 核对差异和提交边界**

```bash
git diff --check
git status --short
git log --oneline --decorate -8
```

Expected: 只有本计划列出的实现、测试和文档变更；`.superpowers/`、dotenv 暂缓计划和 `.artifacts/` 不进入提交。

- [ ] **Step 5: 记录验收证据并创建最终实现提交（如有文档变更）**

```bash
git add docs/acceptance.md
git commit -m "docs: record continuous handoff acceptance"
```

仅当仓库现有验收文档需要更新且内容来自本次实际输出时执行；不得提交 API 密钥、媒体文件、PCM、runner 日志或 `.artifacts`。

- [ ] **Step 6: 推送当前分支并更新 Draft PR**

```bash
git push origin feat/end-to-end-release
gh pr view 6 --json url,isDraft,headRefName,statusCheckRollup
```

Expected: 推送成功；PR #6 仍为 Draft，head 为 `feat/end-to-end-release`，PR 正文列出新增提交、自动化验证和真实 API `PASS` 证据。

- [ ] **Step 7: 完成前复核**

逐项对照 `docs/superpowers/specs/2026-07-20-continuous-session-handoff-replay-design.md` 的目标、异常处理、测试和完成标准。任何缺少直接证据的项目均视为未完成，不得仅凭窄测试宣称全部通过。
