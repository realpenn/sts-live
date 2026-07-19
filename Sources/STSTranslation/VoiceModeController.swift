import Foundation
import STSAudio

public enum VoiceMode: Equatable, Sendable {
    case characterized
    case stable
}

public enum VoiceModeRejectionReason: Equatable, Sendable {
    case transcriptionRequired

    public var userMessage: String {
        switch self {
        case .transcriptionRequired:
            "Stable voice requires both input and output transcription."
        }
    }
}

public enum StableVoiceAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: VoiceModeRejectionReason)
}

public enum VoiceModeStateReason: Equatable, Sendable {
    case userRequested
    case objectiveAudioFailure(AudioHealthFailure)
    case translationFailure(AudioHealthFailure)
}

public enum VoiceModeTransition: Equatable, Sendable {
    case unchanged(mode: VoiceMode)
    case queued(mode: VoiceMode, reason: VoiceModeStateReason)
    case applied(mode: VoiceMode, reason: VoiceModeStateReason)
    case rejected(VoiceModeRejectionReason)
}

public enum VoiceHealthDisposition: Equatable, Sendable {
    case noChange
    case switchedToStableVoice(reason: AudioHealthFailure)
    case handleTranslationFailure(reason: AudioHealthFailure)
}

public final class VoiceModeController: @unchecked Sendable {
    private struct State {
        var mode = VoiceMode.characterized
        var pending: (mode: VoiceMode, reason: VoiceModeStateReason)?
        var statusReason: VoiceModeStateReason?
    }

    private let lock = NSLock()
    private let inputTranscriptionEnabled: Bool
    private let outputTranscriptionEnabled: Bool
    private let monitor: AudioHealthMonitor
    private var state = State()

    public init(
        inputTranscriptionEnabled: Bool,
        outputTranscriptionEnabled: Bool,
        monitor: AudioHealthMonitor = AudioHealthMonitor()
    ) {
        self.inputTranscriptionEnabled = inputTranscriptionEnabled
        self.outputTranscriptionEnabled = outputTranscriptionEnabled
        self.monitor = monitor
    }

    public convenience init(
        transcriptionEnabled: Bool,
        monitor: AudioHealthMonitor = AudioHealthMonitor()
    ) {
        self.init(
            inputTranscriptionEnabled: transcriptionEnabled,
            outputTranscriptionEnabled: transcriptionEnabled,
            monitor: monitor
        )
    }

    public var mode: VoiceMode {
        lock.withLock { state.mode }
    }

    public var pendingMode: VoiceMode? {
        lock.withLock { state.pending?.mode }
    }

    public var statusReason: VoiceModeStateReason? {
        lock.withLock { state.statusReason }
    }

    public var stableVoiceAvailability: StableVoiceAvailability {
        transcriptionsAvailable
            ? .available
            : .unavailable(reason: .transcriptionRequired)
    }

    public var cacheVoiceMode: VoiceCacheMode {
        switch mode {
        case .characterized:
            .geminiNative
        case .stable:
            SystemVoiceRenderer.cacheVoiceMode
        }
    }

    @discardableResult
    public func select(
        _ requestedMode: VoiceMode,
        isDialogueGap: Bool = false
    ) -> VoiceModeTransition {
        guard requestedMode != .stable || transcriptionsAvailable else {
            return .rejected(.transcriptionRequired)
        }

        return lock.withLock {
            guard requestedMode != state.mode else {
                state.pending = nil
                return .unchanged(mode: state.mode)
            }
            if isDialogueGap {
                state.mode = requestedMode
                state.pending = nil
                state.statusReason = .userRequested
                return .applied(mode: requestedMode, reason: .userRequested)
            }
            state.pending = (requestedMode, .userRequested)
            return .queued(mode: requestedMode, reason: .userRequested)
        }
    }

    @discardableResult
    public func dialogueGapReached() -> VoiceModeTransition {
        lock.withLock {
            guard let pending = state.pending else {
                return .unchanged(mode: state.mode)
            }
            state.mode = pending.mode
            state.pending = nil
            state.statusReason = pending.reason
            return .applied(mode: pending.mode, reason: pending.reason)
        }
    }

    @discardableResult
    public func handle(
        _ signal: HealthSignal,
        transcript: String?
    ) -> VoiceHealthDisposition {
        guard let reason = monitor.failure(for: signal) else {
            return .noChange
        }
        guard transcriptionsAvailable,
              monitor.action(for: signal, transcript: transcript) == .switchToStableVoice
        else {
            lock.withLock {
                state.statusReason = .translationFailure(reason)
            }
            return .handleTranslationFailure(reason: reason)
        }
        lock.withLock {
            state.mode = .stable
            state.pending = nil
            state.statusReason = .objectiveAudioFailure(reason)
        }
        return .switchedToStableVoice(reason: reason)
    }

    private var transcriptionsAvailable: Bool {
        inputTranscriptionEnabled && outputTranscriptionEnabled
    }
}
