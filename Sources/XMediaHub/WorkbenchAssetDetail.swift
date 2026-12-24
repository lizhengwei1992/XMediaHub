import SwiftUI

struct WorkbenchAssetDetail: View {
    let asset: CatalogAsset
    @ObservedObject var catalog: WorkbenchCatalog
    let requestedStart: Int?
    let requestedEnd: Int?
    let addToChat: (Int?, Int?) -> Void
    @ObservedObject var queue: WorkbenchExportQueue
    @Environment(\.dismiss) private var dismiss
    @State private var sourceURL: URL?
    @State private var checked = false
    @State private var readAttempt = 0
    @State private var sourceMessage = ""
    private static let previewIO = LibraryMediaIO(maxConcurrentReads: 2)
    @State private var evidence: [CatalogEvidence] = []
    @State private var selectedEvidence: String?
    @State private var evidenceError: String?
    @State private var people: [CatalogAssetPerson] = []
    @State private var editingPeople = false
    @State private var place: CatalogPlace?
    @State private var start = 0
    @State private var end = 0
    @State private var playhead = 0
    @State private var request: PlaybackRequest?
    @State private var addedText: String?

    private var duration: Int { max(0, Int(((asset.duration ?? 0) * 1000).rounded())) }
    private var isVideo: Bool { asset.kind == "video" }
    private var isClip: Bool { isVideo && end > start && (start > 0 || end != duration) }
    private var clips: [CatalogEvidence] {
        evidence.filter { WorkbenchDetailState.readable($0) && ($0.startMs ?? -1) >= 0 && ($0.endMs ?? 0) > ($0.startMs ?? 0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: isVideo ? "film" : "photo").foregroundStyle(WorkbenchStyle.ice)
                VStack(alignment: .leading, spacing: 5) {
                    Text(asset.filename).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text("\(asset.sourceName) / \(asset.relativePath)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction).accessibilityLabel("关闭素材详情")
            }.padding(18)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ZStack {
                        Color.black
                        if let sourceURL {
                            if isVideo {
                                NativeMediaPlayer(url: sourceURL, assetID: asset.id, request: request) {
                                    if $0.isFinite { playhead = max(0, Int(($0 * 1000).rounded())) }
                                }
                            } else {
                                WorkbenchImage(url: sourceURL, symbol: "photo", maxPixel: 1600, fit: true, version: asset.versionID)
                            }
                        } else {
                            WorkbenchImage(url: asset.thumbnailURL, symbol: isVideo ? "film" : "photo", fit: true)
                            VStack {
                                Spacer()
                                HStack(spacing: 8) {
                                    if !checked { ProgressView().controlSize(.small) }
                                    Text(checked ? sourceMessage : "正在读取原件。若 macOS 询问，请允许访问网络卷。")
                                        .font(.caption)
                                    if checked { Button("重试") { readAttempt += 1 }.buttonStyle(.borderless) }
                                }.padding(9).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)).padding(10)
                            }

                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if isVideo && duration > 0 { timeline.padding(15) }
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(selectedEvidence == nil ? "素材摘要" : "片段属性").font(.headline)
                        if let selected = evidence.first(where: { $0.id == selectedEvidence }) {
                            Text(selected.text).textSelection(.enabled)
                            value("属性", selected.field); value("来源", selected.producer)
                            Button("返回素材摘要") { selectedEvidence = nil }.buttonStyle(.borderless)
                        } else {
                            let summary = WorkbenchDetailState.summary(evidence)
                            if summary?.property.status == "uncertain" { Text("内容待核对").font(.caption).foregroundStyle(.orange) }
                            Text(summary?.text ?? "尚未生成内容摘要").font(.callout).foregroundStyle(summary == nil ? .secondary : .primary)
                            Divider()
                            value("格式", asset.url.pathExtension.uppercased())
                            if let w = asset.width, let h = asset.height { value("画幅", "\(w) × \(h)") }
                            value("大小", asset.projection.byteSizeLabel)
                            value("拍摄日期", asset.captureDay ?? "未登记")
                            peopleProperty
                            if let place {
                                value("拍摄区域 · 近似", place.displayName)
                                Text("来自照片 GPS 与地图区域查询，不代表具体场所或活动。")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            if isVideo { value("时长", asset.projection.durationLabel) }
                            if let latitude = asset.latitude, let longitude = asset.longitude {
                                value("坐标", String(format: "%.4f, %.4f", latitude, longitude))
                            }
                        }
                        if let evidenceError { Text(evidenceError).font(.caption).foregroundStyle(.orange) }
                        if selectedEvidence == nil {
                            let properties = evidence.filter { $0.field != "summary.evidence" && $0.startMs == nil && WorkbenchDetailState.readable($0) }
                            if !properties.isEmpty {
                                Divider()
                                DisclosureGroup("\(isVideo ? "视频" : "图片")理解 · \(properties.count) 项") {
                                    ForEach(properties) { entry in
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(WorkbenchSettingsView.fieldNames[entry.field] ?? entry.field)
                                                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                            Text(entry.text).font(.callout).textSelection(.enabled)
                                            Text((entry.property.status == "uncertain" ? "待核对 · " : "") + entry.producer)
                                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                            if entry.field == "person.face_detection" || entry.field == "person.cluster_membership" {
                                                Text("此为该次分析的候选结果，不同工具的数量可能不同。当前姓名见上方人物标签。")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                        }.padding(.vertical,5)
                                    }
                                }.font(.callout)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(17)
                }.frame(width: 205)
            }
            Divider()
            HStack {
                if let addedText { Text(addedText).foregroundStyle(WorkbenchStyle.ice).font(.caption) }
                Spacer()
                Button {
                    let added = queue.append(asset, from: isClip ? start : nil, to: isClip ? end : nil)
                    addedText = added ? "已加入导出列表" : (queue.error ?? "已在导出列表中")
                } label: {
                    Label("加入导出列表", systemImage: "square.and.arrow.up")
                }.disabled(queue.preparing || (isVideo && duration == 0))
                Button { addToChat(isClip ? start : nil, isClip ? end : nil) } label: {
                    Label(isClip ? "将选段加入对话" : "将素材加入对话", systemImage: "text.bubble")
                }.buttonStyle(.borderedProminent)
            }.padding(15)
        }.frame(width: min(910, (NSScreen.main?.visibleFrame.width ?? 1024) - 80),
                height: min(580, (NSScreen.main?.visibleFrame.height ?? 720) - 95))
            .background(WorkspaceTheme.background)
            .task(id: readAttempt) { await load() }
    }
    private func value(_ label: String, _ content: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(content).font(.callout).textSelection(.enabled)
        }
    }
    private var peopleProperty: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("人物").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("编辑") { editingPeople = true }.buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("asset.people.edit")
            }
            if people.isEmpty {
                Text("暂无人物标签").font(.callout).foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { ForEach(people) { person in personChip(person) } }
                    VStack(alignment: .leading, spacing: 6) { ForEach(people) { person in personChip(person) } }
                }
            }
        }.popover(isPresented: $editingPeople, arrowEdge: .leading) {
            AssetPeopleEditor(catalog: catalog, versionID: asset.versionID, current: people) {
                guard let db = catalog.db else { return }
                do {
                    let version = asset.versionID
                    let updated = try await Task.detached { try db.assetPeople(versionID: version) }.value
                    guard catalog.db === db else { return }
                    people = updated
                } catch { evidenceError = error.localizedDescription }
            }
        }
    }
    private func personChip(_ person: CatalogAssetPerson) -> some View {
        Button { editingPeople = true } label: {
            Label(person.name + (person.isAutomatic ? " · 自动" : ""), systemImage: "person.crop.circle")
                .font(.callout).padding(.horizontal, 9).padding(.vertical, 6)
                .background(WorkbenchStyle.ice.opacity(0.09), in: Capsule())
        }.buttonStyle(.plain).accessibilityLabel("编辑人物：" + person.name + (person.isAutomatic ? "，自动关联" : ""))
    }
    private var timeline: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("片段时间轴").font(.caption.weight(.semibold))
                Spacer()
                Text("\(LibraryTarget.time(Int64(start))) – \(LibraryTarget.time(Int64(end)))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            GeometryReader { g in
                let w = g.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.13)).frame(height: 9)
                    Rectangle().fill(WorkbenchStyle.ice.opacity(0.40)).frame(width: max(1, w * CGFloat(end-start) / CGFloat(duration)), height: 9)
                        .offset(x: w * CGFloat(start) / CGFloat(duration))
                    ForEach(clips) { clip in
                        let a = min(duration, max(0, clip.startMs ?? 0)), b = min(duration, max(a, clip.endMs ?? a))
                        RoundedRectangle(cornerRadius: 2).fill(WorkspaceTheme.violet)
                            .frame(width: max(3, w * CGFloat(b-a) / CGFloat(duration)), height: 12)
                            .offset(x: w * CGFloat(a) / CGFloat(duration)).allowsHitTesting(false)
                    }
                    Rectangle().fill(.white).frame(width: 2, height: 16)
                        .offset(x: w * CGFloat(min(duration, playhead)) / CGFloat(duration)).allowsHitTesting(false)
                }.contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { point in
                    guard sourceURL != nil else { return }
                    let ms = min(duration-1, max(0, Int(point.location.x / max(1, w) * CGFloat(duration))))
                    if let clip = clips.first(where: { ($0.startMs ?? 0) <= ms && ($0.endMs ?? 0) > ms }) {
                        select(clip)
                    } else { play(ms, to: nil) }
                })
            }.frame(height: 17)
            if !clips.isEmpty {
                ScrollView(.horizontal) {
                    HStack { ForEach(clips) { clip in
                        Button("\(LibraryTarget.time(Int64(clip.startMs ?? 0))) · \(clip.field)") { select(clip) }.controlSize(.small)
                    } }
                }
            }
            HStack {
                Button("标记起点") { start = playhead; selectedEvidence = nil; addedText = nil; request = nil }
                    .disabled(!WorkbenchDetailState.canMarkStart(playhead, end: end, available: sourceURL != nil))
                    .help("将播放位置设为起点，需早于终点")
                Button("标记终点") { end = playhead; selectedEvidence = nil; addedText = nil; request = nil }
                    .disabled(!WorkbenchDetailState.canMarkEnd(playhead, start: start, duration: duration, available: sourceURL != nil))
                    .help("将播放位置设为终点，需晚于起点")
                Button("整段") { start = 0; end = duration; selectedEvidence = nil; addedText = nil; request = nil }
                Spacer(); Button { play(start, to: end) } label: { Label("试看选段", systemImage: "play") }.disabled(sourceURL == nil)
            }.controlSize(.small)
        }
    }
    private func play(_ from: Int, to: Int?) {
        playhead = from
        request = PlaybackRequest(assetID: asset.id, seconds: Double(from) / 1000, endSeconds: to.map { Double($0)/1000 })
    }
    private func select(_ clip: CatalogEvidence) {
        guard let a = clip.startMs, let b = clip.endMs, a >= 0, a < b, b <= duration else { return }
        start = a; end = b; selectedEvidence = clip.id; addedText = nil
        if sourceURL != nil { play(a, to: b) }
    }
    private func load() async {
        sourceURL = nil; checked = false
        if readAttempt == 0 {
            start = 0; end = duration
            if let a = requestedStart, let b = requestedEnd, a >= 0, b > a, b <= duration {
                start = a; end = b
            }
        }
        guard let db = catalog.db else { sourceMessage = "资料库尚未打开"; checked = true; return }
        let target = asset
        do {
            let details = try await Task.detached {
                (try db.evidence(asset: target),try db.assetPeople(versionID:target.versionID),try db.place(forVersionID:target.versionID))
            }.value
            guard !Task.isCancelled else { return }
            evidence = details.0; people = details.1; place = details.2; evidenceError = nil
            if start == requestedStart, end == requestedEnd {
                selectedEvidence = clips.first { $0.startMs == start && $0.endMs == end }?.id
            }
        } catch { evidenceError = error.localizedDescription }
        // A stalled SMB read or system permission prompt may retain an I/O worker.
        // Local catalog evidence and the cached cover stay usable while awaiting it.
        let resolution: (URL?, String)? = await Self.previewIO.read(timeout: 10) {
            do { return try WorkbenchDetailState.resolve(target, in: db) } catch { return (nil, error.localizedDescription) }
        }
        guard !Task.isCancelled else { return }
        sourceURL = resolution?.0
        sourceMessage = resolution?.1 ?? "等待原件超时。请检查网络卷连接和访问权限。"
        checked = true
        if sourceURL != nil, start == requestedStart, end == requestedEnd { play(start, to: end) }
    }
}

