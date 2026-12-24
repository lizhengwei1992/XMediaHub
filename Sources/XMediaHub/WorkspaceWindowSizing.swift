import AppKit
import SwiftUI

extension Notification.Name {
    static let workspaceFitWindow = Notification.Name("XmediaHub.workspaceFitWindow")
}

/// Window frames use AppKit screen coordinates. visibleFrame excludes the Dock and menu bar,
/// including on screens to the left of, or below, the primary display.
enum WorkspaceWindowPlacement {
    static let minimumContentSize = NSSize(width: 1080, height: 600)

    /// Resolve once when a review opens. The sheet must not renegotiate its
    /// intrinsic size as asynchronous previews change scroll-view content.
    static func reviewSheetSize(preferred: NSSize, visibleFrame: NSRect) -> NSSize {
        NSSize(width: min(preferred.width, max(1, visibleFrame.width - 48)),
               height: min(preferred.height, max(1, visibleFrame.height - 72)))
    }

    static func fitted(_ frame: NSRect, visibleFrame: NSRect, minimumFrameSize: NSSize = .zero, margin: CGFloat = 12) -> NSRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }
        let inset = min(max(0, margin), min(visibleFrame.width, visibleFrame.height) / 4)
        let available = visibleFrame.insetBy(dx: inset, dy: inset)
        let size = NSSize(width: min(max(1, frame.width, minimumFrameSize.width), available.width),
                          height: min(max(1, frame.height, minimumFrameSize.height), available.height))
        return NSRect(x: min(max(frame.minX, available.minX), available.maxX - size.width),
                      y: min(max(frame.minY, available.minY), available.maxY - size.height),
                      width: size.width, height: size.height)
    }

    static func minimumContentSize(in visibleFrame: NSRect, titlebarHeight: CGFloat) -> NSSize {
        NSSize(width: min(minimumContentSize.width, max(1, visibleFrame.width - 24)),
               height: min(minimumContentSize.height, max(1, visibleFrame.height - 24 - titlebarHeight)))
    }
}

/// Configure each real scene window, including restored windows from an older, oversized build.
/// Fit only on attachment, display changes, or an explicit menu action; never during a user drag.
struct WorkspaceWindowSizing: NSViewRepresentable {
    var onMinimumSizeChange: (NSSize) -> Void
    func makeNSView(context: Context) -> WindowAttachmentView {
        let view = WindowAttachmentView()
        view.onMinimumSizeChange = onMinimumSizeChange
        return view
    }
    func updateNSView(_ nsView: WindowAttachmentView, context: Context) {
        nsView.onMinimumSizeChange = onMinimumSizeChange
    }

    final class WindowAttachmentView: NSView {
        var onMinimumSizeChange: ((NSSize) -> Void)?
        private weak var managedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private var pendingFit: DispatchWorkItem?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== managedWindow else { return }
            pendingFit?.cancel()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            managedWindow = window
            guard let window else { return }
            window.isMovable = true
            // Native traffic lights remain, while the two workspace surfaces extend to the top.
            // Explicit header drag areas leave media, timeline, and text gestures untouched.
            window.isMovableByWindowBackground = false
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.titleVisibility = .hidden
            window.backgroundColor = NSColor(red: 0.055, green: 0.064, blue: 0.086, alpha: 1)
            window.appearance = NSAppearance(named: .darkAqua)
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didExitFullScreenNotification] {
                observe(name, object: window)
            }
            observe(NSApplication.didChangeScreenParametersNotification, object: nil)
            observers.append(NotificationCenter.default.addObserver(forName: .workspaceFitWindow, object: nil, queue: .main) { [weak self] note in
                guard let self, let requested = note.object as? NSWindow, requested === self.managedWindow else { return }
                self.fitWindow()
            })
            // SwiftUI finishes applying its restored/default frame after the view is attached.
            scheduleFit()
        }

        private func observe(_ name: Notification.Name, object: Any?) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                self?.scheduleFit()
            })
        }

        private func scheduleFit(after delay: TimeInterval = 0) {
            pendingFit?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.fitWindow() }
            pendingFit = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        private func fitWindow() {
            guard let window = managedWindow, !window.styleMask.contains(.fullScreen),
                  let screen = window.screen ?? NSScreen.main else { return }
            // Crossing a display boundary can emit didChangeScreen while the title bar is still
            // being dragged. Wait for release so fitting never pulls the window from the pointer.
            guard !window.inLiveResize, NSEvent.pressedMouseButtons == 0 else {
                scheduleFit(after: 0.2)
                return
            }
            let titlebarHeight = max(0, window.frame.height - window.contentRect(forFrameRect: window.frame).height)
            let minimum = WorkspaceWindowPlacement.minimumContentSize(in: screen.visibleFrame, titlebarHeight: titlebarHeight)
            onMinimumSizeChange?(minimum)
            window.contentMinSize = minimum
            let fitted = WorkspaceWindowPlacement.fitted(window.frame, visibleFrame: screen.visibleFrame,
                                                        minimumFrameSize: NSSize(width: minimum.width, height: minimum.height + titlebarHeight))
            if window.frame != fitted { window.setFrame(fitted, display: true) }
        }

        deinit {
            pendingFit?.cancel()
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

/// A transparent AppKit background for workspace headers. Foreground SwiftUI controls receive
/// their own clicks; the empty header space supports real window dragging without a separate bar.
struct WorkspaceWindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window.performMiniaturize(nil)
                case "None": break
                default: window.performZoom(nil)
                }
            } else { window.performDrag(with: event) }
        }
    }
}
