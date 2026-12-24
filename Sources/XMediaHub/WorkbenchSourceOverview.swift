import SwiftUI

/// The browser's entry page uses only the catalog's existing sample. A
/// source without a sampled cover is still available and may contain media.
struct WorkbenchSourceOverview: View {
    let sources: [CatalogSource]
    let sample: [CatalogAsset]
    let counts: CatalogCounts?
    let choose: (WorkbenchDirectory) -> Void

    private var covers: [String: [URL]] {
        var result: [String: [URL]] = [:]
        for item in sample {
            guard let url = item.thumbnailURL, (result[item.sourceID]?.count ?? 0) < 3 else { continue }
            result[item.sourceID, default: []].append(url)
        }
        return result
    }

    var body: some View {
        let previews = covers
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    Label("\(sources.count) 个来源", systemImage: "externaldrive")
                    if let counts {
                        Label("\(counts.images) 张照片", systemImage: "photo")
                        Label("\(counts.videos) 段视频", systemImage: "film")
                    }
                }.font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 264, maximum: 380), spacing: 18)],
                          alignment: .leading, spacing: 18) {
                    ForEach(sources) { source in
                        SourcePreview(source: source, covers: previews[source.id] ?? []) {
                            choose(WorkbenchDirectory(sourceID: source.id, folder: ""))
                        }
                    }
                }
            }.padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SourcePreview: View {
    let source: CatalogSource
    let covers: [URL]
    let open: () -> Void
    @State private var hovered = false

    private func image(_ url: URL) -> some View {
        Color.clear.overlay { WorkbenchImage(url: url, symbol: "photo") }.clipped()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: open) {
            VStack(spacing: 0) {
                GeometryReader { bounds in
                    if let first = covers.first {
                        HStack(spacing: 2) {
                            image(first).frame(width: bounds.size.width * (covers.count > 1 ? 0.65 : 1))
                            if covers.count > 1 {
                                VStack(spacing: 2) {
                                    ForEach(covers.indices.dropFirst(), id: \.self) { index in image(covers[index]) }
                                }
                            }
                        }
                    } else {
                        Image(systemName: "folder").font(.system(size: 40, weight: .light))
                            .foregroundStyle(WorkbenchStyle.ice)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(WorkbenchStyle.ice.opacity(0.06))
                    }
                }.aspectRatio(1.95, contentMode: .fit).accessibilityHidden(true)
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive").foregroundStyle(WorkbenchStyle.ice)
                    Text(source.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.padding(15)
            }
            .background(WorkbenchStyle.surface).clipShape(shape)
            .overlay(shape.strokeBorder(hovered ? WorkbenchStyle.ice.opacity(0.65) : .white.opacity(0.10)))
            .contentShape(shape)
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityLabel("打开来源 " + source.name).help(source.name)
    }
}
