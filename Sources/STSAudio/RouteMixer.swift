import Foundation
import STSMedia
import STSModels

public enum DubbingMode: String, Codable, Equatable, Sendable {
    case chinese
    case japanese
}

public struct PlayerGain: Equatable, Sendable {
    public let iinaVolume: Double
    public let muted: Bool

    public init(iinaVolume: Double, muted: Bool) {
        self.iinaVolume = iinaVolume.isFinite ? min(max(iinaVolume, 0), 100) : 0
        self.muted = muted
    }

    var linearGain: Double {
        muted ? 0 : iinaVolume / 100
    }
}

public struct RouteMixResult: Equatable, Sendable {
    public let block: PCMBlock
    public let residualGain: Double
    public let peak: Double
}

public struct RouteMixer: Sendable {
    public static let sampleRate = 48_000
    public static let routeCrossfadeFrames = 4_800
    public static let modeCrossfadeFrames = 12_000

    private struct MixState: Equatable, Sendable {
        let kind: RouteKind
        let mode: DubbingMode
    }

    private struct MixWeights: Sendable {
        let accompaniment: Double
        let vocal: Double
        let chinese: Double
    }

    private struct Transition: Sendable {
        let fromWeights: MixWeights
        let toState: MixState
        let toWeights: MixWeights
        let totalFrames: Int
        var completedFrames: Int
    }

    public let residualDB: Double
    public let residualGain: Double
    private var state: MixState?
    private var transition: Transition?
    private var heldChineseFrame: [Float]?

    public init(residualDB: Double = -24) throws {
        guard residualDB.isFinite, residualDB <= 0 else {
            throw AudioError.invalidResidualGain(residualDB)
        }
        self.residualDB = residualDB
        residualGain = pow(10, residualDB / 20)
    }

    public mutating func reset() {
        state = nil
        transition = nil
        heldChineseFrame = nil
    }

    public mutating func mix(
        kind: RouteKind,
        mode: DubbingMode,
        accompaniment: PCMBlock,
        vocal: PCMBlock,
        chinese: PCMBlock?
    ) throws -> RouteMixResult {
        try validate(accompaniment: accompaniment, vocal: vocal, chinese: chinese)
        let target = MixState(kind: kind, mode: mode)
        beginTransitionIfNeeded(to: target)
        let activeTransition = transition
        let targetWeights = weights(for: target)
        if targetWeights.chinese > 0
            || activeTransition.map({ $0.toWeights.chinese > 0 }) == true
        {
            guard chinese != nil else { throw AudioError.missingChineseAudio }
        }

        let frameCount = vocal.frameCount
        var output = [Float](repeating: 0, count: vocal.samples.count)
        var peak = 0.0
        for frame in 0..<frameCount {
            let frameWeights = activeTransition.map { transition in
                let gains = Self.equalPowerGains(
                    frame: transition.completedFrames + frame,
                    totalFrames: transition.totalFrames
                )
                return Self.blend(
                    transition.fromWeights,
                    transition.toWeights,
                    gains: gains
                )
            } ?? targetWeights
            for channel in 0..<2 {
                let index = frame * 2 + channel
                let mixed = sample(
                    weights: frameWeights,
                    index: index,
                    accompaniment: accompaniment,
                    vocal: vocal,
                    chinese: chinese
                )
                let safe = min(max(mixed, -1), 1)
                peak = max(peak, abs(safe))
                output[index] = Float(safe)
            }
        }
        if let chinese {
            heldChineseFrame = Array(chinese.samples.suffix(2))
        }
        advanceTransition(by: frameCount, target: target)
        return RouteMixResult(
            block: PCMBlock(
                samples: output,
                range: vocal.range,
                generationID: vocal.generationID
            ),
            residualGain: residualGain,
            peak: peak
        )
    }

    public static func equalPowerGains(
        frame: Int,
        totalFrames: Int
    ) -> (from: Double, to: Double) {
        guard totalFrames > 1 else { return (0, 1) }
        let progress = min(max(Double(frame) / Double(totalFrames - 1), 0), 1)
        let angle = progress * .pi / 2
        return (cos(angle), sin(angle))
    }

    private mutating func beginTransitionIfNeeded(to target: MixState) {
        guard let state else {
            self.state = target
            transition = nil
            return
        }
        if let active = transition {
            guard active.toState != target else { return }
            let boundaryGains = Self.equalPowerGains(
                frame: active.completedFrames,
                totalFrames: active.totalFrames
            )
            let currentWeights = Self.blend(
                active.fromWeights,
                active.toWeights,
                gains: boundaryGains
            )
            let frames = active.toState.mode == target.mode
                ? Self.routeCrossfadeFrames
                : Self.modeCrossfadeFrames
            transition = Transition(
                fromWeights: currentWeights,
                toState: target,
                toWeights: weights(for: target),
                totalFrames: frames,
                completedFrames: 0
            )
            return
        }
        guard state != target else { return }
        let frames = state.mode == target.mode
            ? Self.routeCrossfadeFrames
            : Self.modeCrossfadeFrames
        transition = Transition(
            fromWeights: weights(for: state),
            toState: target,
            toWeights: weights(for: target),
            totalFrames: frames,
            completedFrames: 0
        )
    }

    private mutating func advanceTransition(by frameCount: Int, target: MixState) {
        guard var transition else {
            state = target
            return
        }
        transition.completedFrames += frameCount
        if transition.completedFrames >= transition.totalFrames {
            state = transition.toState
            self.transition = nil
        } else {
            self.transition = transition
        }
    }

    private func sample(
        weights: MixWeights,
        index: Int,
        accompaniment: PCMBlock,
        vocal: PCMBlock,
        chinese: PCMBlock?
    ) -> Double {
        Double(accompaniment.samples[index]) * weights.accompaniment
            + Double(vocal.samples[index]) * weights.vocal
            + Double(chinese?.samples[index] ?? heldChineseFrame?[index % 2] ?? 0)
                * weights.chinese
    }

    private func weights(for state: MixState) -> MixWeights {
        if state.kind == .dialogue && state.mode == .chinese {
            return MixWeights(accompaniment: 1, vocal: residualGain, chinese: 1)
        }
        return MixWeights(accompaniment: 1, vocal: 1, chinese: 0)
    }

    private static func blend(
        _ from: MixWeights,
        _ to: MixWeights,
        gains: (from: Double, to: Double)
    ) -> MixWeights {
        MixWeights(
            accompaniment: from.accompaniment * gains.from + to.accompaniment * gains.to,
            vocal: from.vocal * gains.from + to.vocal * gains.to,
            chinese: from.chinese * gains.from + to.chinese * gains.to
        )
    }

    private func validate(
        accompaniment: PCMBlock,
        vocal: PCMBlock,
        chinese: PCMBlock?
    ) throws {
        guard vocal.frameCount > 0,
              vocal.samples.count == vocal.frameCount * 2,
              accompaniment.samples.count == vocal.samples.count,
              accompaniment.format == vocal.format,
              accompaniment.range == vocal.range,
              accompaniment.generationID == vocal.generationID,
              accompaniment.samples.allSatisfy(\.isFinite),
              vocal.samples.allSatisfy(\.isFinite)
        else {
            throw AudioError.blockContractViolation
        }
        if let chinese {
            guard chinese.samples.count == vocal.samples.count,
                  chinese.format == vocal.format,
                  chinese.range == vocal.range,
                  chinese.generationID == vocal.generationID,
                  chinese.samples.allSatisfy(\.isFinite)
            else {
                throw AudioError.blockContractViolation
            }
        }
    }
}
