import AppKit
import AVKit
import CoreVideo
import Foundation
import SwiftUI
import XCTest
@testable import XMediaHub

/// Opt-in acceptance of existing NAS artifacts through the production player.
/// No media is generated/copied and no library/database or UI state is changed.
/// Windows stay unshown and audio stays muted: this is not a visual UI review.
final class CreationPlaybackIntegrationTests: XCTestCase {
    @MainActor
    func testReadOnlyCurrentStatusResolvesBothNASPreviews() async throws {
        guard let path = ProcessInfo.processInfo.environment["XMEDIAHUB_CREATION_JOB_JSON"], !path.isEmpty else {
            throw XCTSkip("Set XMEDIAHUB_CREATION_JOB_JSON to the published NAS job.json for read-only status acceptance")
        }
        let fixture = try await Task.detached(priority: .utility) { try Self.readFixture(path) }.value
        let store = CreationStore()
        // Exercise the real SSH status request and asynchronous NAS reader.
        // Never submit a generation, start polling, or modify application state.
        await store.refresh()
        XCTAssertNil(store.error)
        XCTAssertEqual(store.job?.id, fixture.jobID, "The published worker status must point to this completed job")
        XCTAssertEqual(store.job?.state, "succeeded")
        XCTAssertEqual(store.sourceVideoURL?.standardizedFileURL, fixture.source.standardizedFileURL)
        XCTAssertEqual(store.finalVideoURL?.standardizedFileURL, fixture.final.standardizedFileURL)
        let expectedImages = Set((store.job?.shots ?? []).compactMap(\.imageRelativePath)
            + [store.job?.source?.posterRelativePath].compactMap { $0 })
        XCTAssertFalse(expectedImages.isEmpty)
        XCTAssertEqual(Set(store.images.keys), expectedImages, "The source poster and storyboard references must load from NAS")
        print("CREATION_NAS_STATUS production_store_verified=true generation_submitted=false visible_window_verified=false")
    }

    @MainActor
    func testRealCreationSourceAndFinalVideoThroughHiddenNativePlayers() async throws {
        guard let path = ProcessInfo.processInfo.environment["XMEDIAHUB_CREATION_JOB_JSON"], !path.isEmpty else {
            throw XCTSkip("Set XMEDIAHUB_CREATION_JOB_JSON to a completed NAS job.json for read-only AVKit acceptance")
        }
        let fixture = try await Task.detached(priority: .utility) { try Self.readFixture(path) }.value
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 384, height: 216),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.contentView = host
        // Deliberately never orderFront(), activate(), or use the visible App.
        defer { window.contentView = nil; window.close() }
        XCTAssertFalse(window.isVisible)

