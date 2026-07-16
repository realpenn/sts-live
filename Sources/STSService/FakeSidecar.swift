import Foundation
import STSProtocol

public struct FakeSidecarScenario: Codable, Equatable, Sendable {
    public let initialMediaTime: Double
    public let initialGenerationID: UInt64
    public let seekMediaTime: Double
    public let seekGenerationID: UInt64
    public let targetBufferSeconds: Double

    public init(
        initialMediaTime: Double,
        initialGenerationID: UInt64,
        seekMediaTime: Double,
        seekGenerationID: UInt64,
        targetBufferSeconds: Double
    ) throws {
        guard
            initialMediaTime.isFinite,
            initialMediaTime >= 0,
            seekMediaTime.isFinite,
            seekMediaTime >= 0,
            targetBufferSeconds.isFinite,
            targetBufferSeconds > 0,
            initialGenerationID <= 9_007_199_254_740_991,
            seekGenerationID <= 9_007_199_254_740_991
        else {
            throw FakeSidecarScenarioError.invalidValue
        }
        self.initialMediaTime = initialMediaTime
        self.initialGenerationID = initialGenerationID
        self.seekMediaTime = seekMediaTime
        self.seekGenerationID = seekGenerationID
        self.targetBufferSeconds = targetBufferSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            initialMediaTime: container.decode(Double.self, forKey: .initialMediaTime),
            initialGenerationID: container.decode(UInt64.self, forKey: .initialGenerationID),
            seekMediaTime: container.decode(Double.self, forKey: .seekMediaTime),
            seekGenerationID: container.decode(UInt64.self, forKey: .seekGenerationID),
            targetBufferSeconds: container.decode(Double.self, forKey: .targetBufferSeconds)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case initialMediaTime = "initial_media_time"
        case initialGenerationID = "initial_generation_id"
        case seekMediaTime = "seek_media_time"
        case seekGenerationID = "seek_generation_id"
        case targetBufferSeconds = "target_buffer_seconds"
    }
}

public enum FakeSidecarScenarioError: Error, Equatable, Sendable {
    case invalidValue
}

public struct FakeSidecarBehavior: Sendable {
    public let scenario: FakeSidecarScenario

    public init(scenario: FakeSidecarScenario) {
        self.scenario = scenario
    }

    public func responses(to message: ClientMessage) -> [ServerMessage] {
        switch message {
        case let .sessionOpen(open):
            return readyResponses(
                mediaTime: open.mediaTime,
                generationID: open.generationID,
                state: .prebuffering
            )
        case let .transportSeek(anchor):
            return readyResponses(
                mediaTime: anchor.mediaTime,
                generationID: anchor.generationID,
                state: .relocating
            )
        default:
            return []
        }
    }

    private func readyResponses(
        mediaTime: Double,
        generationID: UInt64,
        state: SessionPhase
    ) -> [ServerMessage] {
        [
            .sessionState(.init(
                state: state,
                bufferSeconds: 0,
                degradationReason: nil
            )),
            .sessionReady(.init(
                playableStart: mediaTime,
                coverageEnd: mediaTime + scenario.targetBufferSeconds,
                generationID: generationID
            )),
        ]
    }
}
