import AVFoundation
import XCTest
@testable import XMediaHub

/// Opt-in acceptance of three candidate groups through the production audition
/// player. No visible windows, audible playback, media or database writes.
/// This is not a speaker identity check, visible UI review or human listening.
final class VoiceSeedPlaybackIntegrationTests: XCTestCase {
    @MainActor
    func testPublishedVoiceCandidatesDecodePlayAndUnload() async throws {
        guard let path = ProcessInfo.processInfo.environment["XMH_VOICE_MANIFEST"], !path.isEmpty else {
            throw XCTSkip("Set XMH_VOICE_MANIFEST to a published voice-seeds manifest for read-only NAS playback acceptance")
        }
        let fixtures = try await Task.detached(priority: .utility) { try Self.readFixtures(path) }.value
        XCTAssertEqual(fixtures.count, 3)
        let audition = VoiceCloningAudioPlayer()
        audition.player.isMuted = true
        defer { audition.stop() }
        for fixture in fixtures {
            let decoded = try await Task.detached(priority: .utility) { try Self.decode(fixture) }.value
            XCTAssertGreaterThan(decoded.frames, 0)
            XCTAssertGreaterThan(decoded.peak, 0, "Candidate must contain non-silent PCM")
            XCTAssertEqual(decoded.duration, fixture.sample.seconds, accuracy: 0.025)
            try await verifyPlayback(fixture, audition: audition)
            print("VOICE_NAS_AVKIT sample=\(fixture.sample.id) decoded_frames=\(decoded.frames) duration_seconds=\(decoded.duration) audio_muted=true visible_window_verified=false human_listening=false")
        }
    }

    private struct Fixture: Sendable {
        let sample: VoiceCloningManifest.Sample
        let batch: VoiceCloningBatch
        let url: URL
    }
    private struct Decoded: Sendable { let frames: Int64; let duration: Double; let peak: Float }

    private static func readFixtures(_ path: String) throws -> [Fixture] {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw failure("Manifest path must be absolute") }
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard metadata.isRegularFile == true, let bytes = metadata.fileSize, bytes > 0, bytes <= 16 * 1024 * 1024 else {
            throw failure("Manifest must be a bounded regular JSON file")
        }
        let manifest = try JSONDecoder().decode(VoiceCloningManifest.self, from: Data(contentsOf: url))
        try manifest.validate()
        guard manifest.groups.count >= 3 else { throw failure("Need at least three candidate groups") }
        // This test opens audio artifacts only. Source interval PCM validation
        // is in verify-voice-seeds.py, which requires an explicit source root.
        let configuration = VoiceCloningConfiguration(manifestPath: url.path, sourceRoot: "/")
        let batch = VoiceCloningBatch(manifest: manifest, configuration: configuration)
        return try manifest.groups.prefix(3).map { group in
            guard let sampleID = group.sampleIDs.first,
                  let sample = manifest.samples.first(where: { $0.id == sampleID }) else { throw failure("Missing candidate sample") }
            return Fixture(sample: sample, batch: batch, url: try VoiceCloningPaths.audio(sample, batch: batch))
        }
    }

    private static func decode(_ fixture: Fixture) throws -> Decoded {
        let file = try AVAudioFile(forReading: fixture.url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { throw failure("Cannot allocate audio decode buffer") }
        var frames: Int64 = 0
        var peak: Float = 0
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { throw failure("Audio decoder stopped before end") }
            frames += Int64(buffer.frameLength)
            for channel in 0..<Int(buffer.format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let value = channels[channel][frame]
                    guard value.isFinite else { throw failure("Decoded non-finite audio") }
                    peak = max(peak, abs(value))
                }
            }
        }
        guard frames == file.length, file.processingFormat.sampleRate > 0 else { throw failure("Incomplete audio decode") }
        return Decoded(frames: frames, duration: Double(frames) / file.processingFormat.sampleRate, peak: peak)
    }

    @MainActor
    private func verifyPlayback(_ fixture: Fixture, audition: VoiceCloningAudioPlayer) async throws {
        await audition.toggle(fixture.sample, batch: fixture.batch)
        XCTAssertNil(audition.error)
        let ready = try await until(timeout: 20) { audition.player.currentItem?.status == .readyToPlay }
        XCTAssertTrue(ready, "Production audition player must load candidate from NAS")
        XCTAssertEqual(audition.sampleID, fixture.sample.id)
        XCTAssertTrue(audition.player.isMuted)
        XCTAssertEqual(audition.duration, fixture.sample.seconds, accuracy: 0.025)
        let initialTime = audition.player.currentTime().seconds
        let advanced = try await until { audition.player.currentTime().seconds >= initialTime + 0.2 && audition.elapsed > 0.1 }
        XCTAssertTrue(advanced, "Actual player clock and displayed progress must advance")
        await audition.toggle(fixture.sample, batch: fixture.batch)
        XCTAssertFalse(audition.playing)
        XCTAssertEqual(audition.player.rate, 0)
        let pausedTime = audition.player.currentTime().seconds
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(audition.player.currentTime().seconds, pausedTime, accuracy: 0.03)
        await audition.toggle(fixture.sample, batch: fixture.batch)
        let resumed = try await until { audition.player.rate > 0 && audition.player.currentTime().seconds > pausedTime + 0.15 }
        XCTAssertTrue(resumed, "Audition must resume through the actual control")
        audition.stop()
        XCTAssertNil(audition.player.currentItem, "Closing audition must unload media")
        XCTAssertNil(audition.sampleID)
        XCTAssertEqual(audition.player.rate, 0)
        XCTAssertFalse(audition.playing)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(audition.player.currentItem)
        XCTAssertEqual(audition.player.rate, 0)
    }

    @MainActor
    private func until(timeout: TimeInterval = 8, _ predicate: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "XmediaHubVoiceSeedAcceptance", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
