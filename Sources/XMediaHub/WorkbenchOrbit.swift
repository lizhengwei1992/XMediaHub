import SwiftUI

extension CatalogAsset {
    var projection: MediaSpaceItem {
        var item = MediaSpaceItem(id: id, sourceID: sourceID, relativePath: relativePath, kind: kind,
                                  filename: filename, byteSize: byteSize, format: url.pathExtension.uppercased(),
                                  width: width, height: height, durationSeconds: duration,
                                  thumbnailPath: thumbnailURL?.path, metadataStatus: "indexed")
        if let day = captureDay {
            item.captureTime = MediaSpaceCaptureTime(raw: day, localDate: day, timezoneStatus: "unknown",
                                                     sourceTag: "catalog.captureDay", precision: "day")
        }
        if let latitude, let longitude {
            item.location = MediaSpaceLocation(latitude: latitude, longitude: longitude, sourceTag: "catalog.location")
        }
        return item
    }
}
struct WorkbenchOrbit: View {
    @ObservedObject var catalog: WorkbenchCatalog
    let paused: Bool
    let onInspect: (CatalogAsset) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scene
    @State private var items: [CatalogAsset] = []
    @State private var playing = true
    @State private var interacting = false
    @State private var zoom = 1.0
    @State private var reset = 0
    @State private var twinkleID: String?

    private var shouldRotate: Bool { playing && !paused && !interacting && !reduceMotion && scene == .active }
    private struct Cycle: Equatable { let libraryID: String?; let active: Bool }
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            MediaSpaceGalaxyView(items: items.map(\.projection), selectedID: nil,
                                 isPlaying: playing && !paused && scene == .active && !reduceMotion,
                                 zoom: zoom, resetRequest: reset,
                                 onSelect: { id in if let item = items.first(where: { $0.id == id }) { onInspect(item) } },
                                 onZoom: { zoom = $0 }, onInteraction: { interacting = $0 }, homeSphere: true,
                                 loadCover: Self.loadCover, twinkleID: twinkleID)
                .accessibilityLabel("三维素材球，可拖动旋转、缩放、选择素材")
            HStack(spacing: 1) {
                control("minus.magnifyingglass", "缩小") { zoom = max(0.55, zoom / 1.18) }
                control("plus.magnifyingglass", "放大") { zoom = min(4, zoom * 1.18) }
                Divider().frame(height: 12).padding(.horizontal, 3)
                control(playing ? "pause.fill" : "play.fill", playing ? "暂停自转" : "继续自转") { playing.toggle() }
                    .disabled(reduceMotion)
                control("viewfinder", "复位视角") { zoom = 1; reset += 1 }
            }.padding(4).background(WorkbenchStyle.surface.opacity(0.87), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12))).padding(19)
        }
        .onChange(of: catalog.sample, initial: true) { _, value in items = Array(value.prefix(1000)) }
        .onChange(of: catalog.db?.libraryID) { _, _ in
            items = Array(catalog.sample.prefix(1000))
            twinkleID = nil
        }
        .onChange(of: catalog.sources) { _, sources in
            let enabled = Set(sources.map(\.id))
            items.removeAll { !enabled.contains($0.sourceID) }
        }
        .task(id: Cycle(libraryID: catalog.db?.libraryID, active: shouldRotate)) {
            await cycleMaterials()
        }
    }
    @MainActor
    private func cycleMaterials() async {
        guard shouldRotate, let db = catalog.db else { return }
        while !Task.isCancelled {
            let visible = Set(items.map(\.id))
            let replacements: [CatalogAsset]
            if (catalog.counts?.total ?? 0) > items.count {
                replacements = (try? await Task.detached(priority: .utility) {
                    try db.replacements(excluding: visible, limit: 10)
                }.value) ?? []
            } else { replacements = [] }
            // Each update changes at most one texture slot. A small library
            // keeps every actual item visible and softly lights existing ones.
            let slots = Array(items.indices.shuffled().prefix(min(10, items.count)))
            for tick in 0..<10 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard shouldRotate, !Task.isCancelled, catalog.db?.libraryID == db.libraryID else { return }
                if replacements.indices.contains(tick) {
                    let next = replacements[tick]
                    guard catalog.sources.contains(where: { $0.id == next.sourceID }),
                          !items.contains(where: { $0.id == next.id }) else { continue }
                    if items.count < 1000 { items.append(next) }
                    else if !slots.isEmpty {
                        let index = slots[tick % slots.count]
                        guard items.indices.contains(index) else { continue }
                        items[index] = next
                    }
                    twinkleID = next.id
                } else if !items.isEmpty {
                    twinkleID = items.randomElement()?.id
                }
            }
        }
    }
    static func loadCover(_ item: MediaSpaceItem) async -> CGImage? {
        guard let path = item.thumbnailPath else { return nil }
        return await MediaSpaceImageCache.shared.image(at: URL(fileURLWithPath: path), maxPixel: 128)
    }
    private func control(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                .frame(width: 28, height: 26).contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}
