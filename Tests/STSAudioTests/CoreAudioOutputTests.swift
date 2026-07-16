@testable import STSAudio
import Testing

@Suite struct CoreAudioOutputTests {
    @Test func constructsTheCoreAudioGraphWithoutStartingTheDevice() async throws {
        let output = try CoreAudioOutput()
        await output.setPlayerGain(PlayerGain(iinaVolume: 72, muted: false))

        #expect(await output.sampleCursor().sampleRate == 48_000)
    }

    @Test func sampleCursorFreezesWhilePaused() {
        var cursor = AudioSampleCursor(sampleRate: 48_000)

        cursor.advance(frameCount: 4_800)
        #expect(cursor.framePosition == 4_800)
        #expect(abs(cursor.seconds - 0.1) < 0.000_001)

        cursor.setPaused(true)
        cursor.advance(frameCount: 4_800)
        #expect(cursor.framePosition == 4_800)

        cursor.setPaused(false)
        cursor.advance(frameCount: 4_800)
        #expect(cursor.framePosition == 9_600)
    }

    @Test func sampleCursorSynchronizesMonotonicallyAndFreezesWhilePaused() {
        var cursor = AudioSampleCursor(sampleRate: 48_000)

        cursor.synchronize(framePosition: 4_800)
        cursor.synchronize(framePosition: 2_400)
        #expect(cursor.framePosition == 4_800)

        cursor.setPaused(true)
        cursor.synchronize(framePosition: 9_600)
        #expect(cursor.framePosition == 4_800)

        cursor.setPaused(false)
        cursor.synchronize(framePosition: 9_600)
        #expect(cursor.framePosition == 9_600)
    }

    @Test func freezeCapturesThePausePositionBeforeRejectingFurtherProgress() {
        var cursor = AudioSampleCursor(sampleRate: 48_000)

        cursor.freeze(framePosition: 4_800)
        cursor.synchronize(framePosition: 9_600)

        #expect(cursor.isPaused)
        #expect(cursor.framePosition == 4_800)
    }

    @Test func newGenerationResetsTheSampleCursor() {
        var cursor = AudioSampleCursor(sampleRate: 48_000)
        cursor.advance(frameCount: 1_000)

        cursor.reset(generationID: UInt64.max)

        #expect(cursor.generationID == UInt64.max)
        #expect(cursor.framePosition == 0)
    }
}
