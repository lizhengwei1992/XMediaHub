import AppKit
import AVKit
import CoreVideo
import Foundation
import SwiftUI

/// Explicit QA only. It never creates thumbnails, alters records, or activates a window.
@MainActor
enum LibraryNativeMediaDiagnostics {
    static func inspect(store: LibraryStore) async -> [String: Any] {
        let began = ProcessInfo.processInfo.systemUptime
        let snapshot = store.snapshot
        let videos = snapshot.assets.filter { !$0.isExample && $0.kind == "video" }
        var rows: [[String: Any]] = []
        var playable: [(LibraryAsset, URL, Double)] = []
        for asset in videos {
            let result = await withCheckedContinuation { continuation in
                LibraryFrameProbe(asset: asset, snapshot: snapshot, continuation: continuation).start()
            }
            rows.append(result.report)
            if let url = result.url, let duration = snapshot.versions.first(where: { $0.id == asset.currentVersionID })?.durationMS,
               duration > 250 {
                playable.append((asset, url, Double(duration) / 1000))
            }
        }
        let playback: [String: Any]
        if let candidate = playable.min(by: { $0.2 < $1.2 }) {
            playback = await inspectPlayer(asset: candidate.0, url: candidate.1, duration: candidate.2)
        } else { playback = ["attempted": false, "reason": "No verified video source with sufficient duration"] }
        return [
            "library_id": snapshot.id, "videos_checked": rows.count, "video_checks": rows,
            "first_frames_decoded": rows.filter { $0["first_frame_decoded"] as? Bool == true }.count,
            "native_player": playback, "elapsed_seconds": ProcessInfo.processInfo.systemUptime - began,
            "source_reads_only": true, "images_saved": false, "library_mutations_performed": false,
            "locator_method": "Background equivalent of LibraryStore.mediaURL: current version, available location, MediaPath.validate, MediaVersion.fingerprint; not a direct call to the main-actor method",
            "timeout_policy": "Each source/first-frame probe returns within 10 seconds and ignores late results; a blocked kernel file read cannot be forcibly cancelled. Probes are sequential, with at most one bounded outstanding read per original. The hosted player has one 15-second deadline.",
            "limitation": "Read/decode and invisible native-player verification only; this does not verify that a human saw an on-screen video surface."
        ]
    }