/// Asset labels are deliberately independent of face-reference enrollment.
/// Tagging a back view must not train a face identity.
private struct AssetPeopleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var catalog: WorkbenchCatalog
    let versionID: String
    let current: [CatalogAssetPerson]
    var didChange: () async -> Void
    @State private var choices: [CatalogPerson] = []
    @State private var selected = Set<String>()
    @State private var initial = Set<String>()
    @State private var newName = ""
    @State private var loading = true
    @State private var saving = false
    @State private var loaded = false
    @State private var issue: String?
    private var cleanName: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("素材中的人物").font(.headline)
            Text("选择这份素材包含的人，随时可以修改。")
                .font(.callout).foregroundStyle(.secondary)
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(choices) { person in
                            Toggle(person.name, isOn: Binding(get: { selected.contains(person.id) }, set: { value in
                                if value { selected.insert(person.id) } else { selected.remove(person.id) }
                            })).toggleStyle(.checkbox).disabled(saving)
                                .accessibilityIdentifier("asset.people.choice." + person.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                }.frame(maxHeight: 220)
                TextField("也可以输入新名字", text: $newName).textFieldStyle(.roundedBorder)
                    .disabled(saving).onSubmit { save() }
                    .accessibilityIdentifier("asset.people.new-name")
            }
            if let issue { Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("保存") { save() }.buttonStyle(.borderedProminent).disabled(!loaded || saving || (initial == selected && cleanName.isEmpty))
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("asset.people.save")
            }
        }.padding(20).frame(width: 310).background(WorkbenchStyle.rail)
            .interactiveDismissDisabled(saving).task { await load() }
    }

    @MainActor private func load() async {
        guard let db = catalog.db else { loading = false; return }
        let version = versionID
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                (try db.namedPeople(), try db.assetPeople(versionID: version))
            }.value
            guard !Task.isCancelled, catalog.db === db else { return }
            choices = result.0
            initial = Set(result.1.map(\.id)); selected = initial; loaded = true
        } catch { issue = error.localizedDescription }
        loading = false
    }

    private func save() {
        guard loaded, !saving, (initial != selected || !cleanName.isEmpty), let db = catalog.db else { return }
        saving = true; issue = nil
        let version = versionID, before = initial, after = selected, name = cleanName
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try db.updateAssetPeople(versionID: version, before: before, after: after, newName: name)
                }.value
                guard catalog.db === db else { dismiss(); return }
                await catalog.refreshChanges(); await didChange(); dismiss()
            } catch { issue = error.localizedDescription }
            saving = false
        }
    }
}
