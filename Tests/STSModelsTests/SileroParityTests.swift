import Foundation
import STSModels
import Testing

@Suite struct SileroParityTests {
    @Test func matchesPythonReferenceOnSixWrittenFixtures() async throws {
        let repository = repositoryRoot()
        let referenceURL = repository.appending(path: ".artifacts/vad-reference.json")
        guard FileManager.default.fileExists(atPath: referenceURL.path) else { return }
        let reference = try JSONDecoder().decode(
            VADReference.self,
            from: Data(contentsOf: referenceURL)
        )
        let modelPath = repository.appending(path: reference.model.path).path
        guard FileManager.default.fileExists(atPath: modelPath) else { return }

        var totalAudioSeconds = 0.0
        var totalInferenceSeconds = 0.0
        var referenceSpeechSeconds = 0.0
        var recoveredSpeechSeconds = 0.0
        var startErrors: [Double] = []
        var endErrors: [Double] = []
        var maximumFrameError = 0

        for (caseIndex, fixture) in reference.cases.enumerated() {
            let generationID = UInt64(caseIndex)
            let samples = try decodeMono16k(repository.appending(path: fixture.source))
            #expect(samples.count == fixture.sampleCount)
            #expect(samples.count / 512 == fixture.frameCount)
            let vad = try SileroVAD(modelPath: modelPath)
            var processor = VADPostProcessor(frameSeconds: SileroVAD.frameSeconds)
            var segments: [SpeechSegment] = []
            var maximumProbabilityError = 0.0

            for frameIndex in 0..<fixture.frameCount {
                let frame = Array(samples[(frameIndex * 512)..<((frameIndex + 1) * 512)])
                let started = ContinuousClock.now
                let probability = try await vad.speechProbability(
                    samples: frame,
                    frameIndex: frameIndex,
                    generationID: generationID
                )
                totalInferenceSeconds += started.duration(to: .now).seconds
                maximumProbabilityError = max(
                    maximumProbabilityError,
                    abs(Double(probability) - fixture.probabilities[frameIndex])
                )
                segments += processor.consume(
                    probability: Double(probability),
                    frameIndex: frameIndex,
                    generationID: generationID
                )
            }
            segments += processor.flush(generationID: generationID)
            segments = VADPostProcessor.merge(segments)
            #expect(maximumProbabilityError <= 0.000_1)

            let expected = fixture.segments.map {
                SpeechSegment(start: $0.start, end: $0.end, generationID: generationID)
            }
            if segments.count != expected.count {
                maximumFrameError = .max
            }
            for (actual, reference) in zip(segments, expected) {
                let startError = abs(actual.start - reference.start)
                let endError = abs(actual.end - reference.end)
                startErrors.append(startError)
                endErrors.append(endError)
                maximumFrameError = max(
                    maximumFrameError,
                    Int(ceil(max(startError, endError) / SileroVAD.frameSeconds))
                )
            }
            for referenceSegment in expected {
                referenceSpeechSeconds += referenceSegment.end - referenceSegment.start
                for actualSegment in segments {
                    recoveredSpeechSeconds += max(
                        0,
                        min(referenceSegment.end, actualSegment.end)
                            - max(referenceSegment.start, actualSegment.start)
                    )
                }
            }
            totalAudioSeconds += Double(fixture.frameCount) * SileroVAD.frameSeconds
        }

        let qualification = SileroParityQualification(
            recall: referenceSpeechSeconds > 0
                ? recoveredSpeechSeconds / referenceSpeechSeconds
                : 0,
            p90StartErrorSeconds: percentile90(startErrors),
            p90EndErrorSeconds: percentile90(endErrors),
            realtimeFactor: totalInferenceSeconds / totalAudioSeconds,
            maximumFrameError: maximumFrameError
        )
        #expect(qualification.accepted, "Silero parity metrics: \(qualification)")
    }

