import SwiftUI

/// A result can refer to an entire asset or to one specific interval. Match
/// the original selection, never the default interval used for production.
struct WorkbenchResultSelection {
    let match: WorkbenchMatch?
    let number: Int?
    let selectedIntervals: Int

    init(asset: CatalogAsset, matches: [WorkbenchMatch]?, clips: [WorkbenchClip]) {
        let hit = matches?.first { $0.versionID == asset.versionID && $0.startMs != nil }
        match = hit
        number = clips.firstIndex {
            $0.asset.versionID == asset.versionID && $0.startMs == hit?.startMs && $0.endMs == hit?.endMs
        }.map { $0 + 1 }
        selectedIntervals = clips.count { $0.asset.versionID == asset.versionID && $0.startMs != nil }
    }

    static func interval(_ start: Int, _ end: Int) -> String {
        "\(LibraryTarget.time(Int64(start)))–\(LibraryTarget.time(Int64(end)))"
    }

    static func caption(for clip: WorkbenchClip, creating: Bool) -> String {
        let asset = clip.asset
        guard asset.kind == "video" else { return asset.captureDay ?? "照片" }
        if let start = clip.startMs, let end = clip.endMs {
            return interval(start, end)
        }
        if creating, let duration = asset.duration,
           let range = try? WorkbenchChatStore.range(clip, duration: duration) {
            return "默认 " + interval(range.0, range.1)
        }
        guard clip.startMs == nil, clip.endMs == nil else { return "请核对选段" }
        return "整段 · " + asset.projection.durationLabel
    }
}

struct WorkbenchResultTile: View {
    let asset: CatalogAsset
    let selection: WorkbenchResultSelection
    let busy: Bool
    let preview: () -> Void
    let attach: () -> Void
    @State private var hovering = false

    private var caption: String? {
        if let start = selection.match?.startMs, let end = selection.match?.endMs {
            return WorkbenchResultSelection.interval(start, end)
        }
        return asset.kind == "video" ? asset.projection.durationLabel : asset.captureDay
    }

    var body: some View {
        let selected = selection.number != nil
        let shape = RoundedRectangle(cornerRadius: 10)
        ZStack(alignment: .topTrailing) {
            Button(action: preview) {
                VStack(alignment: .leading, spacing: 6) {
                    WorkbenchImage(url: asset.thumbnailURL, symbol: asset.kind == "video" ? "film" : "photo", maxPixel: 320)
                        .frame(width: 148, height: 88).clipShape(shape)
                        .overlay(alignment: .topLeading) {
                            if !selected && selection.selectedIntervals > 0 {
                                Text("已选 \(selection.selectedIntervals) 段").font(.caption.weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 3)
                                    .foregroundStyle(WorkbenchStyle.ice)
                                    .background(.black.opacity(0.72), in: Capsule()).padding(6)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if let caption {
                                Text(caption).font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.88)
                                    .padding(.horizontal, 6).padding(.vertical, 3)
                                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 5))
                                    .padding(6)
                            }
                        }
                        .overlay(shape.strokeBorder(WorkbenchStyle.ice.opacity(selected ? 1 : (hovering ? 0.65 : 0.12)),
                                                    lineWidth: selected ? 2 : 1))
                    Text(asset.filename).font(.callout).lineLimit(1).truncationMode(.middle)
                        .frame(width: 148, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(asset.filename)
                .accessibilityLabel("查看 " + asset.filename)
                .accessibilityValue([caption, selection.selectedIntervals > 0 ? "已选 \(selection.selectedIntervals) 段" : nil]
                    .compactMap { $0 }.joined(separator: "，"))
            if let number = selection.number {
                Label("\(number)", systemImage: "checkmark")
                    .labelStyle(.titleAndIcon).font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.black).padding(.horizontal, 7).frame(height: 24)
                    .background(WorkbenchStyle.ice, in: Capsule()).padding(6)
                    .accessibilityLabel("已选，第\(number)项").allowsHitTesting(false)
            } else {
                Button(action: attach) {
                    Image(systemName: "plus").font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white).frame(width: 26, height: 26)
                        .background(.black.opacity(0.72), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.28)))
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }.padding(2).buttonStyle(.plain).disabled(busy)
                    .accessibilityLabel("选取 " + asset.filename)
                    .help("选取素材或命中区间加入对话")
            }
        }.onHover { hovering = $0 }
    }
}
