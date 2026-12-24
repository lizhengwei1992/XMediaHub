import SwiftUI
import MetalKit
import simd

struct MediaSpaceGalaxyView: NSViewRepresentable {
    var store: MediaSpaceStore? = nil
    let items: [MediaSpaceItem]
    let selectedID: String?
    let isPlaying: Bool
    let zoom: Double
    let resetRequest: Int
    let onSelect: (String) -> Void
    let onZoom: (Double) -> Void
    var onInteraction: ((Bool) -> Void)? = nil
    var homeSphere = false
    var loadCover: ((MediaSpaceItem) async -> CGImage?)? = nil
    var twinkleID: String? = nil
    func makeNSView(context: Context) -> MediaSpaceGalaxyCanvas { MediaSpaceGalaxyCanvas() }
    func updateNSView(_ view: MediaSpaceGalaxyCanvas, context: Context) { view.configure(self) }
    static func dismantleNSView(_ view: MediaSpaceGalaxyCanvas, coordinator: ()) { view.stop() }
}

final class MediaSpaceGalaxyCanvas: MTKView {
    private var renderer: MediaSpaceSphereRenderer?
    private var configuration: MediaSpaceGalaxyView?
    private var signature: [String] = []
    private var resetValue: Int?
    private var activeLoads: [String: Task<Void, Never>] = [:]
    private var retryAfter: [String: CFTimeInterval] = [:]
    private var observers: [NSObjectProtocol] = []
    private var accessibilityNodes: [String: MediaSpaceSphereAXNode] = [:]
    private var lastAccessibilityUpdate = 0.0
    private var errorLabel: NSTextField?
    private var hoveringPhoto = false
    private var hoveredID: String?
    private var hoverCard: MediaSpaceHoverCard?
    private var lastTwinkleID: String?
    private var interaction = false
    private var endGesture: DispatchWorkItem?
    private var downPoint = CGPoint.zero
    private var downVector = SIMD3<Float>(0, 0, 1)
    private var downOrientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
    private var downHit: MediaSpaceSphereHit?
    private var didDrag = false
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero, device: MTLCreateSystemDefaultDevice())
        colorPixelFormat = .bgra8Unorm; depthStencilPixelFormat = .depth32Float
        sampleCount = 1; preferredFramesPerSecond = 60; enableSetNeedsDisplay = true; isPaused = true
        clearColor = MTLClearColor(red: 0.02, green: 0.03, blue: 0.05, alpha: 1)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        setAccessibilityIdentifier("media-space-galaxy-canvas")
        if let device {
            do {
                let engine = try MediaSpaceSphereRenderer(device: device, view: self)
                renderer = engine; delegate = engine
                engine.onFrame = { [weak self] in self?.renderedFrame() }
            } catch { showError("三维图形初始化失败。可切换日期列表继续浏览。", detail: error.localizedDescription) }
        } else { showError("此设备没有可用的 Metal 图形设备。可切换日期列表继续浏览。", detail: "Metal unavailable") }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.updateActivity() })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in self?.updateActivity() })
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        endGesture?.cancel()
        for task in activeLoads.values { task.cancel() }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer); NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }
    override var acceptsFirstResponder: Bool { true }
    override var isHidden: Bool { didSet { updateActivity() } }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateActivity(); requestFrame() }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); updateActivity() }
    override func layout() { super.layout(); requestFrame() }

    func configure(_ value: MediaSpaceGalaxyView) {
        let previous = configuration
        configuration = value
        guard let renderer else { return }
        let nextSignature = value.items.map { $0.id + "|" + ($0.dayKey ?? "?") + "|" + ($0.thumbnailPath ?? "") }
        if nextSignature != signature || renderer.homeSphere != value.homeSphere {
            signature = nextSignature
            let oldPaths = Dictionary(uniqueKeysWithValues: (previous?.items ?? []).map { ($0.id, $0.thumbnailPath) })
            let newPaths = Dictionary(uniqueKeysWithValues: value.items.map { ($0.id, $0.thumbnailPath) })
            for id in Array(activeLoads.keys) where newPaths[id] == nil || newPaths[id] != oldPaths[id] {
                activeLoads.removeValue(forKey: id)?.cancel()
            }
            retryAfter = retryAfter.filter { newPaths[$0.key] != nil && newPaths[$0.key] == oldPaths[$0.key] }
            if let hoveredID, !value.items.contains(where: { $0.id == hoveredID }) { hideHover() }
            do { try renderer.setItems(value.items, selectedID: value.selectedID, homeSphere: value.homeSphere) }
            catch { showError("当前素材超出三维实验的纹理容量，请缩小年份范围。", detail: error.localizedDescription) }
        }
        if let twinkleID = value.twinkleID, twinkleID != lastTwinkleID {
            lastTwinkleID = twinkleID
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { renderer.twinkle(twinkleID) }
        }
        renderer.select(value.selectedID); renderer.zoom = min(4, max(0.55, value.zoom))
        if resetValue != value.resetRequest { resetValue = value.resetRequest; renderer.reset() }
        updateActivity(); requestFrame()
    }
    func stop() {
        isPaused = true; renderer?.isPlaying = false; endGesture?.cancel()
        for task in activeLoads.values { task.cancel() }; activeLoads.removeAll()
        hideHover()
    }
    private var available: Bool {
        guard let window else { return false }
        return !isHiddenOrHasHiddenAncestor && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }
    private func updateActivity() {
        let playing = available && configuration?.isPlaying == true && !interaction && !hoveringPhoto && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        renderer?.isPlaying = playing; isPaused = !playing
        if !available {
            for task in activeLoads.values { task.cancel() }; activeLoads.removeAll()
        } else { scheduleTextures() }
    }
    private func requestFrame() { if available { needsDisplay = true } }
    private func showError(_ message: String, detail: String) {
        stop()
        if errorLabel == nil {
            let label = NSTextField(wrappingLabelWithString: message)
            label.font = .systemFont(ofSize: 14); label.textColor = .secondaryLabelColor; label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false; addSubview(label); errorLabel = label
            NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
                                         label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8)])
        }
        errorLabel?.stringValue = message
        setAccessibilityLabel("三维素材空间不可用"); setAccessibilityValue(detail)
    }

    /// At most 3 requests; never reads files in Metal's draw callback. GPU slices
    /// upload once, while the private microthumbnail disk cache survives reopening.
    private func scheduleTextures() {
        guard available, errorLabel == nil, let renderer, let configuration else { return }
        let current = Set(renderer.points.map { $0.item.id })
        for id in Array(activeLoads.keys) where !current.contains(id) { activeLoads.removeValue(forKey: id)?.cancel() }
        let visible = Set(renderer.hits.map(\.id))
        let pending = renderer.points.filter {
            !renderer.isResident($0) && activeLoads[$0.item.id] == nil && $0.item.thumbnailPath != nil &&
                (retryAfter[$0.item.id] ?? 0) < CACurrentMediaTime()
        }.sorted {
            if ($0.item.id == configuration.selectedID) != ($1.item.id == configuration.selectedID) { return $0.item.id == configuration.selectedID }
            if visible.contains($0.item.id) != visible.contains($1.item.id) { return visible.contains($0.item.id) }
            return $0.item.id < $1.item.id
        }
        for point in pending where activeLoads.count < 3 {
            let id = point.item.id
            guard !renderer.isResident(point), activeLoads[id] == nil, point.item.thumbnailPath != nil,
                  (retryAfter[id] ?? 0) < CACurrentMediaTime() else { continue }
            activeLoads[id] = Task { [weak self] in
                let image: CGImage?
                if let loader = configuration.loadCover { image = await loader(point.item) }
                else if let store = configuration.store { image = await MediaSpaceSphereThumbnailCache.shared.image(for: point.item, store: store) }
                else { image = nil }
                guard !Task.isCancelled else { return }
                let bytes: Data?
                if let image { bytes = await Task.detached(priority: .utility) { MediaSpaceSphereRenderer.rgba(image) }.value }
                else { bytes = nil }
                guard !Task.isCancelled, let self, let engine = self.renderer else { return }
                self.activeLoads.removeValue(forKey: id)
                if let bytes, engine.upload(bytes, for: point) { self.retryAfter.removeValue(forKey: id) }
                else { self.retryAfter[id] = CACurrentMediaTime() + 20 }
                self.requestFrame(); self.scheduleTextures()
            }
        }
    }
    private func renderedFrame() {
        scheduleTextures()
        let now = CACurrentMediaTime()
        if renderer?.isPlaying != true || now - lastAccessibilityUpdate >= 1 {
            lastAccessibilityUpdate = now; updateAccessibility()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        tracking = area; addTrackingArea(area)
    }
    private func hit(_ point: CGPoint) -> MediaSpaceSphereHit? {
        let hits = renderer?.hits ?? []
        let actual = hits.filter { hypot($0.center.x - point.x, $0.center.y - point.y) <= $0.diameter / 2 }
        if let nearest = actual.min(by: { $0.depth < $1.depth }) { return nearest }
        return hits.filter { hypot($0.center.x - point.x, $0.center.y - point.y) <= max(5, $0.diameter / 2) }.min { $0.depth < $1.depth }
    }
    override func mouseMoved(with event: NSEvent) {
        let cursor = convert(event.locationInWindow, from: nil)
        let target = hit(cursor)
        let point = renderer?.points.first { $0.item.id == target?.id }
        if configuration?.homeSphere == true {
            setPhotoHover(target != nil)
            if let point { showHover(point.item, at: cursor) } else { hideHover() }
            toolTip = nil
        } else {
            toolTip = point.map { "\($0.year) · \($0.item.filename)" }
        }
        (target == nil ? NSCursor.openHand : NSCursor.pointingHand).set()
    }
    override func mouseExited(with event: NSEvent) { hideHover(); setPhotoHover(false); super.mouseExited(with: event) }
    private func showHover(_ item: MediaSpaceItem, at point: CGPoint) {
        let card: MediaSpaceHoverCard
        if let current = hoverCard { card = current }
        else { card = MediaSpaceHoverCard(); addSubview(card); hoverCard = card }
        if hoveredID != item.id { card.update(item); hoveredID = item.id }
        card.isHidden = false
        let size = CGSize(width: min(284, max(160, bounds.width - 24)), height: 91)
        let x = min(max(12, point.x + 16), max(12, bounds.width - size.width - 12))
        let y = min(max(12, point.y - size.height - 14), max(12, bounds.height - size.height - 12))
        card.frame = CGRect(origin:CGPoint(x:x,y:y),size:size)
    }
    private func hideHover() { hoverCard?.isHidden = true; hoveredID = nil }
    private func setPhotoHover(_ value: Bool) {
        guard hoveringPhoto != value else { return }
        hoveringPhoto = value
        configuration?.onInteraction?(value || interaction)
        updateActivity(); requestFrame()
    }
    private func arcball(_ point: CGPoint) -> SIMD3<Float> {
        let diameter = max(1, min(bounds.width, bounds.height) * 0.78)
        let x = Float((point.x - bounds.midX) * 2 / diameter), y = Float((point.y - bounds.midY) * 2 / diameter)
        let length = x * x + y * y
        return length <= 1 ? SIMD3(x, y, sqrt(1 - length)) : simd_normalize(SIMD3(x, y, 0))
    }
    private func beginInteraction() {
        if !interaction { interaction = true; hideHover(); renderer?.freezeRotation(); configuration?.onInteraction?(true) }
        endGesture?.cancel(); updateActivity()
    }
    private func finishInteraction() { interaction = false; configuration?.onInteraction?(hoveringPhoto); updateActivity(); requestFrame() }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        hideHover()
        downPoint = convert(event.locationInWindow, from: nil)
        didDrag = false
        // Pick from the same frame snapshot that the GPU just rendered. Preserve
        // this identity while mouse-down freezes the animation, rather than repick.
        downHit = hit(downPoint); beginInteraction()
        downVector = arcball(downPoint); downOrientation = renderer?.orientation ?? simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
    }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if hypot(point.x - downPoint.x, point.y - downPoint.y) >= 4 { didDrag = true }
        renderer?.orientation = simd_normalize(simd_quatf(from: downVector, to: arcball(point)) * downOrientation)
        NSCursor.closedHand.set(); requestFrame()
    }
    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !didDrag, hypot(point.x - downPoint.x, point.y - downPoint.y) < 4, let id = downHit?.id { configuration?.onSelect(id) }
        downHit = nil; finishInteraction(); NSCursor.openHand.set()
    }
    private func setZoom(_ value: Double) {
        let value = min(4, max(0.55, value)); renderer?.zoom = value; configuration?.onZoom(value); requestFrame()
    }
    private func endGestureLater() {
        endGesture?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finishInteraction() }
        endGesture = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
    override func scrollWheel(with event: NSEvent) {
        beginInteraction(); setZoom((renderer?.zoom ?? 1) * exp(Double(event.scrollingDeltaY) * 0.008)); endGestureLater()
    }
    override func magnify(with event: NSEvent) {
        beginInteraction(); setZoom((renderer?.zoom ?? 1) * (1 + Double(event.magnification))); endGestureLater()
    }
    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "+", "=": setZoom((renderer?.zoom ?? 1) * 1.2)
        case "-": setZoom((renderer?.zoom ?? 1) / 1.2)
        case "0": renderer?.reset(); setZoom(1)
        default: super.keyDown(with: event)
        }
    }
    private func updateAccessibility() {
        guard errorLabel == nil, let renderer, let window else { return }
        if renderer.homeSphere { setAccessibilityLabel("三维素材空间，\(renderer.points.count) 份照片与视频") }
        else { setAccessibilityLabel("Metal 三维时间球，\(renderer.yearCount) 个同心年份球壳，\(renderer.points.count) 份素材，不聚合") }
        let q = renderer.orientation.vector
        setAccessibilityValue(String(format: "frame=%llu fps=%.1f textures=%d/%d zoom=%.2f rotation=%.3f,%.3f,%.3f,%.3f auto=%.3f %@",
                                     renderer.frames, renderer.measuredFPS, renderer.residentCount, renderer.points.count, renderer.zoom,
                                     q.x, q.y, q.z, q.w, renderer.autoAngle, renderer.isPlaying ? "旋转中" : "已暂停"))
        let hits = renderer.hits.filter { bounds.contains($0.center) }
        let ids = Set(hits.map(\.id))
        for id in Array(accessibilityNodes.keys) where !ids.contains(id) { accessibilityNodes.removeValue(forKey: id) }
        let byID = Dictionary(uniqueKeysWithValues: renderer.points.map { ($0.item.id, $0) })
        let children = hits.compactMap { hit -> MediaSpaceSphereAXNode? in
            guard let point = byID[hit.id] else { return nil }
            let child = accessibilityNodes[hit.id] ?? MediaSpaceSphereAXNode(); accessibilityNodes[hit.id] = child
            child.setAccessibilityRole(.button); child.setAccessibilityEnabled(true); child.setAccessibilityParent(self)
            child.setAccessibilityLabel(renderer.homeSphere ? point.item.filename : "\(point.year) 年，\(point.item.filename)")
            child.setAccessibilityIdentifier("sphere-photo-" + hit.id)
            let rect = CGRect(x: hit.center.x - hit.diameter / 2, y: hit.center.y - hit.diameter / 2, width: hit.diameter, height: hit.diameter)
            child.setAccessibilityFrame(window.convertToScreen(convert(rect, to: nil)))
            child.action = { [weak self] in self?.configuration?.onSelect(hit.id) }
            return child
        }
        setAccessibilityChildren(children)
    }
}

