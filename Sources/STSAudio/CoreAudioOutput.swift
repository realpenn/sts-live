import AVFoundation
import Foundation
import STSMedia

public struct AudioSampleCursor: Equatable, Sendable {
    public let sampleRate: Int
    public private(set) var generationID: UInt64
    public private(set) var framePosition: Int64
    public private(set) var isPaused: Bool

    public init(sampleRate: Int, generationID: UInt64 = 0) {
        precondition(sampleRate > 0, "sample cursor rate must be positive")
        self.sampleRate = sampleRate
        self.generationID = generationID
        framePosition = 0
        isPaused = false
    }

    public var seconds: Double {
        Double(framePosition) / Double(sampleRate)
    }

    public mutating func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    public mutating func advance(frameCount: Int) {
        guard !isPaused, frameCount > 0 else { return }
        let (next, overflow) = framePosition.addingReportingOverflow(Int64(frameCount))
        framePosition = overflow ? .max : next
    }

    mutating func synchronize(framePosition: Int64) {
        guard !isPaused, framePosition > self.framePosition else { return }
        self.framePosition = framePosition
    }

    mutating func freeze(framePosition: Int64) {
        synchronize(framePosition: framePosition)
        isPaused = true
    }

    public mutating func reset(generationID: UInt64) {
        self.generationID = generationID
        framePosition = 0
    }
}

public actor CoreAudioOutput {
    private let engine: AVAudioEngine
    private let player: AVAudioPlayerNode
    private let format: AVAudioFormat
    private var cursor = AudioSampleCursor(sampleRate: 48_000)
    private var completedFramePosition: Int64 = 0
    private var playerGain = PlayerGain(iinaVolume: 100, muted: false)

    public init() throws {
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        format = try audioFormat(sampleRate: 48_000, channelCount: 2)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    public func start() throws {
        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                throw AudioError.conversionFailed(error.localizedDescription)
            }
        }
        cursor.setPaused(false)
        applyPlayerGain()
        player.play()
    }

    public func schedule(_ block: PCMBlock) throws {
        guard block.frameCount > 0,
              block.samples.count == block.frameCount * 2,
              block.samples.allSatisfy(\.isFinite)
        else {
            throw AudioError.blockContractViolation
        }
        if cursor.generationID != block.generationID {
            player.stop()
            cursor.reset(generationID: block.generationID)
            completedFramePosition = 0
        }
        let audio = try AudioSamples(
            samples: block.samples,
            sampleRate: 48_000,
            channelCount: 2
        )
        let buffer = try makeAudioBuffer(audio, format: format)
        let frames = block.frameCount
        let generationID = block.generationID
        player.scheduleBuffer(
            buffer,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task {
                await self?.didFinish(frameCount: frames, generationID: generationID)
            }
        }
    }

    public func pause() {
        let beforePause = currentPlayerFramePosition()
        player.pause()
        cursor.freeze(framePosition: max(beforePause, currentPlayerFramePosition()))
    }

    public func resume() throws {
        if !engine.isRunning {
            try start()
            return
        }
        cursor.setPaused(false)
        player.play()
    }

    public func stop() {
        player.stop()
        engine.stop()
        cursor.setPaused(true)
    }

    public func setPlayerGain(_ gain: PlayerGain) {
        playerGain = gain
        applyPlayerGain()
    }

    public func sampleCursor() -> AudioSampleCursor {
        cursor.synchronize(framePosition: currentPlayerFramePosition())
        return cursor
    }

    private func didFinish(frameCount: Int, generationID: UInt64) {
        guard generationID == cursor.generationID else { return }
        let (next, overflow) = completedFramePosition.addingReportingOverflow(Int64(frameCount))
        completedFramePosition = overflow ? .max : next
        cursor.synchronize(framePosition: completedFramePosition)
    }

    private func applyPlayerGain() {
        player.volume = Float(playerGain.linearGain)
    }

    private func currentPlayerFramePosition() -> Int64 {
        var position = completedFramePosition
        guard let renderTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: renderTime)
        else {
            return position
        }
        position = max(position, playerTime.sampleTime)
        return max(0, position)
    }
}
