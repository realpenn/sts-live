import CryptoKit
import Foundation

enum YAMNetRouteProjectionError: Error, LocalizedError, Sendable {
    case resourceUnavailable(String)
    case invalidMetadata(String)
    case checksumMismatch
    case invalidEmbeddingCount(Int)
    case invalidScoreCount(Int)

    var errorDescription: String? {
        switch self {
        case .resourceUnavailable(let name):
            "YAMNet route projection resource is unavailable: \(name)"
        case .invalidMetadata(let message):
            "YAMNet route projection metadata is invalid: \(message)"
        case .checksumMismatch:
            "YAMNet route projection checksum does not match"
        case .invalidEmbeddingCount(let count):
            "YAMNet route projection requires 1024 embedding values, received \(count)"
        case .invalidScoreCount(let count):
            "YAMNet route projection requires 521 scores, received \(count)"
        }
    }
}

struct YAMNetRouteProjection: Sendable {
    static let productionMetadataSHA256 =
        "985fb8b72f69d7a99edcef8a0362204dd2434d3f7615f0e72ff8b6dcc50320ec"
    static let productionWeightsSHA256 =
        "74dba932e5632190e8cce69ea1d33b3ef9e3ad99ee98e3e9bf4546a9d0ae9466"

    private struct Metadata: Decodable {
        struct Resource: Decodable {
            let filename: String
            let format: String
            let floatCount: Int
            let sha256: String
        }

        struct Calibration: Decodable {
            let scale: Double
            let singingHangoverWindows: Int
        }

        let schemaVersion: Int
        let kind: String
        let featureTransform: String
        let featureCount: Int
        let hiddenUnits: Int
        let weightsResource: Resource
        let calibration: Calibration?
    }

    let featureCount: Int
    let hiddenUnits: Int
    let calibrationScale: Double
    let singingHangoverWindows: Int

    private let featureMeans: [Float]
    private let featureStandardDeviations: [Float]
    private let hiddenWeights: [Float]
    private let hiddenBiases: [Float]
    private let outputWeights: [Float]
    private let outputBias: Float

    static func production() throws -> Self {
        guard let metadataURL = Bundle.module.url(
            forResource: "YAMNetRouteHead",
            withExtension: "json"
        ) else {
            throw YAMNetRouteProjectionError.resourceUnavailable("YAMNetRouteHead.json")
        }
        guard let weightsURL = Bundle.module.url(
            forResource: "YAMNetRouteHead",
            withExtension: "bin"
        ) else {
            throw YAMNetRouteProjectionError.resourceUnavailable("YAMNetRouteHead.bin")
        }
        let metadataData = try Data(contentsOf: metadataURL)
        let weightsData = try Data(contentsOf: weightsURL)
        guard digest(metadataData) == productionMetadataSHA256,
              digest(weightsData) == productionWeightsSHA256
        else {
            throw YAMNetRouteProjectionError.checksumMismatch
        }
        let projection = try Self(
            metadataData: metadataData,
            weightsData: weightsData
        )
        guard projection.calibrationScale == YAMNetVocalCalibration.production.scale,
              projection.singingHangoverWindows
                == YAMNetVocalCalibration.production.singingHangoverWindows
        else {
            throw YAMNetRouteProjectionError.invalidMetadata(
                "production calibration does not match the router"
            )
        }
        return projection
    }

    init(metadataData: Data, weightsData: Data) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let metadata: Metadata
        do {
            metadata = try decoder.decode(Metadata.self, from: metadataData)
        } catch {
            throw YAMNetRouteProjectionError.invalidMetadata(error.localizedDescription)
        }
        guard metadata.schemaVersion == 1,
              metadata.kind == "yamnet_embedding_mlp_head",
              metadata.featureTransform == "identity",
              metadata.featureCount > 0,
              metadata.hiddenUnits > 0,
              metadata.weightsResource.format == "little_endian_float32"
        else {
            throw YAMNetRouteProjectionError.invalidMetadata("unsupported projection format")
        }
        let actualDigest = Self.digest(weightsData)
        guard actualDigest == metadata.weightsResource.sha256 else {
            throw YAMNetRouteProjectionError.checksumMismatch
        }
        guard weightsData.count.isMultiple(of: MemoryLayout<Float>.size) else {
            throw YAMNetRouteProjectionError.invalidMetadata("unaligned weights")
        }
        let values = weightsData.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: MemoryLayout<UInt32>.size).map { offset in
                let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                return Float(bitPattern: UInt32(littleEndian: bits))
            }
        }
        guard values.count == metadata.weightsResource.floatCount else {
            throw YAMNetRouteProjectionError.invalidMetadata("weight count does not match")
        }

        featureCount = metadata.featureCount
        hiddenUnits = metadata.hiddenUnits
        calibrationScale = metadata.calibration?.scale ?? 1
        singingHangoverWindows = metadata.calibration?.singingHangoverWindows ?? 0
        var offset = 0
        func take(_ count: Int) throws -> [Float] {
            guard count >= 0, offset + count <= values.count else {
                throw YAMNetRouteProjectionError.invalidMetadata("parameter count does not match")
            }
            defer { offset += count }
            return Array(values[offset..<(offset + count)])
        }
        featureMeans = try take(featureCount)
        featureStandardDeviations = try take(featureCount)
        hiddenWeights = try take(featureCount * hiddenUnits)
        hiddenBiases = try take(hiddenUnits)
        outputWeights = try take(hiddenUnits)
        guard offset + 1 == values.count else {
            throw YAMNetRouteProjectionError.invalidMetadata("trailing projection parameters")
        }
        outputBias = values[offset]
        guard featureStandardDeviations.allSatisfy({ $0 > 0 && $0.isFinite }) else {
            throw YAMNetRouteProjectionError.invalidMetadata("invalid standard deviation")
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func project(embedding: [Double], scores: [Double]) throws -> Score {
        guard embedding.count == featureCount else {
            throw YAMNetRouteProjectionError.invalidEmbeddingCount(embedding.count)
        }
        guard scores.count == 521 else {
            throw YAMNetRouteProjectionError.invalidScoreCount(scores.count)
        }
        var hidden = hiddenBiases
        for featureIndex in 0..<featureCount {
            let normalized = (
                Float(embedding[featureIndex]) - featureMeans[featureIndex]
            ) / featureStandardDeviations[featureIndex]
            let rowOffset = featureIndex * hiddenUnits
            for hiddenIndex in 0..<hiddenUnits {
                hidden[hiddenIndex] += normalized * hiddenWeights[rowOffset + hiddenIndex]
            }
        }
        var logit = outputBias
        for index in 0..<hiddenUnits {
            logit += max(hidden[index], 0) * outputWeights[index]
        }
        let singing: Double
        if logit >= 0 {
            singing = 1 / (1 + exp(-Double(logit)))
        } else {
            let exponential = exp(Double(logit))
            singing = exponential / (1 + exponential)
        }
        return Score(
            speech: 1 - singing,
            singing: singing,
            humming: 0,
            music: scores[132]
        )
    }
}