private final class MediaSpaceSphereAXNode: NSAccessibilityElement {
    var action: (() -> Void)?
    override func accessibilityPerformPress() -> Bool { action?(); return action != nil }
}


/// Cached metadata keeps hover immediate, including when the NAS is asleep.
private final class MediaSpaceHoverCard: NSVisualEffectView {
    private let title = NSTextField(labelWithString: "")
    private let metadata = NSTextField(labelWithString: "")
    private let source = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        material = .popover; blendingMode = .withinWindow; state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        title.font = .systemFont(ofSize: 13, weight: .medium); title.textColor = .labelColor
        metadata.font = .systemFont(ofSize: 11); metadata.textColor = .secondaryLabelColor
        source.font = .systemFont(ofSize: 11); source.textColor = .secondaryLabelColor
        for label in [title, metadata, source] {
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13)
            ])
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            metadata.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 7),
            source.topAnchor.constraint(equalTo: metadata.bottomAnchor, constant: 6)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func update(_ item: MediaSpaceItem) {
        title.stringValue = item.filename
        var fields = [item.kind == "video" ? "视频" : "图片", item.format]
        if item.kind == "video" { fields.append(item.durationLabel) }
        else if let width = item.width, let height = item.height { fields.append("\(width) × \(height)") }
        metadata.stringValue = fields.joined(separator: "  ·  ")
        let day = item.dayKey ?? "拍摄日期未记录"
        source.stringValue = day + "  ·  " + item.byteSizeLabel
    }
}
