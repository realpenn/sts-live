import Foundation
@testable import STSTranslation
import Testing

@Suite struct InputReplayLedgerTests {
    @Test func checkpointStopsBeforePendingGapAndReplayUsesSubmissionOrder() throws {
        var ledger = InputReplayLedger(maximumBytes: 32_000, maximumCommands: 8)
        let firstReservation = ledger.reserve(.audio(.silence(
            mediaRange: 0.0..<0.1, segmentID: 1, generationID: 7
        )))
        let first = try #require(firstReservation)
        let secondReservation = ledger.reserve(.audio(.silence(
            mediaRange: 0.1..<0.2, segmentID: 2, generationID: 7
        )))
        let second = try #require(secondReservation)
        ledger.finish(second, succeeded: true)
        #expect(ledger.checkpoint == 0)
        ledger.finish(first, succeeded: true)
        #expect(ledger.checkpoint == 2)
        #expect(ledger.successfulCommands(after: 0).map(\.sequence) == [1, 2])
    }

    @Test func failedCommandsAreFinalizedButNeverReplayed() throws {
        var ledger = InputReplayLedger(maximumBytes: 32_000, maximumCommands: 8)
        let failedReservation = ledger.reserve(.endStream)
        let failed = try #require(failedReservation)
        ledger.finish(failed, succeeded: false)
        #expect(ledger.checkpoint == 1)
        #expect(ledger.successfulCommands(after: 0).isEmpty)
    }

    @Test func capacityRejectsBeforeSendAndPruneReleasesIt() throws {
        var ledger = InputReplayLedger(maximumBytes: 3_200, maximumCommands: 2)
        let firstReservation = ledger.reserve(.audio(.silence(
            mediaRange: 0.0..<0.1, segmentID: 1, generationID: 9
        )))
        let first = try #require(firstReservation)
        let rejectedReservation = ledger.reserve(.audio(.silence(
            mediaRange: 0.1..<0.2, segmentID: 2, generationID: 9
        )))
        #expect(rejectedReservation == nil)
        ledger.finish(first, succeeded: true)
        ledger.prune(through: ledger.checkpoint)
        let endStreamReservation = ledger.reserve(.endStream)
        #expect(endStreamReservation != nil)
    }
}
