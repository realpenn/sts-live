import STSModels
import Testing

@Suite struct VADPostProcessorTests {
    @Test func generationIdentifierUsesFullWireRange() {
        var processor = VADPostProcessor(frameSeconds: 0.032)
        for index in 0..<3 {
            _ = processor.consume(
                probability: 0.8,
                frameIndex: index,
                generationID: UInt64.max
            )
        }

        #expect(processor.flush(generationID: UInt64.max).first?.generationID == UInt64.max)
    }

    @Test func activatesAfterThreeFramesAndEndsAfterEight() {
        var processor = VADPostProcessor(frameSeconds: 0.032)
        let probabilities = [0.61, 0.62, 0.63] + Array(repeating: 0.34, count: 8)

        let segments = probabilities.enumerated().flatMap {
            processor.consume(
                probability: $0.element,
                frameIndex: $0.offset,
                generationID: 2
            )
        }

        #expect(segments.count == 1)
        #expect(segments.first?.generationID == 2)
        #expect(abs((segments.first?.start ?? -1) - 0) < 0.000_001)
        #expect(abs((segments.first?.end ?? -1) - 0.216) < 0.000_001)
    }

    @Test func twoHighFramesDoNotActivateSpeech() {
        var processor = VADPostProcessor(frameSeconds: 0.032)

        let segments = [0.8, 0.9].enumerated().flatMap {
            processor.consume(
                probability: $0.element,
                frameIndex: $0.offset,
                generationID: 1
            )
        } + processor.flush(generationID: 1)

        #expect(segments.isEmpty)
    }

    @Test func sevenLowFramesDoNotEndActiveSpeech() {
        var processor = VADPostProcessor(frameSeconds: 0.032)
        let probabilities = [0.7, 0.7, 0.7] + Array(repeating: 0.2, count: 7)

        let segments = probabilities.enumerated().flatMap {
            processor.consume(
                probability: $0.element,
                frameIndex: $0.offset,
                generationID: 4
            )
        }

        #expect(segments.isEmpty)
        #expect(processor.flush(generationID: 4).count == 1)
    }

    @Test func flushPadsAnActiveSegmentAtEndOfStream() {
        var processor = VADPostProcessor(frameSeconds: 0.032)
        for index in 0..<4 {
            _ = processor.consume(probability: 0.8, frameIndex: index, generationID: 5)
        }

        let segment = processor.flush(generationID: 5).first

        #expect(segment?.start == 0)
        #expect(abs((segment?.end ?? 0) - 0.248) < 0.000_001)
    }

    @Test func mergesPaddedSegmentsAcrossTheWrittenGap() {
        let segments = [
            SpeechSegment(start: 1.0, end: 1.5, generationID: 8),
            SpeechSegment(start: 1.67, end: 2.0, generationID: 8),
            SpeechSegment(start: 2.19, end: 2.4, generationID: 8),
        ]

        let merged = VADPostProcessor.merge(segments, maximumGapSeconds: 0.180)

        #expect(merged.count == 2)
        #expect(merged[0] == SpeechSegment(start: 1.0, end: 2.0, generationID: 8))
        #expect(merged[1] == segments[2])
    }

    @Test func generationChangeDropsUnfinishedSpeech() {
        var processor = VADPostProcessor(frameSeconds: 0.032)
        for index in 0..<3 {
            _ = processor.consume(probability: 0.8, frameIndex: index, generationID: 11)
        }

        var output: [SpeechSegment] = []
        for index in 0..<11 {
            let probability = index < 3 ? 0.8 : 0.2
            output += processor.consume(
                probability: probability,
                frameIndex: index,
                generationID: 12
            )
        }

        #expect(output.count == 1)
        #expect(output.first?.generationID == 12)
    }
}
