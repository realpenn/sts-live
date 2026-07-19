import Foundation
import STSAudio
@testable import STSTranslation
import Testing

@Suite struct SystemVoiceRendererTests {
    @Test func fixedVoiceIdentifierMapsToStableCacheMode() {
        #expect(!SystemVoiceRenderer.stableVoiceIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(SystemVoiceRenderer.cacheVoiceMode == .stableSystem(
            identifier: SystemVoiceRenderer.stableVoiceIdentifier
        ))
    }

    @Test func rendersGeminiChineseOutputThroughRealResamplerToMixerFormat() async throws {
        let backend = RecordingSpeechBackend()
        let renderer = SystemVoiceRenderer(backend: backend)

        let output = try await renderer.render(
            outputTranscription: .final("你好，世界")
        )

        #expect(await backend.requests == [SpeechSynthesisRequest(
            text: "你好，世界",
            voiceIdentifier: SystemVoiceRenderer.stableVoiceIdentifier
        )])
        #expect(output.sampleRate == 48_000)
        #expect(output.channelCount == 2)
        #expect(output.frameCount == 4_800)
        #expect(output.samples.count.isMultiple(of: 2))
        #expect(output.samples.allSatisfy { $0.isFinite })
        #expect(output.peak > 0.01)
        #expect(stride(from: 0, to: output.samples.count, by: 2).allSatisfy {
            output.samples[$0] == output.samples[$0 + 1]
        })
    }

    @Test(arguments: [
        TranscriptionState.unavailable,
        .partial(""),
        .final("only latin"),
    ])
    func invalidOutputTranscriptIsRejectedBeforeSynthesis(
        transcription: TranscriptionState
    ) async {
        let backend = RecordingSpeechBackend()
        let renderer = SystemVoiceRenderer(backend: backend)

        await #expect(throws: SystemVoiceRendererError.validChineseTranscriptRequired) {
            try await renderer.render(outputTranscription: transcription)
        }
        #expect(await backend.requests.isEmpty)
    }
}

private actor RecordingSpeechBackend: SystemSpeechSynthesisBackend {
    private(set) var requests = [SpeechSynthesisRequest]()

    func synthesize(_ request: SpeechSynthesisRequest) async throws -> AudioSamples {
        requests.append(request)
        let frameCount = 2_400
        return try AudioSamples(
            samples: (0..<frameCount).map {
                Float(sin(2 * .pi * 440 * Double($0) / 24_000)) * 0.25
            },
            sampleRate: 24_000,
            channelCount: 1
        )
    }
}
