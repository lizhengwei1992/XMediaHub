import AVFoundation
import XCTest
@testable import XMediaHub

/// Opt-in, read-only NAS acceptance of the three real clone demos. Muted
/// playback verifies media handling, not perceived speaker identity or quality.
final class VoiceCloneDemoPlaybackIntegrationTests: XCTestCase {
    @MainActor func testThreePublishedCloneDemosDecodePlayPauseAndUnload() async throws {
        guard let path = ProcessInfo.processInfo.environment["XMH_VOICE_CLONE_MANIFEST"] else {
            throw XCTSkip("Set XMH_VOICE_CLONE_MANIFEST to the voice batch containing cloneDemoManifestRelativePath")
        }
        let batch = try await Task.detached {
            try VoiceCloningStore.read(.init(manifestPath: path, sourceRoot: "/"))
        }.value
        let demos = try XCTUnwrap(batch.cloneDemos).demos
        XCTAssertEqual(demos.count, 3)
        XCTAssertEqual(Set(demos.map(\.personID)).count, 3)
        let player = VoiceCloningAudioPlayer()
        player.player.isMuted = true
        defer { player.stop() }
        for demo in demos {
            let decodedDuration = try await Task.detached { try Self.decode(demo, batch: batch) }.value
            XCTAssertEqual(decodedDuration, demo.durationSeconds, accuracy: 0.05)
            await player.toggleDemo(demo, batch: batch)
            XCTAssertNil(player.error)
            XCTAssertEqual(player.sampleID, "demo:" + demo.id)
            let ready = try await until { player.player.currentItem?.status == .readyToPlay && player.elapsed > 0.2 }
            XCTAssertTrue(ready)
            XCTAssertEqual(player.duration, demo.durationSeconds, accuracy: 0.05)
            await player.toggleDemo(demo, batch: batch)
            XCTAssertFalse(player.playing)
            XCTAssertEqual(player.player.rate, 0)
            let paused = player.player.currentTime().seconds
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(player.player.currentTime().seconds, paused, accuracy: 0.03)
            await player.toggleDemo(demo, batch: batch)
            let resumed = try await until { player.player.currentTime().seconds > paused + 0.2 }
            XCTAssertTrue(resumed)
            XCTAssertTrue(player.player.isMuted)
            player.stop()
            XCTAssertNil(player.player.currentItem)
            XCTAssertNil(player.sampleID)
            print("VOICE_CLONE_NAS_AVKIT demo=\(demo.id) duration=\(decodedDuration) muted=true human_listening=false")
        }
    }

    private static func decode(_ demo: VoiceCloneDemoManifest.Demo, batch: VoiceCloningBatch) throws -> Double {
        let file = try AVAudioFile(forReading: VoiceCloningPaths.demoAudio(demo, batch: batch), commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw VoiceCloningError.missingSample
        }
        var frames: Int64 = 0
        var peak: Float = 0
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { throw VoiceCloningError.missingSample }
            frames += Int64(buffer.frameLength)
            for channel in 0..<Int(buffer.format.channelCount) {
                for index in 0..<Int(buffer.frameLength) {
                    let value = channels[channel][index]
                    guard value.isFinite else { throw VoiceCloningError.missingSample }
                    peak = max(peak, abs(value))
                }
            }
        }
        guard frames == file.length, peak > 0, file.processingFormat.sampleRate > 0 else { throw VoiceCloningError.missingSample }
        return Double(frames) / file.processingFormat.sampleRate
    }

    @MainActor private func until(_ predicate: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            if predicate() { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }
}
