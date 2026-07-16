import STSCore
import Testing

@Suite("TimelineSchedulerTests")
struct TimelineSchedulerTests {
    @Test func schedulesTranslatedAudioAgainstSegmentsInFIFOOrder() throws {
        var scheduler = TimelineScheduler(initialGenerationID: 7)
        let enqueuedFirst = scheduler.enqueue(.init(start: 10, end: 12, generationID: 7))
        let enqueuedSecond = scheduler.enqueue(.init(start: 20, end: 21, generationID: 7))
        #expect(enqueuedFirst)
        #expect(enqueuedSecond)

        let firstResult = scheduledAudio(scheduler.schedule(.init(duration: 2.2, generationID: 7)))
        let secondResult = scheduledAudio(scheduler.schedule(.init(duration: 1, generationID: 7)))
        let first = try #require(firstResult)
        let second = try #require(secondResult)

        #expect(first.start == 10)
        #expect(first.rate == 1.1)
        #expect(abs(first.end - 12) < 0.000_001)
        #expect(second.start == 20)
    }

    @Test func overlongTranslationExtendsWithoutTruncation() throws {
        var scheduler = TimelineScheduler(initialGenerationID: 7)
        let enqueued = scheduler.enqueue(.init(start: 10, end: 12, generationID: 7))
        #expect(enqueued)

        let result = scheduledAudio(scheduler.schedule(.init(duration: 3, generationID: 7)))
        let scheduled = try #require(result)

        #expect(scheduled.rate == 1.15)
        #expect(scheduled.end > 12)
        #expect(abs((scheduled.end - scheduled.start) * scheduled.rate - 3) < 0.000_001)
    }

    @Test func lateGenerationIsRejectedWithoutConsumingSegment() throws {
        var scheduler = TimelineScheduler(initialGenerationID: 7)
        let enqueued = scheduler.enqueue(.init(start: 10, end: 12, generationID: 7))
        #expect(enqueued)

        let late = scheduler.schedule(.init(duration: 2, generationID: 6))
        let currentResult = scheduledAudio(scheduler.schedule(.init(duration: 2, generationID: 7)))
        #expect(late == nil)
        let current = try #require(currentResult)
        #expect(current.start == 10)
    }

    @Test func advancingGenerationDropsPendingSegments() {
        var scheduler = TimelineScheduler(initialGenerationID: 7)
        let enqueued = scheduler.enqueue(.init(start: 10, end: 12, generationID: 7))
        #expect(enqueued)

        scheduler.advanceGeneration(to: 8)

        let acceptedOldSegment = scheduler.enqueue(.init(start: 20, end: 22, generationID: 7))
        let acceptedOldAudio = scheduler.schedule(.init(duration: 2, generationID: 7))
        #expect(scheduler.pendingSegmentCount == 0)
        #expect(!acceptedOldSegment)
        #expect(acceptedOldAudio == nil)
    }

    @Test func overlongAudioNeverOverlapsAndRealignsAtTheNextSafeGap() throws {
        var scheduler = TimelineScheduler(initialGenerationID: 7)
        let firstAccepted = scheduler.enqueue(.init(start: 10, end: 12, generationID: 7))
        let secondAccepted = scheduler.enqueue(.init(start: 12.3, end: 14.3, generationID: 7))
        let thirdAccepted = scheduler.enqueue(.init(start: 20, end: 22, generationID: 7))
        #expect(firstAccepted)
        #expect(secondAccepted)
        #expect(thirdAccepted)

        let overlongResult = scheduledAudio(scheduler.schedule(.init(duration: 3, generationID: 7)))
        let carriedResult = scheduledAudio(scheduler.schedule(.init(duration: 2, generationID: 7)))
        let overlong = try #require(overlongResult)
        let carried = try #require(carriedResult)
        #expect(carried.start == overlong.end)
        #expect(carried.start >= overlong.end)
        #expect(scheduler.carriedDelaySeconds > 0)

        let realignedResult = scheduledAudio(scheduler.schedule(.init(duration: 2, generationID: 7)))
        let realigned = try #require(realignedResult)
        #expect(realigned.start == 20)
        #expect(realigned.end == 22)
        #expect(scheduler.carriedDelaySeconds == 0)
    }

    @Test func rejectsOverlappingOrOutOfOrderSourceSegments() {
        var scheduler = TimelineScheduler(initialGenerationID: 7)
        let accepted = scheduler.enqueue(.init(start: 10, end: 12, generationID: 7))
        let overlapping = scheduler.enqueue(.init(start: 11.9, end: 13, generationID: 7))
        let outOfOrder = scheduler.enqueue(.init(start: 9, end: 10, generationID: 7))
        #expect(accepted)
        #expect(!overlapping)
        #expect(!outOfOrder)
        #expect(scheduler.pendingSegmentCount == 1)
    }

    @Test func denseDialogueRequestsResynchronizationBeforeDelayExceedsLimit() throws {
        var scheduler = TimelineScheduler(
            initialGenerationID: 7,
            maximumCarrySeconds: 0.5
        )
        for index in 0..<10 {
            let start = 10 + Double(index) * 2.1
            let accepted = scheduler.enqueue(.init(
                start: start,
                end: start + 2,
                generationID: 7
            ))
            #expect(accepted)
        }

        var scheduledCount = 0
        var correction: Double?
        while correction == nil {
            let result = scheduler.schedule(.init(
                duration: 2.5,
                generationID: 7
            ))
            let decision = try #require(result)
            switch decision {
            case let .scheduled(audio):
                let nominalStart = 10 + Double(scheduledCount) * 2.1
                #expect(audio.start - nominalStart <= 0.5)
                scheduledCount += 1
            case let .resynchronize(requiredStartCorrection, generationID):
                #expect(generationID == 7)
                correction = requiredStartCorrection
            }
        }

        #expect(try #require(correction) > 0.5)
        #expect(scheduledCount < 10)
    }

    private func scheduledAudio(
        _ decision: TimelineScheduleDecision?
    ) -> ScheduledAudio? {
        guard case let .scheduled(audio) = decision else { return nil }
        return audio
    }
}
