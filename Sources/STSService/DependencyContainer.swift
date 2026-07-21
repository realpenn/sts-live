import Foundation

public struct DependencyContainer: Sendable {
    public static let decodedBlockDurationSeconds = 0.1

    public let pipelineDependencies: AudioPipelineDependencies
    public let queueCapacity: Int
    public let targetBufferSeconds: Double
    public let lowBufferSeconds: Double
    public let protectionBudget: Duration

    public init(
        pipelineDependencies: AudioPipelineDependencies,
        queueCapacity: Int? = nil,
        targetBufferSeconds: Double = 8,
        lowBufferSeconds: Double = 3,
        protectionBudget: Duration = .seconds(15)
    ) {
        precondition(targetBufferSeconds >= 5 && targetBufferSeconds <= 15)
        precondition(lowBufferSeconds > 0 && lowBufferSeconds < targetBufferSeconds)
        precondition(protectionBudget > .zero)
        let resolvedQueueCapacity = queueCapacity ?? Int(ceil(
            (targetBufferSeconds + 2) / Self.decodedBlockDurationSeconds
        ))
        precondition(resolvedQueueCapacity > 0)
        self.pipelineDependencies = pipelineDependencies
        self.queueCapacity = resolvedQueueCapacity
        self.targetBufferSeconds = targetBufferSeconds
        self.lowBufferSeconds = lowBufferSeconds
        self.protectionBudget = protectionBudget
    }

    public func makeAudioPipeline() -> AudioPipeline {
        AudioPipeline(
            dependencies: pipelineDependencies,
            queueCapacity: queueCapacity
        )
    }

    public func makeSessionCoordinator(
        send: @escaping SessionCoordinator.MessageSink
    ) -> SessionCoordinator {
        SessionCoordinator(
            pipeline: makeAudioPipeline(),
            targetSeconds: targetBufferSeconds,
            lowSeconds: lowBufferSeconds,
            protectionBudget: protectionBudget,
            send: send
        )
    }

    public static func live(dataRootURL: URL) throws -> DependencyContainer {
        try LiveDependencyFactory.make(dataRootURL: dataRootURL)
    }
}
