import SwiftUI
import AppKit
import AVKit

struct PlaybackRequest: Equatable {
    let id = UUID()
    let assetID: String
    let seconds: Double
    var endSeconds: Double? = nil
}

struct NativeMediaPlayer: NSViewRepresentable {
    let url: URL
    let assetID: String
    let request: PlaybackRequest?
    var onTimeUpdate: ((Double) -> Void)? = nil
    final class Coordinator {
        var url: URL?
        var requestID: UUID?
        var player: AVPlayer?
        var timeObserver: Any?
        var onTimeUpdate: ((Double) -> Void)?
        func detachObserver() {
            if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
            timeObserver = nil
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = true
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        context.coordinator.onTimeUpdate = onTimeUpdate
        if context.coordinator.url != url {
            context.coordinator.detachObserver()
            context.coordinator.player?.pause()
            let player = AVPlayer(url: url)
            context.coordinator.player = player
            context.coordinator.url = url
            context.coordinator.requestID = nil
            view.player = player
            let coordinator = context.coordinator
            coordinator.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 1000), queue: .main) { [weak coordinator] time in
                guard time.seconds.isFinite else { return }
                coordinator?.onTimeUpdate?(time.seconds)
            }
        }
        if request == nil, context.coordinator.requestID != nil {
            // Returning to the full clip must release the old preview's end limit,
            // even if an earlier asynchronous seek has not yet completed.
            context.coordinator.requestID = nil
            view.player?.currentItem?.forwardPlaybackEndTime = .invalid
        }
        if let request, request.seconds.isFinite, request.assetID == assetID, request.id != context.coordinator.requestID {
            context.coordinator.requestID = request.id
            guard let player = view.player else { return }
            let coordinator = context.coordinator
            player.pause()
            player.currentItem?.forwardPlaybackEndTime = .invalid
            player.seek(to: CMTime(seconds: max(0, request.seconds), preferredTimescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                DispatchQueue.main.async {
                    guard finished, coordinator.requestID == request.id, coordinator.player === player else { return }
                    if let end = request.endSeconds, end.isFinite, end > request.seconds {
                        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 1000)
                    }
                    player.play()
                }
            }
        }
    }
    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.requestID = nil
        coordinator.detachObserver()
        coordinator.onTimeUpdate = nil
        coordinator.player?.pause()
        coordinator.player = nil
        nsView.player = nil
    }
}
