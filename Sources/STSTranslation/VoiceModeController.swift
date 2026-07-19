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
    case transcriptionUnavailable
    case transcriptionRestored
}

public enum VoiceModeTransition: Equatable, Sendable {
    case unchanged(mode: VoiceMode)
    case queued(mode: VoiceMode, reason: VoiceModeStateReason)
    case applied(mode: VoiceMode, reason: VoiceModeStateReason)
    case cancelled(mode: VoiceMode, reason: VoiceModeStateReason)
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
        var inputTranscriptionEnabled: Bool
        var outputTranscriptionEnabled: Bool

        var transcriptionsAvailable: Bool {
            inputTranscriptionEnabled && outputTranscriptionEnabled
        }
    }

    private let lock = NSLock()
    private let monitor: AudioHealthMonitor
    private var state: State

    public init(
        inputTranscriptionEnabled: Bool,
        outputTranscriptionEnabled: Bool,
        monitor: AudioHealthMonitor = AudioHealthMonitor()
    ) {
        self.monitor = monitor
        self.state = State(
            inputTranscriptionEnabled: inputTranscriptionEnabled,
            outputTranscriptionEnabled: outputTranscriptionEnabled
        )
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
        lock.withLock {
            state.transcriptionsAvailable
                ? .available
                : .unavailable(reason: .transcriptionRequired)
        }
    }

    public var cacheVoiceMode: VoiceCacheMode {
        lock.withLock {
            switch state.mode {
            case .characterized:
                .geminiNative
            case .stable:
                SystemVoiceRenderer.cacheVoiceMode
            }
        }
    }

    @discardableResult
    public func select(
        _ requestedMode: VoiceMode,
        isDialogueGap: Bool = false
    ) -> VoiceModeTransition {
        lock.withLock {
            guard requestedMode != .stable || state.transcriptionsAvailable else {
                return .rejected(.transcriptionRequired)
            }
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
    public func updateTranscriptionSettings(
        inputEnabled: Bool,
        outputEnabled: Bool
    ) -> VoiceModeTransition {
        lock.withLock {
            let wereAvailable = state.transcriptionsAvailable
            state.inputTranscriptionEnabled = inputEnabled
            state.outputTranscriptionEnabled = outputEnabled
            if state.transcriptionsAvailable {
                if !wereAvailable {
                    state.statusReason = .transcriptionRestored
                    if let pending = state.pending,
                       pending.reason == .transcriptionUnavailable {
                        state.pending = nil
                        return .cancelled(
                            mode: pending.mode,
                            reason: .transcriptionRestored
                        )
                    }
                }
                return .unchanged(mode: state.mode)
            }
            state.statusReason = .transcriptionUnavailable
            if state.pending?.mode == .stable {
                state.pending = nil
                return .cancelled(mode: .stable, reason: .transcriptionUnavailable)
            }
            if state.mode == .stable {
                if state.pending?.reason == .userRequested {
                    return .unchanged(mode: state.mode)
                }
                state.pending = (.characterized, .transcriptionUnavailable)
                return .queued(
                    mode: .characterized,
                    reason: .transcriptionUnavailable
                )
            }
            return .unchanged(mode: state.mode)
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
        _ observation: AudioHealthObservation
    ) -> [VoiceHealthDisposition] {
        monitor.observe(observation).map(handle)
    }

    private func handle(_ incident: AudioHealthIncident) -> VoiceHealthDisposition {
        lock.withLock {
            guard incident.action == .switchToStableVoice,
                  state.transcriptionsAvailable
            else {
                state.statusReason = .translationFailure(incident.failure)
                return .handleTranslationFailure(reason: incident.failure)
            }
            guard state.mode == .characterized else {
                return .noChange
            }
            state.mode = .stable
            state.pending = nil
            state.statusReason = .objectiveAudioFailure(incident.failure)
            return .switchedToStableVoice(reason: incident.failure)
        }
    }
}