    @Test func rejectsFramesThatAreNotExactly512Samples() async throws {
        let modelPath = ".artifacts/models/silero-vad-v6/silero_vad.onnx"
        guard FileManager.default.fileExists(atPath: modelPath) else { return }
        let vad = try SileroVAD(modelPath: modelPath)

        await #expect(throws: SileroVADError.self) {
            try await vad.consume(
                samples: Array(repeating: 0, count: 511),
                frameIndex: 0,
                generationID: 1
            )
        }
    }

    @Test func missingModelFailsSessionCreation() {
        #expect(throws: SileroVADError.self) {
            _ = try SileroVAD(modelPath: "/definitely/missing/silero_vad.onnx")
        }
    }

    @Test func resetRestoresRecurrentStateAndContext() async throws {
        let modelPath = ".artifacts/models/silero-vad-v6/silero_vad.onnx"
        guard FileManager.default.fileExists(atPath: modelPath) else { return }
        let vad = try SileroVAD(modelPath: modelPath)
        let frame = Array(repeating: Float.zero, count: 512)

        let first = try await vad.speechProbability(
            samples: frame,
            frameIndex: 0,
            generationID: 4
        )
        _ = try await vad.speechProbability(
            samples: frame,
            frameIndex: 1,
            generationID: 4
        )
        await vad.reset(generationID: 5)
        let afterReset = try await vad.speechProbability(
            samples: frame,
            frameIndex: 0,
            generationID: 5
        )

        #expect(abs(first - afterReset) < 0.000_001)
    }

    @Test func nonMonotonicFrameIndexResetsAfterSeek() async throws {
        let modelPath = ".artifacts/models/silero-vad-v6/silero_vad.onnx"
        guard FileManager.default.fileExists(atPath: modelPath) else { return }
        let vad = try SileroVAD(modelPath: modelPath)
        let frame = Array(repeating: Float.zero, count: 512)

        let first = try await vad.speechProbability(
            samples: frame,
            frameIndex: 0,
            generationID: 7
        )
        _ = try await vad.speechProbability(
            samples: frame,
            frameIndex: 1,
            generationID: 7
        )
        let afterSeek = try await vad.speechProbability(
            samples: frame,
            frameIndex: 0,
            generationID: 7
        )

        #expect(abs(first - afterSeek) < 0.000_001)
    }

    @Test func acceptsMetricsAtTheWrittenParityBoundary() {
        let qualification = SileroParityQualification(
            recall: 0.97,
            p90StartErrorSeconds: 0.160,
            p90EndErrorSeconds: 0.320,
            realtimeFactor: 0.05,
            maximumFrameError: 1
        )

        #expect(qualification.accepted)
    }

    @Test(arguments: [
        SileroParityQualification(
            recall: 0.969,
            p90StartErrorSeconds: 0.160,
            p90EndErrorSeconds: 0.320,
            realtimeFactor: 0.05,
            maximumFrameError: 1
        ),
        SileroParityQualification(
            recall: 0.97,
            p90StartErrorSeconds: 0.161,
            p90EndErrorSeconds: 0.320,
            realtimeFactor: 0.05,
            maximumFrameError: 1
        ),
        SileroParityQualification(
            recall: 0.97,
            p90StartErrorSeconds: 0.160,
            p90EndErrorSeconds: 0.321,
            realtimeFactor: 0.05,
            maximumFrameError: 1
        ),
        SileroParityQualification(
            recall: 0.97,
            p90StartErrorSeconds: 0.160,
            p90EndErrorSeconds: 0.320,
            realtimeFactor: 0.051,
            maximumFrameError: 1
        ),
        SileroParityQualification(
            recall: 0.97,
            p90StartErrorSeconds: 0.160,
            p90EndErrorSeconds: 0.320,
            realtimeFactor: 0.05,
            maximumFrameError: 2
        ),
    ]) func rejectsAnyMissedParityBoundary(qualification: SileroParityQualification) {
        #expect(!qualification.accepted)
    }
}

private struct VADReference: Decodable {
    let model: Model
    let cases: [Fixture]

    struct Model: Decodable {
        let path: String
    }

    struct Fixture: Decodable {
        let source: String
        let sampleCount: Int
        let frameCount: Int
        let probabilities: [Double]
        let segments: [Segment]

        enum CodingKeys: String, CodingKey {
            case source, probabilities, segments
            case sampleCount = "sample_count"
            case frameCount = "frame_count"
        }
    }

    struct Segment: Decodable {
        let start: Double
        let end: Double
    }
}

private enum VADParityTestError: Error {
    case ffmpegUnavailable
    case decodeFailed(String)
    case invalidPCM
}

private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func decodeMono16k(_ input: URL) throws -> [Float] {
    let candidates = [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg",
    ]
    guard let executable = candidates.first(where: FileManager.default.isExecutableFile) else {
        throw VADParityTestError.ffmpegUnavailable
    }
    let process = Process()
    let standardOutput = Pipe()
    let standardError = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = [
        "-hide_banner", "-loglevel", "error", "-nostdin",
        "-i", input.path,
        "-vn", "-sn", "-dn",
        "-f", "f32le", "-acodec", "pcm_f32le",
        "-ar", "16000", "-ac", "1", "pipe:1",
    ]
    process.standardOutput = standardOutput
    process.standardError = standardError
    try process.run()
    let data = standardOutput.fileHandleForReading.readDataToEndOfFile()
    let error = standardError.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw VADParityTestError.decodeFailed(
            String(data: error, encoding: .utf8) ?? "unknown FFmpeg error"
        )
    }
    guard data.count.isMultiple(of: MemoryLayout<Float>.size) else {
        throw VADParityTestError.invalidPCM
    }
    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

private func percentile90(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return .infinity }
    let sorted = values.sorted()
    let index = max(0, Int(ceil(Double(sorted.count) * 0.90)) - 1)
    return sorted[index]
}

private extension Duration {
    var seconds: Double {
        let components = self.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
