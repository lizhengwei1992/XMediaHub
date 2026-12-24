import SwiftUI

struct WorkbenchDirectory: Hashable {
    let sourceID: String
    let folder: String

    func page(in db: CatalogDatabase, after cursor: CatalogAsset?, count: Int) throws -> (rows: [CatalogAsset], more: Bool, folders: [String]) {
        guard count > 0 && count < Int.max else { throw LibraryDataError(message: "目录分页数量无效。") }
        return try db.transaction(readOnly: true) {
            var result = [CatalogAsset]()
            // A revision refresh can span multiple previously loaded pages. Each
            // SQLite cursor query still respects the catalog's 500-row ceiling.
            while result.count <= count {
                try Task.checkCancellation()
                let limit = min(500, count + 1 - result.count)
                let page = try db.assets(sourceID: sourceID, folder: folder, after: result.last ?? cursor, limit: limit)
                result.append(contentsOf: page)
                if page.count < limit { break }
            }
            let children = cursor == nil ? try db.folders(sourceID: sourceID, parent: folder) : []
            return (Array(result.prefix(count)), result.count > count, children)
        }
    }
}
private enum BrowserDisplay: String, CaseIterable { case grid = "网格", map = "地图", timeline = "时间" }

struct WorkbenchBrowser: View {
    @ObservedObject var catalog: WorkbenchCatalog
    @Binding var location: WorkbenchDirectory?
    @Binding var results: [CatalogAsset]?
    var inspect: (CatalogAsset) -> Void
    var backToChat: () -> Void
    @State private var rows: [CatalogAsset] = []
    @State private var loadedDirectory: WorkbenchDirectory?
    @State private var children: [String] = []
    @State private var hasMore = false
    @State private var busy = false
    @State private var issue: String?
    @State private var generation = UUID()
    @State private var mode = BrowserDisplay.grid
    @State private var yearShells = true
    @State private var timelineZoom = 1.0
    @State private var cluster: [CatalogAsset]?
    @State private var clusterSelection: CatalogAsset?
    @State private var showingPeople = false
    private let pageSize = 72
    private var assets: [CatalogAsset] { results ?? rows }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text("素材库").font(.title2.weight(.medium)).padding(.horizontal, 18).padding(.top, 33)
                    .frame(maxWidth: .infinity, alignment: .leading).background(WorkspaceWindowDragArea())
                Button { showingPeople = true } label: {
                    Label("人物", systemImage: "person.2")
                        .font(.system(size: 13, weight: showingPeople ? .semibold : .regular))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).frame(height: 34)
                        .background(.white.opacity(showingPeople ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).padding(.horizontal, 8)
                    .accessibilityAddTraits(showingPeople ? .isSelected : [])
                if results != nil {
                    Button { showingPeople = false } label: {
                        Label("对话中的素材", systemImage: "text.bubble")
                            .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).frame(height: 32)
                            .background(.white.opacity(showingPeople ? 0 : 0.08), in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).padding(.horizontal, 8)
                }
                Text("素材来源").font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 18)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(catalog.sources) { source in
                            WorkbenchFolderRow(catalog: catalog, source: source, folder: "", level: 0, selected: showingPeople ? nil : location) { selected in
                                showingPeople = false; results = nil; location = selected
                            }
                        }
                    }
                }
            }.frame(width: 190).frame(maxHeight: .infinity).background(WorkbenchStyle.surface.opacity(0.45))
            Divider()
            if showingPeople {
                WorkbenchPeopleView(catalog: catalog, inspect: inspect)
            } else {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title).font(.title2.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        if results != nil || location != nil {
                            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer()
                    if results != nil {
                        Button("返回对话", action: backToChat).buttonStyle(.bordered)
                    }
                }.frame(minHeight: 40).background(WorkspaceWindowDragArea())
                if results == nil, let location, let db = catalog.db {
                    PhotoAnalysisEntry(db: db, revision: catalog.revision, busy: catalog.busy,
                                       scope: .init(sourceID: location.sourceID, folder: location.folder))
                        .id(location)
                }
                if results != nil || !assets.isEmpty {
                    Picker("浏览方式", selection: $mode) {
                        ForEach(BrowserDisplay.allCases, id: \.self) { style in Text(style.rawValue).tag(style) }
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 185)
                }
                if let issue {
                    HStack {
                        Text(issue).foregroundStyle(.orange).font(.callout)
                        Button("重试") { Task { await load(reset: true) } }.disabled(busy)
                    }
                }
                if results == nil && location == nil && !catalog.sources.isEmpty {
                    WorkbenchSourceOverview(sources: catalog.sources, sample: catalog.sample, counts: catalog.counts) {
                        location = $0
                    }
                } else if results == nil && location == nil {
                    ContentUnavailableView("选择素材目录", systemImage: "folder", description: Text("从左侧选择一个来源或子目录"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if assets.isEmpty && busy {
                    ProgressView("正在读取目录…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if assets.isEmpty && !children.isEmpty, let location, results == nil {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 250), spacing: 12)], spacing: 12) {
                            ForEach(children, id: \.self) { path in
                                Button { self.location = .init(sourceID: location.sourceID, folder: path) } label: {
                                    Label((path as NSString).lastPathComponent, systemImage: "folder")
                                        .lineLimit(1).truncationMode(.middle)
                                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                                }.help(path)
                            }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if assets.isEmpty {
                    ContentUnavailableView(issue == nil ? "这里还没有素材" : "无法读取素材", systemImage: "photo.on.rectangle",
                                           description: Text(results != nil ? "本次对话没有匹配的素材" : "可在设置中登记目录中的素材"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Group {
                        switch mode {
                        case .grid: grid(assets)
                        case .map: map
                        case .timeline: timeBrowser
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if hasMore && results == nil {
                        Button(busy ? "读取中…" : "加载下一页") { Task { await load(reset: false) } }
                            .disabled(busy)
                    }
                }
            }.padding(.horizontal, 24).padding(.top, 30).padding(.bottom, 16)
            }
        }
        .onChange(of: results) { _, value in if value != nil { showingPeople = false } }
        .task(id: RequestKey(location: location, revision: catalog.revision, fromChat: results != nil, people: showingPeople)) {
            await load(reset: true)
        }
        .sheet(isPresented: Binding(get: { cluster != nil }, set: { if !$0 { cluster = nil } }), onDismiss: {
            if let item = clusterSelection { clusterSelection = nil; inspect(item) }
        }) {
            VStack(alignment: .leading, spacing: 14) {
                HStack { Text("此处的素材 · \(cluster?.count ?? 0)").font(.title3); Spacer(); Button("完成") { cluster = nil }.keyboardShortcut(.cancelAction) }
                ScrollView {
                    LazyVStack {
                        ForEach(cluster ?? []) { item in
                            Button { clusterSelection = item; cluster = nil } label: {
                                HStack {
                                    WorkbenchImage(url: item.thumbnailURL, symbol: item.kind == "video" ? "film" : "photo")
                                        .frame(width: 52, height: 38).clipShape(RoundedRectangle(cornerRadius: 4))
                                    Text(item.filename).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).help(item.relativePath)
                        }
                    }
                }
            }.padding(22).frame(width: 380, height: 360)
        }
    }
    private var title: String {
        if results != nil { return "对话中的素材" }
        guard let location else { return "目录浏览" }
        if location.folder.isEmpty { return catalog.sources.first { $0.id == location.sourceID }?.name ?? "来源" }
        return (location.folder as NSString).lastPathComponent
    }
    private var subtitle: String {
        if let results { return "本条回复的 \(results.count) 份素材" }
        let folder = location.flatMap { item in catalog.sources.first { $0.id == item.sourceID }.map { $0.name + (item.folder.isEmpty ? "" : "/" + item.folder) } } ?? ""
        if rows.isEmpty && !children.isEmpty { return "\(folder)   ·   选择下方 \(children.count) 个子目录查看素材" }
        return "\(folder)   ·   已显示 \(rows.count) 份" + (hasMore ? "，还有更多" : "")
    }
    private func grid(_ assets: [CatalogAsset]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 235), spacing: 13)], spacing: 18) {
                ForEach(assets) { asset in
                    Button { inspect(asset) } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            Color.clear.aspectRatio(1.6, contentMode: .fit)
                                .overlay { WorkbenchImage(url: asset.thumbnailURL, symbol: asset.kind == "video" ? "film" : "photo") }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .bottomTrailing) {
                                    if asset.kind == "video" {
                                        Label(asset.projection.durationLabel, systemImage: "play.fill")
                                            .font(.caption2.monospacedDigit()).labelStyle(.titleAndIcon)
                                            .padding(.horizontal, 5).padding(.vertical, 2).background(.black.opacity(0.67), in: Capsule()).padding(5)
                                    }
                                }
                            Text(asset.filename).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text(asset.captureDay ?? asset.url.pathExtension.uppercased()).font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(.vertical, 6)
        }
    }
    @ViewBuilder private var map: some View {
        let known = assets.map(\.projection).filter { $0.location?.isMappable == true }
        if known.isEmpty {
            ContentUnavailableView("没有已登记的位置", systemImage: "map", description: Text("当前页的 \(assets.count) 份素材均无可展示的坐标"))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("当前页 · \(known.count) 份有位置，\(assets.count - known.count) 份无位置").font(.caption).foregroundStyle(.secondary)
                MediaSpaceMapView(items: known, selectedID: nil, fitRequest: known.count, satellite: false,
                    onSelect: { id in if let a = assets.first(where: { $0.id == id }) { inspect(a) } },
                    onCluster: { ids in let keys = Set(ids); cluster = assets.filter { keys.contains($0.id) } })
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }
    private var timeBrowser: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("时间浏览", selection: $yearShells) {
                Text("年份球壳").tag(true)
                Text("日期列表").tag(false)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 160)
            if yearShells {
                let dated = assets.filter { $0.captureDay != nil }
                let projection = dated.prefix(MediaSpaceSphereRenderer.textureCapacity).map(\.projection)
                if projection.isEmpty {
                    ContentUnavailableView("当前页没有拍摄日期", systemImage: "calendar", description: Text("可在日期列表中查看时间未知的素材"))
                } else {
                    Text("每层球壳代表一年 · 当前页显示 \(projection.count) 份 · 未知日期 \(assets.count - dated.count) 份")
                        .font(.caption).foregroundStyle(.secondary)
                    if dated.count > projection.count {
                        Button("另有 \(dated.count - projection.count) 份有日期的素材，打开日期列表查看全部") { yearShells = false }
                            .buttonStyle(.link)
                    }
                    MediaSpaceGalaxyView(items: projection, selectedID: nil, isPlaying: true, zoom: timelineZoom,
                                         resetRequest: 0, onSelect: { id in
                        if let a = assets.first(where: { $0.id == id }) { inspect(a) }
                    }, onZoom: { timelineZoom = $0 }, loadCover: WorkbenchOrbit.loadCover)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            } else { timeline }
        }
    }
    private var timeline: some View {
        let groups = Dictionary(grouping: assets) { $0.captureDay ?? "" }
        let days = groups.keys.filter { !$0.isEmpty }.sorted(by: >) + (groups[""] == nil ? [] : [""])
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(days, id: \.self) { day in
                    Text(day.isEmpty ? "拍摄日期未知" : day).font(.headline.monospacedDigit()).padding(.top, 10)
                    ForEach(groups[day] ?? []) { a in
                        Button { inspect(a) } label: {
                            HStack(spacing: 12) {
                                WorkbenchImage(url: a.thumbnailURL, symbol: a.kind == "video" ? "film" : "photo")
                                    .frame(width: 56, height: 36).clipShape(RoundedRectangle(cornerRadius: 5))
                                Text(a.filename).lineLimit(1); Spacer(); Text(a.projection.durationLabel).font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Divider()
                }
            }
        }
    }
    private struct RequestKey: Hashable { let location: WorkbenchDirectory?; let revision: Int; let fromChat: Bool; let people: Bool }
    private func load(reset: Bool) async {
        if reset {
            generation = UUID(); issue = nil; busy = false
            if loadedDirectory != location || results != nil || showingPeople {
                loadedDirectory = nil; rows = []; children = []; hasMore = false; timelineZoom = 1
            }
        }
        guard !showingPeople, !busy, let location, results == nil, let db = catalog.db else { return }
        let stamp = generation, cursor = reset ? nil : rows.last, limit = reset ? max(pageSize, rows.count) : pageSize
        busy = true
        defer { if generation == stamp { busy = false } }
        do {
            let page = try await Task.detached { try location.page(in: db, after: cursor, count: limit) }.value
            guard !Task.isCancelled, generation == stamp, self.location == location, results == nil else { return }
            if reset { rows = page.rows; children = page.folders } else { rows.append(contentsOf: page.rows) }
            hasMore = page.more; loadedDirectory = location; issue = nil
        } catch { if generation == stamp { issue = error.localizedDescription } }
    }
}

private struct WorkbenchFolderRow: View {
    @ObservedObject var catalog: WorkbenchCatalog
    let source: CatalogSource
    let folder: String
    let level: Int
    let selected: WorkbenchDirectory?
    let choose: (WorkbenchDirectory) -> Void
    @State private var expanded = false
    @State private var folders: [String] = []
    @State private var readError: String?
    private var location: WorkbenchDirectory { WorkbenchDirectory(sourceID: source.id, folder: folder) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                        .frame(width: 22, height: 28).contentShape(Rectangle())
                }.accessibilityLabel(expanded ? "收起目录" : "展开目录")
                Button {
                    choose(location); expanded = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: level == 0 ? "externaldrive.connected.to.line.below" : "folder")
                            .foregroundStyle(WorkbenchStyle.ice)
                        Text(folder.isEmpty ? source.name : (folder as NSString).lastPathComponent).lineLimit(1)
                        Spacer(minLength: 0)
                    }.font(.system(size: 12)).frame(height: 30).contentShape(Rectangle())
                }.accessibilityAddTraits(selected == location ? .isSelected : []).help(folder.isEmpty ? source.name : folder)
            }.buttonStyle(.plain).padding(.leading, 6 + CGFloat(min(5, level)) * 9)
                .background(.white.opacity(selected == location ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6)).padding(.horizontal, 5)
            if expanded {
                if let readError { Text(readError).font(.caption2).foregroundStyle(.orange) }
                ForEach(folders, id: \.self) { child in
                    WorkbenchFolderRow(catalog: catalog, source: source, folder: child, level: level + 1, selected: selected, choose: choose)
                }
            }
        }.onChange(of: selected, initial: true) { _, selected in
            guard let selected, selected.sourceID == source.id,
                  folder.isEmpty || selected.folder.hasPrefix(folder + "/") else { return }
            expanded = true
        }.task(id: "\(expanded)-\(catalog.revision)") {
            guard expanded, let db = catalog.db else { return }
            do {
                let children = try await Task.detached { try db.folders(sourceID: source.id, parent: folder) }.value
                if !Task.isCancelled { folders = children; readError = nil }
            } catch { if !Task.isCancelled { readError = error.localizedDescription } }
        }
    }
}

struct WorkbenchImage: View {
    let url: URL?
    let symbol: String
    var maxPixel = 420
    var fit = false
    var version: String? = nil
    @State private var image: CGImage?
    private struct Request: Equatable { let url: URL?; let version: String? }
    var body: some View {
        ZStack {
            Rectangle().fill(WorkbenchStyle.surface)
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
            } else {
                Image(systemName: symbol).font(.title3.weight(.light)).foregroundStyle(.secondary)
            }
        }.clipped().task(id: Request(url: url, version: version)) {
            image = nil
            guard let url else { return }
            let decoded = await MediaSpaceImageCache.shared.image(at: url, maxPixel: maxPixel, version: version)
            if !Task.isCancelled { image = decoded }
        }
    }
}
