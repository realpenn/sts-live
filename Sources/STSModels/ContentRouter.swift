import Foundation

public struct Score: Codable, Equatable, Sendable {
    public let speech: Double
    public let singing: Double
    public let humming: Double
    public let music: Double

    public init(speech: Double, singing: Double, humming: Double, music: Double) {
        self.speech = speech
        self.singing = singing
        self.humming = humming
        self.music = music
    }
}

public struct YAMNetVocalCalibration: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case linearClamp = "linear_clamp"
        case linearClampWithMinimumHangover = "linear_clamp_with_minimum_hangover"
    }

    public static let production = YAMNetVocalCalibration(
        scale: 1.883_649_089_489_800_1,
        singingHangoverWindows: 3
    )
    public static let identity = YAMNetVocalCalibration(scale: 1)

    public let kind: Kind
    public let scale: Double
    public let singingHangoverWindows: Int

    public init(scale: Double, singingHangoverWindows: Int = 0) {
        precondition(scale > 0, "YAMNet vocal calibration scale must be positive")
        precondition(
            singingHangoverWindows >= 0,
            "YAMNet singing hangover windows must not be negative"
        )
        kind = singingHangoverWindows == 0
            ? .linearClamp
            : .linearClampWithMinimumHangover
        self.scale = scale
        self.singingHangoverWindows = singingHangoverWindows
    }

    public func calibrated(_ score: Score) -> Score {
        Score(
            speech: score.speech,
            singing: min(max(score.singing / scale, 0), 1),
            humming: min(max(score.humming / scale, 0), 1),
            music: score.music
        )
    }
}

public enum RouteKind: String, Codable, Equatable, Sendable {
    case dialogue
    case singing
    case nonVocal = "non_vocal"
    case uncertain
}

public struct RoutedSegment: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let generationID: UInt64
    public let kind: RouteKind

    public init(start: Double, end: Double, generationID: UInt64, kind: RouteKind) {
        self.start = start
        self.end = end
        self.generationID = generationID
        self.kind = kind
    }
}

public struct ContentRouter: Sendable {
    private let calibration: YAMNetVocalCalibration

    public init(calibration: YAMNetVocalCalibration = .production) {
        self.calibration = calibration
    }

    public var requiredScoreCount: Int {
        calibration.singingHangoverWindows + 2
    }

    public func route(vadActive: Bool, scores: [Score]) -> RouteKind {
        guard let current = scores.last else {
            return vadActive ? .uncertain : .nonVocal
        }

        let calibratedCurrent = calibration.calibrated(current)
        let calibratedScores = scores.map(calibration.calibrated)
        let currentIndex = calibratedScores.index(before: calibratedScores.endIndex)
        let firstTriggerIndex = max(
            calibratedScores.startIndex,
            currentIndex - calibration.singingHangoverWindows
        )
        let hasRecentSingingTrigger = calibratedScores.indices[firstTriggerIndex...currentIndex]
            .contains { index in
                let vocal = max(
                    calibratedScores[index].singing,
                    calibratedScores[index].humming
                )
                if vocal >= 0.55 {
                    return true
                }
                guard index > calibratedScores.startIndex else { return false }
                let previous = calibratedScores[calibratedScores.index(before: index)]
                return vocal >= 0.45 && max(previous.singing, previous.humming) >= 0.45
            }
        if hasRecentSingingTrigger {
            return .singing
        }
        if !vadActive {
            return .nonVocal
        }
        if calibratedCurrent.speech >= 0.50
            && calibratedCurrent.singing < 0.35
            && calibratedCurrent.humming < 0.35
        {
            return .dialogue
        }
        return .uncertain
    }

    public func route(segment: SpeechSegment, scores: [Score]) -> RoutedSegment {
        RoutedSegment(
            start: segment.start,
            end: segment.end,
            generationID: segment.generationID,
            kind: route(vadActive: true, scores: scores)
        )
    }
}

public struct YAMNetQualification: Codable, Equatable, Sendable {
    public let top1Agreement: Double
    public let singingRecall: Double
    public let singingSentAsDialogueRatio: Double
    public let dialogueRecall: Double
    public let realtimeFactor: Double

    public init(
        top1Agreement: Double,
        singingRecall: Double,
        singingSentAsDialogueRatio: Double,
        dialogueRecall: Double,
        realtimeFactor: Double
    ) {
        self.top1Agreement = top1Agreement
        self.singingRecall = singingRecall
        self.singingSentAsDialogueRatio = singingSentAsDialogueRatio
        self.dialogueRecall = dialogueRecall
        self.realtimeFactor = realtimeFactor
    }

    public var accepted: Bool {
        top1Agreement >= 0.98
            && singingRecall >= 0.95
            && singingSentAsDialogueRatio <= 0.02
            && dialogueRecall >= 0.95
            && realtimeFactor <= 0.10
    }
}
