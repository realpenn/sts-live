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

        let firstResult = scheduler.schedule(.init(duration: 2.2, generationID: 7))
        let secondResult = scheduler.schedule(.init(duration: 1, generationID: 7))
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

        let result = scheduler.schedule(.init(duration: 3, generationID: 7))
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
        let currentResult = scheduler.schedule(.init(duration: 2, generationID: 7))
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

        let overlongResult = scheduler.schedule(.init(duration: 3, generationID: 7))
        let carriedResult = scheduler.schedule(.init(duration: 2, generationID: 7))
        let overlong = try #require(overlongResult)
        let carried = try #require(carriedResult)
        #expect(carried.start == overlong.end)
        #expect(carried.start >= overlong.end)
        #expect(scheduler.carriedDelaySeconds > 0)

        let realignedResult = scheduler.schedule(.init(duration: 2, generationID: 7))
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
}
