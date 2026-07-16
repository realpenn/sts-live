import Foundation
import STSMedia
import Testing

@Suite("MediaProbe")
struct MediaProbeTests {
    @Test func readsLanguageMetadataAndStreamIndexes() async throws {
        let result = try await MediaProbe().probe(file: mediaFixture("two-track.mkv"))

        #expect(result.audioTracks.count == 2)
        #expect(result.audioTracks.map(\.index) == [0, 1])
        #expect(result.audioTracks.map(\.language) == ["jpn", "eng"])
        #expect(result.audioTracks.allSatisfy { $0.sampleRate == 48_000 })
        #expect(result.duration >= 14.9)
    }

    @Test func rejectsMissingLocalFileWithStableError() async {
        await #expect(throws: MediaError.fileNotFound) {
            try await MediaProbe().probe(file: URL(fileURLWithPath: "/definitely/missing/sts-live.mkv"))
        }
    }
}

func mediaFixture(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Fixtures/media/\(name)")
}