        try await verifyClip(fixture.source, role: "source-preview", assetID: fixture.jobID + "-source", host: host, window: window)
        try await verifyClip(fixture.final, role: "final-video", assetID: fixture.jobID + "-final", host: host, window: window)
        XCTAssertFalse(window.isVisible)
        print("CREATION_NAS_AVKIT source_and_final_verified=true visible_window_verified=false audio_muted=true media_written=false")
    }

    private struct Fixture: Sendable {
        let jobID: String
        let source: URL
        let final: URL
    }

    private static func readFixture(_ path: String) throws -> Fixture {
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw fixtureError("The opt-in manifest path must be absolute")
        }
        guard let connection = try CreationConnection.load() else {
            throw fixtureError("The machine-private creation connection is required")
        }
        let root = URL(fileURLWithPath: connection.localOutputRoot, isDirectory: true).standardizedFileURL
        let requested = URL(fileURLWithPath: path).standardizedFileURL
        let prefix = root.path + "/"
        guard requested.path.hasPrefix(prefix), requested.lastPathComponent == "job.json" else {
            throw fixtureError("The manifest must be a job.json inside the configured creation output root")
        }
        let relativeManifest = String(requested.path.dropFirst(prefix.count))
        // The same production resolver enforces SMB, containment and symlink rules
        // for the manifest and both videos; no direct source-root fallback exists.
        let manifest = try connection.mediaURL(relativeManifest)
        let manifestValues = try manifest.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard manifestValues.isRegularFile == true,
              let size = manifestValues.fileSize, size > 0, size <= 4 * 1024 * 1024 else {
            throw fixtureError("The job manifest must be a nonempty bounded regular file")
        }
        let job = try CreationJob.decode(Data(contentsOf: manifest))
        guard job.isComplete, ["source-cartoon-english-v1", "scene-dialogue-demo-v1", "scene-dialogue-v2", "directed-scene-english-v1"].contains(job.templateId ?? ""),
              let jobID = job.id, !jobID.isEmpty,
              relativeManifest == "jobs/" + jobID + "/job.json",
              let sourcePath = job.source?.previewRelativePath,
              let finalPath = job.finalVideoRelativePath else {
            throw fixtureError("A completed real-source creation job with both video paths is required")
        }
        let jobPrefix = "jobs/" + jobID + "/"
        guard sourcePath.hasPrefix(jobPrefix), finalPath.hasPrefix(jobPrefix), sourcePath != finalPath else {
            throw fixtureError("Source preview and final video must be distinct artifacts of this job")
        }
        func existingVideo(_ relative: String) throws -> URL {
            let url = try connection.mediaURL(relative)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0 else {
                throw fixtureError("A referenced video artifact is missing or empty")
            }
            return url
        }
        let source = try existingVideo(sourcePath)
        let final = try existingVideo(finalPath)
        guard source.resolvingSymlinksInPath() != final.resolvingSymlinksInPath() else {
            throw fixtureError("Both previews resolve to the same file")
        }
        return Fixture(jobID: jobID, source: source, final: final)
    }

    @MainActor
    private func verifyClip(_ url: URL, role: String, assetID: String,
                            host: NSHostingView<AnyView>, window: NSWindow) async throws {
        var clockSamples: [Double] = []
        func content(_ request: PlaybackRequest?) -> AnyView {
            AnyView(NativeMediaPlayer(url: url, assetID: assetID, request: request,
                                      onTimeUpdate: { clockSamples.append($0) }).frame(width: 384, height: 216))
        }
        // Start paused so the test can mute audio before issuing a play request.
        host.rootView = content(nil)
        host.layoutSubtreeIfNeeded()
        let ready = try await until(timeout: 20) {
            guard let item = Self.playerView(in: host)?.player?.currentItem else { return false }
            return item.status == .readyToPlay && item.duration.seconds.isFinite && item.duration.seconds > 0
        }
        XCTAssertTrue(ready, "\(role): the production AVKit player must load the NAS video")
        let view = try XCTUnwrap(Self.playerView(in: host), "\(role): hosted AVPlayerView is missing")
        let player = try XCTUnwrap(view.player)
        let item = try XCTUnwrap(player.currentItem)
        player.isMuted = true
        XCTAssertEqual(item.status, .readyToPlay)
        let duration = item.duration.seconds
        guard duration.isFinite, duration > 1 else {
            throw Self.fixtureError("\(role): expected a finite clip longer than one second")
        }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        defer { item.remove(output); player.pause() }

        let start = min(0.5, duration * 0.2)
        let end = min(duration - 0.1, start + 0.8)
        host.rootView = content(PlaybackRequest(assetID: assetID, seconds: start, endSeconds: end))
        host.layoutSubtreeIfNeeded()
        let sought = try await until {
            player.rate > 0 && player.currentTime().seconds >= start - 0.03 && player.currentTime().seconds < end
        }
        XCTAssertTrue(sought, "\(role): PlaybackRequest must seek and start playback")
        XCTAssertEqual(item.forwardPlaybackEndTime.seconds, end, accuracy: 0.01)
        let before = player.currentTime().seconds
        var decodedPixelBytes = 0
        let advanced = try await until {
            let time = player.currentTime()
            if output.hasNewPixelBuffer(forItemTime: time),
               let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                if CVPixelBufferGetWidth(buffer) > 0, CVPixelBufferGetHeight(buffer) > 0,
                   CVPixelBufferGetBaseAddress(buffer) != nil {
                    decodedPixelBytes = max(decodedPixelBytes, CVPixelBufferGetDataSize(buffer))
                }
            }
            return decodedPixelBytes > 0 && time.seconds >= before + 0.2
        }
        XCTAssertTrue(advanced, "\(role): decode a nonempty pixel buffer and advance the actual playback clock")
        XCTAssertTrue(clockSamples.contains { $0 >= start }, "\(role): production timeline callback must receive playback time")
        let stopped = try await until {
            player.rate == 0 && abs(player.currentTime().seconds - end) <= 0.12
        }
        XCTAssertTrue(stopped, "\(role): playback must stop at the requested interval end")
        let stoppedTime = player.currentTime().seconds
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(player.currentTime().seconds, stoppedTime, accuracy: 0.02, "\(role): the stopped clock must remain stable")

        // Tear down while actively playing, so a paused player cannot make the
        // cleanup assertion pass trivially after the interval-end check.
        host.rootView = content(PlaybackRequest(assetID: assetID, seconds: 0.1))
        host.layoutSubtreeIfNeeded()
        let replaying = try await until { player.rate > 0 && player.currentTime().seconds < 0.7 }
        XCTAssertTrue(replaying, "\(role): restart through a fresh production PlaybackRequest")
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        let detached = try await until { view.player == nil && player.rate == 0 }
        XCTAssertTrue(detached, "\(role): removing the view must pause and detach its player")
        // Allow an already-enqueued main-thread callback to drain, then ensure
        // the production periodic observer no longer sends clock updates.
        try await Task.sleep(nanoseconds: 100_000_000)
        let callbacksAfterTeardown = clockSamples.count
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(clockSamples.count, callbacksAfterTeardown, "\(role): timeline observer must be removed")
        XCTAssertFalse(window.isVisible)
        print("CREATION_NAS_AVKIT role=\(role) duration_seconds=\(duration) decoded_pixel_bytes=\(decodedPixelBytes) seek_play=\(sought) clock_advanced=\(advanced) stopped_at_interval_end=\(stopped) teardown_paused=\(detached) visible_window_verified=false")
    }

    @MainActor
    private static func playerView(in view: NSView) -> AVPlayerView? {
        if let player = view as? AVPlayerView { return player }
        return view.subviews.lazy.compactMap { playerView(in: $0) }.first
    }

    @MainActor
    private func until(timeout: TimeInterval = 10, _ predicate: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    private static func fixtureError(_ message: String) -> NSError {
        NSError(domain: "XmediaHubCreationPlaybackAcceptance", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