    private static func inspectPlayer(asset: LibraryAsset, url: URL, duration: Double) async -> [String: Any] {
        let began = ProcessInfo.processInfo.systemUptime, deadline = began + 15
        let start = 0.2, end = min(1.2, duration)
        var report: [String: Any] = ["attempted": true, "asset_id": asset.id, "name": asset.name,
                                    "muted": true, "window_shown": false, "requested_start_seconds": start, "requested_end_seconds": end,
                                    "production_view": "NativeMediaPlayer hosted in an unshown NSHostingView/NSWindow",
                                    "ready": false, "seek_reached": false, "decoded_pixels": false,
                                    "clock_advanced": false, "stopped_at_interval_end": false]
        _ = NSApplication.shared
        func content(_ request: PlaybackRequest?) -> AnyView {
            AnyView(NativeMediaPlayer(url: url, assetID: asset.id, request: request).frame(width: 320, height: 180))
        }
        // Instantiate without a request so the player can be muted before production code starts it.
        let host = NSHostingView(rootView: content(nil))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 180), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        var ownedPlayer: AVPlayer?, ownedItem: AVPlayerItem?, output: AVPlayerItemVideoOutput?
        defer {
            ownedPlayer?.pause()
            if let output, let ownedItem { ownedItem.remove(output) }
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        while ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled {
            if let player = playerView(in: host)?.player {
                player.isMuted = true; player.volume = 0
                ownedPlayer = player
                if player.currentItem?.status == .readyToPlay { break }
                if player.currentItem?.status == .failed { break }
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard let player = ownedPlayer, let item = player.currentItem, item.status == .readyToPlay else {
            report["error"] = ownedPlayer?.currentItem?.error?.localizedDescription ?? "Native player did not become ready within its deadline"
            report["elapsed_seconds"] = ProcessInfo.processInfo.systemUptime - began
            return report
        }
        report["ready"] = true
        ownedItem = item
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output = videoOutput; item.add(videoOutput)
        host.rootView = content(PlaybackRequest(assetID: asset.id, seconds: start, endSeconds: end))
        host.layoutSubtreeIfNeeded()
        var firstPlayingTime: Double?, greatestTime = start, pixelObserved = false, stopped = false
        while ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled {
            let time = player.currentTime(), seconds = time.seconds
            if seconds.isFinite {
                greatestTime = max(greatestTime, seconds)
                if player.rate > 0, seconds >= start - 0.05, seconds < end, firstPlayingTime == nil {
                    firstPlayingTime = seconds
                    report["seek_reached"] = true
                    report["first_playing_seconds"] = seconds
                }
                if videoOutput.hasNewPixelBuffer(forItemTime: time), let pixel = videoOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                    pixelObserved = true
                    report["pixel_width"] = CVPixelBufferGetWidth(pixel)
                    report["pixel_height"] = CVPixelBufferGetHeight(pixel)
                }
                if firstPlayingTime != nil, player.rate == 0, seconds >= end - 0.06, seconds <= end + 0.15 {
                    stopped = true
                    report["stopped_seconds"] = seconds
                    break
                }
            }
            if item.status == .failed { report["error"] = item.error?.localizedDescription ?? "Player item failed"; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        player.pause()
        let advance = firstPlayingTime.map { max(0, greatestTime - $0) } ?? 0
        report["decoded_pixels"] = pixelObserved
        report["advanced_seconds"] = advance
        report["clock_advanced"] = advance >= min(0.2, (end - start) * 0.4)
        report["stopped_at_interval_end"] = stopped
        report["elapsed_seconds"] = ProcessInfo.processInfo.systemUptime - began
        report["timed_out"] = ProcessInfo.processInfo.systemUptime >= deadline
        report["cancelled"] = Task.isCancelled
        report["passed"] = report["seek_reached"] as? Bool == true && pixelObserved && report["clock_advanced"] as? Bool == true && stopped
        return report
    }

    private static func playerView(in view: NSView) -> AVPlayerView? {
        if let player = view as? AVPlayerView { return player }
        return view.subviews.lazy.compactMap { playerView(in: $0) }.first
    }
}

private struct LibraryFrameProbeResult {
    let report: [String: Any]
    let url: URL?
}

/// A once-only continuation gate keeps NAS reads off the UI actor. Cancellation
/// bounds the caller's wait, even when the OS cannot interrupt a stalled file read.
private final class LibraryFrameProbe: @unchecked Sendable {
    private let asset: LibraryAsset
    private let snapshot: LibrarySnapshot
    private let lock = NSLock()
    private var continuation: CheckedContinuation<LibraryFrameProbeResult, Never>?
    private var generator: AVAssetImageGenerator?
    private let began = ProcessInfo.processInfo.systemUptime
    private var resolvedURL: URL?
    private var base: [String: Any]

    init(asset: LibraryAsset, snapshot: LibrarySnapshot, continuation: CheckedContinuation<LibraryFrameProbeResult, Never>) {
        self.asset = asset; self.snapshot = snapshot; self.continuation = continuation
        base = ["asset_id": asset.id, "name": asset.name, "version_id": asset.currentVersionID,
                "located": false, "fingerprint_verified": false, "first_frame_decoded": false]
    }
    func start() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) { [self] in finish(["timed_out": true, "error": "Source validation/first-frame decoding exceeded 10 seconds"]) }
        DispatchQueue.global(qos: .utility).async { [self] in resolveAndDecode() }
    }
    private func resolveAndDecode() {
        guard let version = snapshot.versions.first(where: { $0.id == asset.currentVersionID && $0.assetID == asset.id }), let expected = version.fingerprint else {
            finish(["error": "Current source version or change-detector fingerprint missing"]); return
        }
        var located: URL?, lastError = "No available source location"
        for location in snapshot.locations where location.versionID == version.id && location.available {
            lock.lock(); let active = continuation != nil; lock.unlock()
            guard active else { return }
            guard let source = snapshot.sources.first(where: { $0.id == location.sourceID }) else { continue }
            do {
                let url = try MediaPath.validate(relativePath: location.relativePath, root: URL(fileURLWithPath: source.rootPath), requireSMB: false)
                guard try MediaVersion.fingerprint(url) == expected else { lastError = "Original change-detector fingerprint differs from the pinned version"; continue }
                located = url; break
            } catch { lastError = error.localizedDescription }
        }
        guard let url = located else { finish(["error": lastError]); return }
        let imageGenerator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.maximumSize = CGSize(width: 900, height: 600) // Match LibraryArtwork.
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        resolvedURL = url; generator = imageGenerator
        base["located"] = true; base["fingerprint_verified"] = true
        base["location_elapsed_seconds"] = ProcessInfo.processInfo.systemUptime - began
        lock.unlock()
        imageGenerator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { [self] _, image, actual, status, error in
            if status == .succeeded, let image {
                finish(["first_frame_decoded": true, "width": image.width, "height": image.height,
                        "requested_seconds": 0, "actual_seconds": actual.seconds.isFinite ? actual.seconds : 0,
                        "timed_out": false])
            } else { finish(["error": error?.localizedDescription ?? "First-frame decode failed", "generator_status": status.rawValue]) }
        }
    }
    private func finish(_ fields: [String: Any]) {
        lock.lock()
        guard let pending = continuation else { lock.unlock(); return }
        continuation = nil
        var report = base
        report.merge(fields, uniquingKeysWith: { _, latest in latest })
        report["elapsed_seconds"] = ProcessInfo.processInfo.systemUptime - began
        let url = resolvedURL, imageGenerator = generator
        generator = nil
        lock.unlock()
        imageGenerator?.cancelAllCGImageGeneration()
        pending.resume(returning: LibraryFrameProbeResult(report: report, url: url))
    }
}
