import CoreML
import Foundation

public enum YAMNetClassifierError: Error, Equatable, LocalizedError, Sendable {
    case invalidWindowSampleCount(Int)
    case modelCompilationFailed(String)
    case modelLoadFailed(String)
    case predictionFailed(String)
    case missingScores
    case missingEmbedding
    case invalidScoresCount(Int)
    case invalidEmbeddingCount(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidWindowSampleCount(let count):
            "YAMNet requires exactly 15360 samples, received \(count)"
        case .modelCompilationFailed(let message):
            "Could not compile YAMNet Core ML model: \(message)"
        case .modelLoadFailed(let message):
            "Could not load YAMNet Core ML model: \(message)"
        case .predictionFailed(let message):
            "YAMNet prediction failed: \(message)"
        case .missingScores:
            "YAMNet Core ML output does not contain scores"
        case .missingEmbedding:
            "YAMNet Core ML output does not contain an embedding"
        case .invalidScoresCount(let count):
            "YAMNet scores must contain 521 AudioSet classes, received \(count)"
        case .invalidEmbeddingCount(let count):
            "YAMNet embedding must contain 1024 values, received \(count)"
        }
    }
}

struct YAMNetPrediction: Equatable, Sendable {
    let score: Score
    let topClassIndex: Int
}

public actor YAMNetClassifier {
    public static let sampleRate = 16_000
    public static let windowSampleCount = 15_360
    public static let hopSampleCount = 7_680

    private static let classCount = 521
    private static let embeddingCount = 1_024

    private let model: MLModel
    private let routeProjection: YAMNetRouteProjection

    public init(modelURL: URL, computeUnits: MLComputeUnits = .all) throws {
        routeProjection = try .production()
        let compiledURL: URL
        if modelURL.pathExtension == "mlmodelc" {
            compiledURL = modelURL
        } else {
            do {
                compiledURL = try MLModel.compileModel(at: modelURL)
            } catch {
                throw YAMNetClassifierError.modelCompilationFailed(error.localizedDescription)
            }
        }

        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        do {
            model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        } catch {
            throw YAMNetClassifierError.modelLoadFailed(error.localizedDescription)
        }
    }

    public func classify(samples: [Float]) throws -> Score {
        try predict(samples: samples).score
    }

    func predict(samples: [Float]) throws -> YAMNetPrediction {
        guard samples.count == Self.windowSampleCount else {
            throw YAMNetClassifierError.invalidWindowSampleCount(samples.count)
        }

        let waveform: MLMultiArray
        do {
            waveform = try MLMultiArray(
                shape: [NSNumber(value: Self.windowSampleCount)],
                dataType: .float32
            )
        } catch {
            throw YAMNetClassifierError.predictionFailed(error.localizedDescription)
        }
        let pointer = waveform.dataPointer.bindMemory(
            to: Float.self,
            capacity: Self.windowSampleCount
        )
        samples.withUnsafeBufferPointer { source in
            pointer.update(from: source.baseAddress!, count: source.count)
        }

        let features: MLFeatureProvider
        do {
            let input = try MLDictionaryFeatureProvider(dictionary: ["waveform": waveform])
            features = try model.prediction(from: input)
        } catch {
            throw YAMNetClassifierError.predictionFailed(error.localizedDescription)
        }
        guard let scores = features.featureValue(for: "scores")?.multiArrayValue else {
            throw YAMNetClassifierError.missingScores
        }
        guard scores.count == Self.classCount else {
            throw YAMNetClassifierError.invalidScoresCount(scores.count)
        }
        guard let embedding = features.featureValue(for: "embedding")?.multiArrayValue else {
            throw YAMNetClassifierError.missingEmbedding
        }
        guard embedding.count == Self.embeddingCount else {
            throw YAMNetClassifierError.invalidEmbeddingCount(embedding.count)
        }

        var topClassIndex = 0
        var topScore = scores[0].doubleValue
        for index in 1..<Self.classCount {
            let score = scores[index].doubleValue
            if score > topScore {
                topScore = score
                topClassIndex = index
            }
        }
        let routeValues = (0..<Self.classCount).map { scores[$0].doubleValue }
        let embeddingValues = (0..<Self.embeddingCount).map { embedding[$0].doubleValue }
        return YAMNetPrediction(
            score: try routeProjection.project(
                embedding: embeddingValues,
                scores: routeValues
            ),
            topClassIndex: topClassIndex
        )
    }
}
