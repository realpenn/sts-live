import STSMedia

public protocol SeparatorBackend: Sendable {
    var identifier: String { get }
    var modelVersion: String { get }
    func separate(_ input: PCMBlock) async throws -> SeparatedBlock
}

public struct SeparatedBlock: Equatable, Sendable {
    public let vocalCandidate: PCMBlock
    public let accompaniment: PCMBlock
    public let range: Range<Double>
    public let generationID: UInt64

    public init(vocalCandidate: PCMBlock, accompaniment: PCMBlock) throws {
        guard vocalCandidate.format == accompaniment.format,
              vocalCandidate.frameCount == accompaniment.frameCount,
              vocalCandidate.range == accompaniment.range,
              vocalCandidate.generationID == accompaniment.generationID
        else {
            throw SeparatorError.contractViolation
        }
        self.vocalCandidate = vocalCandidate
        self.accompaniment = accompaniment
        self.range = vocalCandidate.range
        self.generationID = vocalCandidate.generationID
    }

    public var reconstructedSamples: [Float] {
        zip(vocalCandidate.samples, accompaniment.samples).map(+)
    }
}

public enum SeparatorError: String, Error, Equatable, Sendable {
    case contractViolation = "separator_contract_violation"
    case backendUnavailable = "separator_backend_unavailable"
    case invalidBenchmarkManifest = "separator_invalid_benchmark_manifest"
}
