import Foundation

public struct DependencyContainer: Sendable {
    public let pipelineDependencies: AudioPipelineDependencies
    public let queueCapacity: Int
    public let targetBufferSeconds: Double
    public let lowBufferSeconds: Double
    public let protectionBudget: Duration

    public init(
        pipelineDependencies: AudioPipelineDependencies,
        queueCapacity: Int = 22,
        targetBufferSeconds: Double = 8,
        lowBufferSeconds: Double = 3,
        protectionBudget: Duration = .seconds(15)
    ) {
        precondition(queueCapacity > 0)
        precondition(targetBufferSeconds >= 5 && targetBufferSeconds <= 15)
        precondition(lowBufferSeconds > 0 && lowBufferSeconds < targetBufferSeconds)
        precondition(protectionBudget > .zero)
        self.pipelineDependencies = pipelineDependencies
        self.queueCapacity = queueCapacity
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
