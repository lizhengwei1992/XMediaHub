import AppKit
import AVKit
import CoreVideo
import SwiftUI
import XCTest
@testable import XMediaHub

/// Exercises the production NSViewRepresentable in an unshown AppKit window.
/// Only synthetic local media is used: this is not a replacement for NAS access
/// validation or a claim that a human has seen the on-screen video surface.
final class NativePlaybackTests: XCTestCase {
    @MainActor
    func testHostedPlayerDecodesSeeksReplaysAndReleasesOldMedia() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstURL = directory.appendingPathComponent("first.mov")
        let secondURL = directory.appendingPathComponent("second.mov")
        try await makeMovie(at: firstURL)
        try FileManager.default.copyItem(at: firstURL, to: secondURL)

        var timelineTimes: [Double] = []
        func content(_ url: URL, asset: String, request: PlaybackRequest?) -> AnyView {
            AnyView(NativeMediaPlayer(url: url, assetID: asset, request: request, onTimeUpdate: { timelineTimes.append($0) }).frame(width: 320, height: 180))
        }
        let initialRequest = PlaybackRequest(assetID: "first", seconds: 1.2)
        let host = NSHostingView(rootView: content(firstURL, asset: "first", request: initialRequest))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 180), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()

        let ready = await until {
            Self.playerView(in: host)?.player?.currentItem?.status == .readyToPlay
        }
        XCTAssertTrue(ready, "The production player must be instantiated by SwiftUI and load the local movie while the desktop is locked")
        let view = try XCTUnwrap(Self.playerView(in: host))
        let player = try XCTUnwrap(view.player)
        let item = try XCTUnwrap(player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        defer { item.remove(output); player.pause() }

        // No direct play/seek calls here: the production SwiftUI request must do it.
        let initialSeek = await until { player.currentTime().seconds >= 1.2 && player.rate > 0 }
        XCTAssertTrue(initialSeek, "A source-time request must seek and start the hosted player")
        let before = player.currentTime().seconds
        var pixelObserved = false
        let advancing = await until {
            let time = player.currentTime()
            if output.hasNewPixelBuffer(forItemTime: time), output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil { pixelObserved = true }
            return pixelObserved && time.seconds > before + 0.3
        }
        XCTAssertTrue(advancing, "The hosted player must decode pixels and advance its source clock")
        XCTAssertTrue(timelineTimes.contains { $0 >= 1.2 }, "The editor timeline must receive the real playback clock")
        print("HEADLESS_PLAYBACK initial_seek=true decoded_pixels=\(pixelObserved) advanced_seconds=\(player.currentTime().seconds - before)")

        player.pause()
        let paused = player.currentTime().seconds
        host.rootView = content(firstURL, asset: "first", request: initialRequest)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(player.rate, 0, "A repeated SwiftUI update must not replay an already-consumed request")
        XCTAssertEqual(player.currentTime().seconds, paused, accuracy: 0.1)

        host.rootView = content(firstURL, asset: "first", request: PlaybackRequest(assetID: "first", seconds: 0.4))
        host.layoutSubtreeIfNeeded()
        let replayed = await until { player.rate > 0 && (0.4..<1.1).contains(player.currentTime().seconds) }
        XCTAssertTrue(replayed, "A new request for the same asset must seek back and play again")

        // A late request from the previous asset must never play the new source.
        host.rootView = content(secondURL, asset: "second", request: PlaybackRequest(assetID: "first", seconds: 2))
        host.layoutSubtreeIfNeeded()
        let changed = await until {
            guard let next = view.player else { return false }
            return next !== player && next.currentItem?.status == .readyToPlay
        }
        XCTAssertTrue(changed)
        let next = try XCTUnwrap(view.player)
        XCTAssertEqual(player.rate, 0, "Changing media must stop the old player")
        XCTAssertEqual(next.rate, 0, "A request bound to a different asset must be ignored")
        XCTAssertEqual(next.currentTime().seconds, 0, accuracy: 0.1)

        host.rootView = content(secondURL, asset: "second", request: PlaybackRequest(assetID: "second", seconds: 2))
        host.layoutSubtreeIfNeeded()
        let sought = await until { next.rate > 0 && (2..<2.7).contains(next.currentTime().seconds) }
        XCTAssertTrue(sought, "A matching request must seek the newly bound native player")
        print("HEADLESS_PLAYBACK second_seek_seconds=\(next.currentTime().seconds) stale_request_ignored=true")
        host.rootView = content(secondURL, asset: "second", request: PlaybackRequest(assetID: "second", seconds: 0.2, endSeconds: 0.6))
        host.layoutSubtreeIfNeeded()
        let stoppedAtRangeEnd = await until {
            next.currentTime().seconds >= 0.58 && next.currentTime().seconds < 0.75 && next.rate == 0
        }
        XCTAssertTrue(stoppedAtRangeEnd, "A virtual source interval stops at its end without creating a clip file")
        host.rootView = content(secondURL, asset: "second", request: nil)
        host.layoutSubtreeIfNeeded()
        let cleared = await until { next.currentItem?.forwardPlaybackEndTime.isValid == false }
        XCTAssertTrue(cleared, "Returning to the whole video must clear the selection's stop time")
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        let released = await until { view.player == nil && next.rate == 0 }
        XCTAssertTrue(released, "Removing the view must detach and pause playback")
        let countAfterTeardown = timelineTimes.count
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(timelineTimes.count, countAfterTeardown, "Removing the player must detach the timeline clock observer")
        print("HEADLESS_PLAYBACK teardown_paused=\(released) visible_window_verified=false")
    }

    @MainActor
    private static func playerView(in view: NSView) -> AVPlayerView? {
        if let player = view as? AVPlayerView { return player }
        return view.subviews.lazy.compactMap { playerView(in: $0) }.first
    }

    @MainActor
    private func until(timeout: TimeInterval = 8, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    private func makeMovie(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? fixtureError("Cannot start fixture encoder") }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<120 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, writer.status == .writing, Date() < deadline {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            guard input.isReadyForMoreMediaData else { throw writer.error ?? fixtureError("Fixture encoder did not become ready") }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 160, 90, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess, let buffer else { throw fixtureError("Cannot create fixture frame") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<90 {
                    let pixels = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<160 {
                        pixels[x * 4] = UInt8(frame * 2)
                        pixels[x * 4 + 1] = UInt8(y * 2)
                        pixels[x * 4 + 2] = UInt8(x)
                        pixels[x * 4 + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else { throw writer.error ?? fixtureError("Cannot encode fixture frame") }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? fixtureError("Cannot finish fixture movie") }
    }

    private func fixtureError(_ message: String) -> NSError {
        NSError(domain: "XmediaHubNativePlaybackFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
