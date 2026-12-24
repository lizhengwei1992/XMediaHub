import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers

private enum Studio {
    static let background = Color(red: 0.055, green: 0.064, blue: 0.086)
    static let panel = Color(red: 0.074, green: 0.086, blue: 0.114)
    static let raised = Color(red: 0.100, green: 0.114, blue: 0.153)
    static let border = Color.white.opacity(0.085)
    static let text = Color(red: 0.91, green: 0.93, blue: 0.98)
    static let muted = Color(red: 0.56, green: 0.60, blue: 0.69)
    static let purple = Color(red: 0.66, green: 0.61, blue: 1)
    static let cyan = Color(red: 0.41, green: 0.85, blue: 0.83)
}

/// Keep the editor usable on a laptop without increasing the window's minimum
/// size. Only presentation metrics change; playback and selection state stay put.
private struct StudioLayout {
    let size: CGSize
    var narrow: Bool { size.width < 1040 }
    var compact: Bool { size.height < 720 }
    var dense: Bool { size.height < 620 }
    var browserWidth: CGFloat { min(224, max(184, size.width * 0.19)) }
    var inspectorWidth: CGFloat { min(282, max(240, size.width * 0.255)) }
    var gutter: CGFloat { compact || narrow ? 12 : 20 }
    var previewMinimum: CGFloat { dense ? 110 : compact ? 160 : 220 }
    var timelineHeight: CGFloat { dense ? 184 : compact ? 204 : 246 }
    var trayHeight: CGFloat { dense ? 76 : compact ? 86 : 104 }
    var trackHeight: CGFloat { dense ? 42 : compact ? 48 : 54 }
    var rulerHeight: CGFloat { dense ? 24 : 28 }
    var trackViewportHeight: CGFloat { rulerHeight + trackHeight * 2 + 14 }
}

/// The library is an evidence workspace: search selects assets, the timeline selects
/// observations, and the export basket holds immutable source interval references.
struct LibraryDemoView: View {
    @ObservedObject var store: LibraryStore
    var inspectionID: UUID? = nil
    var isWorkspaceActive = true
    @StateObject private var exporter = LibraryMediaExporter()
    @State private var filter = "全部"
    @State private var selectedSegmentID: String?
    @State private var playback: PlaybackRequest?
    @State private var previewing = false
    @State private var mediaURL: URL?
    @State private var locating = false
    @State private var playhead: Double = 0
    @State private var zoom = 1.0
    @State private var timelinePosition = ScrollPosition(x: 0)
    @State private var importing = false
    @State private var showLibraryInfo = false
    @State private var showExportSheet = false
    @State private var note = ""
    @State private var rangeStart = 0.0
    @State private var rangeEnd = 3.0
    @State private var qaApplied = false

    private var visibleResults: [LibraryAssetSearchResult] {
        store.scopedSearchResults.filter { filter == "全部" || $0.asset.kind == ["视频":"video", "图片":"image", "音频":"audio"][filter] }
    }
    private var segments: [LibraryTimelineSegment] { store.selectedAsset.map { store.timelineSegments(for: $0) } ?? [] }
    private var selectedSegment: LibraryTimelineSegment? { segments.first { $0.id == selectedSegmentID } }
    private var hits: [LibraryTimelineSegment] { segments.filter(\.matched) }
    private var hasQuery: Bool { !store.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        GeometryReader { geometry in
            let layout = StudioLayout(size: geometry.size)
            VStack(spacing: 0) {
                topBar(layout)
                HStack(spacing: 0) {
                    mediaBrowser(layout).frame(width: layout.browserWidth)
                    separator
                    editor(layout).frame(maxWidth: .infinity, maxHeight: .infinity)
                    separator
                    inspector.frame(width: layout.inspectorWidth)
                }.frame(maxHeight: .infinity)
                statusBar
            }.frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(Studio.background).foregroundStyle(Studio.text)
        .tint(Studio.purple).preferredColorScheme(.dark)
        .onAppear { note = store.selectedAsset.map { store.note(for: $0) } ?? ""; applyQAQuery(); applyQASelection() }
        .onChange(of: store.selectedAsset) { _, _ in resetAsset() }
        .onChange(of: store.query) { _, _ in selectedSegmentID = nil; qaApplied = false }
        .onChange(of: store.isSearching) { _, searching in
            guard !searching else { return }
            reconcileSearchSelection(); applyQASelection()
        }
        .onChange(of: store.searchResults.map { $0.asset.id }) { _, _ in reconcileSearchSelection() }
        .onChange(of: store.searchSourceID) { _, _ in reconcileSearchSelection() }
        .onChange(of: filter) { _, _ in reconcileSearchSelection() }
        .task(id: store.selectedAsset?.currentVersionID) { await locateSelectedMedia() }
        .task(id: inspectionID) {
            guard inspectionID != nil else { return }
            filter = "全部"
            let assetID = store.selectedAssetID
            await Task.yield()
            await store.prepareSearch()
            guard !Task.isCancelled, store.selectedAssetID == assetID, let first = hits.first else { return }
            selectedSegmentID = first.id
            playhead = Double(first.startMS) / 1000
            if let duration = store.selectedAsset.flatMap({ store.version(for: $0)?.durationMS }), duration > 240_000 {
                zoom = min(64, pow(2, ceil(log2(Double(duration) / 240_000))))
            }
        }
        .onChange(of: isWorkspaceActive) { _, active in
            if !active { previewing = false; playback = nil }
        }
        .alert("操作未完成", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("知道了") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .sheet(isPresented: $showExportSheet) { exportSheet }
    }

    private func topBar(_ layout: StudioLayout) -> some View {
        HStack(spacing: 13) {
            Text("素材工作台").font(.system(size: 14, weight: .semibold))
            if !layout.narrow { Text("浏览、理解与挑选").font(.system(size: 11)).foregroundStyle(Studio.muted) }
            Spacer()
            Button { showLibraryInfo.toggle() } label: { Label("我的资料库", systemImage: "externaldrive").font(.system(size: 11)) }
                .buttonStyle(.plain).foregroundStyle(Studio.muted).popover(isPresented: $showLibraryInfo) { libraryInfo }
            Button { NotificationCenter.default.post(name: .librarySync, object: nil) } label: { Image(systemName: "arrow.triangle.2.circlepath").frame(width: 28, height: 28) }
                .buttonStyle(.plain).foregroundStyle(Studio.muted).help("同步已完成的分析")
            Button { importMedia() } label: { Label(importing ? "登记中…" : "添加素材", systemImage: "plus").font(.system(size: 11, weight: .medium)) }
                .buttonStyle(.bordered).disabled(importing)
            Button { showExportSheet = true } label: {
                Label("导出 \(store.snapshot.selections.count) 个选段", systemImage: "square.and.arrow.up")
                    .font(.system(size: 11, weight: .semibold)).padding(.horizontal, 4)
            }.buttonStyle(.borderedProminent).tint(Studio.purple).foregroundStyle(Studio.background)
                .disabled(store.snapshot.selections.isEmpty && !exporter.isExporting)
        }.padding(.horizontal, layout.gutter).padding(.vertical, layout.compact ? 10 : 14)
            .background(WorkspaceWindowDragArea())
            .background(Studio.panel).overlay(alignment: .bottom) { divider }
    }

    private func mediaBrowser(_ layout: StudioLayout) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("素材", systemImage: "square.grid.2x2").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(visibleResults.count)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Studio.muted)
            }.padding(.horizontal, 15).padding(.top, layout.compact ? 14 : 21).padding(.bottom, 12)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "sparkle.magnifyingglass").foregroundStyle(Studio.purple).padding(.top, 2)
                TextField("描述画面、动作或对白…", text: $store.query, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...3).font(.system(size: 12))
                    .accessibilityIdentifier("schema-search")
                if hasQuery {
                    Button { store.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Studio.muted) }.buttonStyle(.plain)
                }
            }.padding(12).background(Studio.raised, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Studio.purple.opacity(hasQuery ? 0.5 : 0.18), lineWidth: 1))
                .padding(.horizontal, 12)
            HStack(spacing: 5) {
                if store.isSearching { ProgressView().controlSize(.mini) }
                Text(store.searchStatus).font(.system(size: 9)).foregroundStyle(Studio.muted).lineLimit(2)
            }.frame(minHeight: 27, alignment: .leading).padding(.horizontal, 17).padding(.top, 5)
            HStack(spacing: 3) {
                ForEach(["全部", "视频", "图片", "音频"], id: \.self) { item in
                    Button { filter = item } label: {
                        Text(item).font(.system(size: 10, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(filter == item ? Studio.raised : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(filter == item ? Studio.text : Studio.muted)
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 12).padding(.vertical, 11)
            divider
            ScrollView {
                LazyVStack(spacing: 7) {
                    if visibleResults.isEmpty {
                        empty("没有匹配的素材", detail: "换个说法试试，或清空搜索查看全部素材。", icon: "magnifyingglass")
                    }
                    ForEach(visibleResults, id: \.asset.id) { result in mediaRow(result, compact: layout.narrow) }
                }.padding(10)
            }
            HStack(spacing: 7) {
                Circle().fill(Studio.cyan).frame(width: 5, height: 5)
                Text("理解保存在本机 · 原件留在原处").font(.system(size: 9)).foregroundStyle(Studio.muted)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Studio.panel)
    }

    private func mediaRow(_ result: LibraryAssetSearchResult, compact: Bool) -> some View {
        let asset = result.asset
        let selected = store.selectedAssetID == asset.id
        let matches = result.segments.filter(\.matched)
        return Button {
            store.selectedAssetID = asset.id; selectedSegmentID = nil; previewing = false
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    StudioArtwork(asset: asset, snapshot: store.snapshot, fit: false).frame(height: compact ? 84 : 104).clipped()
                    if let duration = store.version(for: asset)?.durationMS {
                        Text(compactTime(duration)).font(.system(size: 9, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 3).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4)).padding(7)
                    }
                    if selected {
                        VStack { HStack { Image(systemName: "checkmark.circle.fill").foregroundStyle(Studio.purple, .black.opacity(0.7)); Spacer() }; Spacer() }.padding(8)
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 7))
                Text(asset.name).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 7) {
                    if hasQuery {
                        let visual = matches.filter { $0.channel == "visual" }.count
                        let audio = matches.filter { $0.channel == "audio" }.count
                        if visual > 0 { Label("\(visual) 画面", systemImage: "viewfinder").foregroundStyle(Studio.purple) }
                        if audio > 0 { Label("\(audio) 语音", systemImage: "waveform").foregroundStyle(Studio.cyan) }
                        if matches.isEmpty { Text(result.wholeAssetMatch ? "摘要相关 · 暂无片段定位" : "相关素材").foregroundStyle(Studio.muted) }
                    } else {
                        Image(systemName: mediaIcon(asset.kind)).foregroundStyle(Studio.muted)
                        Text(asset.isExample ? "示例素材" : "\(result.segments.count) 个理解片段").foregroundStyle(Studio.muted)
                    }
                    Spacer(minLength: 0)
                }.font(.system(size: 9, weight: .medium))
            }.padding(9).background(selected ? Studio.purple.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Studio.purple.opacity(0.5) : .clear, lineWidth: 1))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func editor(_ layout: StudioLayout) -> some View {
        VStack(spacing: 0) {
            if let asset = store.selectedAsset {
                HStack(spacing: 9) {
                    Image(systemName: mediaIcon(asset.kind)).foregroundStyle(Studio.purple)
                    Text(asset.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if !layout.narrow, let version = store.version(for: asset), version.width > 0 {
                        Text("\(version.width) × \(version.height)").font(.system(size: 10, design: .monospaced)).foregroundStyle(Studio.muted)
                    }
                    badge("原件只读", color: Studio.cyan)
                }.padding(.horizontal, layout.gutter).padding(.vertical, layout.compact ? 11 : 17)
                preview(asset).frame(minHeight: layout.previewMinimum, maxHeight: .infinity).padding(.horizontal, layout.gutter)
                HStack {
                    Label(locationLabel(asset), systemImage: "folder").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if locating { Text("连接素材…") }
                    else if mediaURL == nil { Text("原件暂不可用").foregroundStyle(.orange) }
                }.font(.system(size: 9)).foregroundStyle(Studio.muted).padding(.horizontal, layout.gutter).padding(.vertical, layout.compact ? 7 : 11)
                divider
                if asset.kind == "image" { imageSelection(asset).frame(height: layout.dense ? 112 : layout.compact ? 138 : 170) }
                else { timeline(asset, layout: layout).frame(height: layout.timelineHeight) }
            } else {
                empty("每一份素材，都可以被找到", detail: "添加素材，或从左侧选择一份媒体开始。", icon: "sparkles").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            divider
            selectionTray(layout).frame(height: layout.trayHeight)
        }
    }

    private func preview(_ asset: LibraryAsset) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.black)
            if previewing, let mediaURL, asset.kind != "image" {
                NativeMediaPlayer(url: mediaURL, assetID: asset.id, request: playback, onTimeUpdate: { time in
                    if time.isFinite { playhead = time }
                }).id(asset.currentVersionID)
            } else {
                StudioArtwork(asset: asset, snapshot: store.snapshot, fit: true, timeMS: selectedSegment?.target.startMS ?? 0)
                if asset.kind != "image" {
                    Button { startPlayback(asset, start: Double(selectedSegment?.startMS ?? 0) / 1000,
                                           end: selectedSegment.map { Double($0.endMS) / 1000 }) } label: {
                        Image(systemName: "play.fill").font(.system(size: 22)).offset(x: 2)
                            .frame(width: 58, height: 58).background(.black.opacity(0.45), in: Circle())
                            .overlay(Circle().stroke(.white.opacity(0.35), lineWidth: 1))
                    }.buttonStyle(.plain).disabled(mediaURL == nil)
                }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Studio.border, lineWidth: 1))
            .accessibilityIdentifier("studio-preview")
    }

    private func timeline(_ asset: LibraryAsset, layout: StudioLayout) -> some View {
        let duration = max(1, store.version(for: asset)?.durationMS ?? 1)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: layout.narrow ? 6 : 9) {
                Text(layout.narrow ? "时间轴" : "理解时间轴").font(.system(size: 12, weight: .semibold)).fixedSize()
                if hasQuery { badge(layout.narrow ? "\(hits.count) 段" : "\(hits.count) 个相关片段", color: Studio.purple).fixedSize() }
                Spacer()
                Text(compactTime(Int64(max(0, playhead) * 1000))).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Studio.cyan)
                Button { jumpHit(-1, asset: asset) } label: { Image(systemName: "chevron.left").frame(width: 19) }.buttonStyle(.plain).disabled(hits.isEmpty).help("上一个相关片段")
                Button { jumpHit(1, asset: asset) } label: { Image(systemName: "chevron.right").frame(width: 19) }.buttonStyle(.plain).disabled(hits.isEmpty).help("下一个相关片段")
                Rectangle().fill(Studio.border).frame(width: 1, height: 16)
                Button { zoom = max(1, zoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }.buttonStyle(.plain).disabled(zoom <= 1)
                Text("\(Int(zoom))×").font(.system(size: 10, design: .monospaced)).foregroundStyle(Studio.muted).frame(width: 24)
                Button { zoom = min(64, zoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }.buttonStyle(.plain).disabled(zoom >= 64)
            }.padding(.horizontal, layout.gutter).padding(.vertical, layout.dense ? 10 : layout.compact ? 12 : 15)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("时间").frame(height: layout.rulerHeight)
                    Label("画面", systemImage: "viewfinder").foregroundStyle(Studio.purple).frame(height: layout.trackHeight)
                    Label("语音", systemImage: "waveform").foregroundStyle(Studio.cyan).frame(height: layout.trackHeight)
                }.font(.system(size: 10, weight: .medium)).foregroundStyle(Studio.muted).frame(width: layout.narrow ? 48 : 60, alignment: .leading).padding(.leading, layout.gutter)
                GeometryReader { geometry in
                    let width = max(1, geometry.size.width - 16) * zoom
                    ScrollViewReader { _ in
                        ScrollView(.horizontal) {
                            ZStack(alignment: .topLeading) {
                                VStack(spacing: 0) {
                                    ruler(width: width, duration: duration, asset: asset, height: layout.rulerHeight)
                                    timelineTrack("visual", width: width, duration: duration, asset: asset, height: layout.trackHeight)
                                    timelineTrack("audio", width: width, duration: duration, asset: asset, height: layout.trackHeight)
                                }
                                Rectangle().fill(Studio.cyan.opacity(0.9)).frame(width: 1, height: layout.trackViewportHeight - 20)
                                    .overlay(alignment: .top) { Image(systemName: "arrowtriangle.down.fill").font(.system(size: 9)).foregroundStyle(Studio.cyan).offset(y: -2) }
                                    .offset(x: min(width, max(0, playhead * 1000 / Double(duration) * width)), y: 5).allowsHitTesting(false)
                            }.frame(width: width, height: layout.trackViewportHeight - 10).padding(.trailing, 16)
                        }
                        .scrollPosition($timelinePosition)
                        .task(id: "\(selectedSegmentID ?? "")|\(zoom)|\(isWorkspaceActive)|\(geometry.size.width)") {
                            await Task.yield()
                            guard !Task.isCancelled, isWorkspaceActive, let selectedSegment else { return }
                            // Tracks use absolute offsets; scroll by timeline coordinates after
                            // layout, rather than a segment's un-offset layout frame.
                            let midpoint = Double(selectedSegment.startMS + selectedSegment.endMS) / 2
                            let x = midpoint / Double(duration) * width - geometry.size.width / 2
                            timelinePosition.scrollTo(x: min(max(0, width + 16 - geometry.size.width), max(0, x)))
                        }
                    }
                }.frame(height: layout.trackViewportHeight)
            }
            HStack(spacing: 12) {
                legend("相关", color: Studio.purple)
                legend("已选", color: Studio.cyan)
                if !layout.narrow { Text("点击回看 · 勾选收集").lineLimit(1) }
                Spacer(minLength: 0)
                Text("画面为分窗采样").foregroundStyle(Studio.muted.opacity(0.8)).lineLimit(1)
            }.font(.system(size: 9)).foregroundStyle(Studio.muted).padding(.horizontal, layout.gutter).padding(.top, layout.compact ? 7 : 12)
        }.background(Studio.panel.opacity(0.55))
    }

    private func ruler(width: CGFloat, duration: Int64, asset: LibraryAsset, height: CGFloat) -> some View {
        let ticks = max(6, Int(width / 95))
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle()).onTapGesture { point in
                let seconds = min(1, max(0, point.x / width)) * Double(duration) / 1000
                selectedSegmentID = nil; startPlayback(asset, start: seconds, end: nil)
            }
            ForEach(0...ticks, id: \.self) { index in
                let x = CGFloat(index) / CGFloat(ticks) * width
                VStack(alignment: .leading, spacing: 4) {
                    Text(compactTime(Int64(Double(duration) * Double(index) / Double(ticks)))).font(.system(size: 9, design: .monospaced)).foregroundStyle(Studio.muted)
                    Rectangle().fill(Studio.border).frame(width: 1, height: 5)
                }.offset(x: min(x, width - 40), y: 1).allowsHitTesting(false)
            }
        }.frame(width: width, height: height)
    }

    private func timelineTrack(_ channel: String, width: CGFloat, duration: Int64, asset: LibraryAsset, height: CGFloat) -> some View {
        let color = channel == "visual" ? Studio.purple : Studio.cyan
        let items = segments.filter { $0.channel == channel }
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(Studio.raised.opacity(0.6)).frame(height: 42)
            if items.isEmpty {
                Text(channel == "audio" ? "没有可用语音记录" : "没有可用画面记录").font(.system(size: 9)).foregroundStyle(Studio.muted).padding(.leading, 12)
            }
            ForEach(items) { segment in
                let start = Double(segment.target.startMS ?? 0)
                let end = Double(segment.target.endMS ?? segment.target.startMS ?? 0)
                let span = max(3, (end - start) / Double(duration) * width - 1)
                let chosen = selectedSegmentID == segment.id
                let saved = store.isSelected(segment.target)
                Button { openSegment(segment, asset: asset) } label: {
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(color.opacity(chosen ? 0.75 : segment.matched ? 0.49 : hasQuery ? 0.10 : 0.23))
                        if span > 52 {
                            Text(segment.text.replacingOccurrences(of: "\n", with: " "))
                                .font(.system(size: 9, weight: chosen ? .medium : .regular))
                                .foregroundStyle(Studio.text.opacity(hasQuery && !segment.matched && !chosen ? 0.35 : 0.92))
                                .lineLimit(1).padding(.leading, 7).padding(.trailing, span > 52 ? 25 : 5)
                        }
                        if saved, span > 17, span <= 52 {
                            HStack { Spacer(minLength: 0); Image(systemName: "checkmark.circle.fill").font(.system(size: 10)).foregroundStyle(Studio.cyan).padding(.trailing, 4) }
                        }
                        RoundedRectangle(cornerRadius: 4).stroke(chosen ? Color.white : saved ? Studio.cyan : color.opacity(segment.matched ? 0.8 : 0.12), lineWidth: chosen || saved ? 1.5 : 1)
                    }.frame(width: span, height: 36).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .overlay(alignment: .trailing) {
                        if span > 52 {
                            Button { toggleSegment(segment, asset: asset) } label: {
                                Image(systemName: saved ? "checkmark.square.fill" : "square")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(saved ? Studio.cyan : Studio.text.opacity(0.7))
                                    .frame(width: 23, height: 34).background(Studio.panel.opacity(0.2))
                            }.buttonStyle(.plain).help(saved ? "移除选段" : "收集这个片段")
                        }
                    }.id(segment.id)
                    .help(segment.target.rangeLabel + "\n" + segment.text)
                    .offset(x: start / Double(duration) * width)
                    .contextMenu {
                        Button("播放这个片段") { openSegment(segment, asset: asset) }
                        Button(saved ? "从选段中移除" : "加入导出选段") { toggleSegment(segment, asset: asset) }
                    }
            }
        }.frame(width: width, height: height)
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: selectedSegment == nil ? "sparkles" : "slider.horizontal.3").foregroundStyle(Studio.purple)
                Text(selectedSegment == nil ? "素材理解" : "片段属性").font(.system(size: 12, weight: .semibold))
                Spacer()
                if selectedSegment != nil {
                    Button { selectedSegmentID = nil } label: { Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(Studio.muted) }.buttonStyle(.plain).help("返回素材摘要")
                }
            }.padding(20)
            divider
            ScrollView {
                if let asset = store.selectedAsset {
                    VStack(alignment: .leading, spacing: 22) {
                        if let segment = selectedSegment { segmentInspector(segment, asset: asset) }
                        else { summaryInspector(asset) }
                    }.padding(20)
                } else { empty("等待选择素材", detail: "摘要和片段属性会显示在这里。", icon: "sparkles") }
            }
        }.background(Studio.panel)
    }

    private func summaryInspector(_ asset: LibraryAsset) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("ASSET OVERVIEW").font(.system(size: 9, weight: .semibold)).tracking(1.6).foregroundStyle(Studio.purple)
            Text(asset.name).font(.system(size: 15, weight: .semibold)).lineLimit(3).textSelection(.enabled)
            HStack(spacing: 6) {
                badge(asset.kind == "image" ? "图片" : asset.kind == "video" ? "视频" : "音频", color: Studio.muted)
                if let duration = store.version(for: asset)?.durationMS { badge(compactTime(duration), color: Studio.muted) }
                if asset.isExample { badge("示例", color: .orange) }
            }
            divider
            Label("内容摘要", systemImage: "text.alignleft").font(.system(size: 11, weight: .semibold)).foregroundStyle(Studio.purple)
            Text(store.selectedSummary(for: asset).isEmpty ? "这份素材尚无摘要。同步分析结果后，可在这里查看已有理解。" : store.selectedSummary(for: asset))
                .font(.system(size: 12)).lineSpacing(7).foregroundStyle(Studio.text.opacity(0.88)).textSelection(.enabled)
            if hasQuery, hits.isEmpty {
                Label("摘要相关不代表已经定位到具体片段。", systemImage: "info.circle").font(.system(size: 10)).foregroundStyle(Studio.muted).lineSpacing(4)
            }
            divider
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "cursorarrow.click").foregroundStyle(Studio.purple)
                Text(asset.kind == "image" ? "图片可直接预览，并加入导出列表。" : "点击时间轴中的片段，查看画面或语音属性，并收集需要的时刻。")
                    .font(.system(size: 11)).foregroundStyle(Studio.muted).lineSpacing(5)
            }
            DisclosureGroup("我的备注") { noteEditor(asset) }.font(.system(size: 11)).foregroundStyle(Studio.muted)
            if asset.kind != "image" { DisclosureGroup("手动标记区间") { rangeEditor(asset) }.font(.system(size: 11)).foregroundStyle(Studio.muted) }
        }
    }

    private func segmentInspector(_ segment: LibraryTimelineSegment, asset: LibraryAsset) -> some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                badge(segment.channel == "visual" ? "画面理解" : "语音转录", color: segment.channel == "visual" ? Studio.purple : Studio.cyan)
                Spacer()
                if segment.matched { badge("搜索相关", color: Studio.purple) }
            }
            Text(segment.target.rangeLabel).font(.system(size: 18, weight: .medium, design: .monospaced)).tracking(-0.8)
            HStack(spacing: 9) {
                Button { openSegment(segment, asset: asset) } label: { Label("播放片段", systemImage: "play.fill").frame(maxWidth: .infinity) }.buttonStyle(.bordered).disabled(mediaURL == nil)
                Button { toggleSegment(segment, asset: asset) } label: {
                    Label(store.isSelected(segment.target) ? "已收集" : "收集", systemImage: store.isSelected(segment.target) ? "checkmark.circle.fill" : "plus.circle")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).tint(store.isSelected(segment.target) ? Studio.cyan : Studio.purple).foregroundStyle(Studio.background)
            }.font(.system(size: 11, weight: .medium))
            divider
            ForEach(segment.observations) { observation in
                VStack(alignment: .leading, spacing: 9) {
                    Text(store.dimensionName(for: observation)).font(.system(size: 10, weight: .semibold)).foregroundStyle(segment.channel == "visual" ? Studio.purple : Studio.cyan)
                    Text(observation.text).font(.system(size: 12)).lineSpacing(6).textSelection(.enabled)
                }
            }
            divider
            Label(segment.channel == "visual" ? "画面结论来自分窗采样，不代表区间内每一帧。" : "机器语音转录 · 待人工核对", systemImage: "info.circle")
                .font(.system(size: 10)).foregroundStyle(Studio.muted).lineSpacing(4)
            Text("收集只保存原片区间。导出时才生成独立文件。").font(.system(size: 10)).foregroundStyle(Studio.muted).lineSpacing(4)
        }
    }

    private func selectionTray(_ layout: StudioLayout) -> some View {
        VStack(alignment: .leading, spacing: layout.compact ? 6 : 10) {
            HStack {
                Label("待导出选段", systemImage: "square.stack").font(.system(size: 10, weight: .semibold))
                Text("\(store.snapshot.selections.count)").font(.system(size: 10, design: .monospaced)).foregroundStyle(Studio.purple)
                Spacer()
                if !layout.narrow { Text("仅记录区间 · 导出时裁剪").font(.system(size: 9)).foregroundStyle(Studio.muted) }
                Button("查看全部") { showExportSheet = true }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(Studio.purple)
            }
            if store.snapshot.selections.isEmpty {
                Text("在时间轴上选择片段，点击「收集」添加到这里。").font(.system(size: 11)).foregroundStyle(Studio.muted).frame(height: layout.dense ? 29 : layout.compact ? 36 : 47, alignment: .center)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(store.snapshot.selections) { selection in basketChip(selection, compact: layout.compact) }
                    }.padding(.bottom, 3)
                }.scrollIndicators(.hidden)
            }
        }.padding(.horizontal, layout.gutter).padding(.vertical, layout.dense ? 8 : layout.compact ? 10 : 14).background(Studio.panel)
    }

    private func basketChip(_ selection: LibrarySelection, compact: Bool = false) -> some View {
        let target = store.snapshot.targets.first { $0.id == selection.targetID }
        let version = store.snapshot.versions.first { $0.id == target?.versionID }
        let asset = store.snapshot.assets.first { $0.id == version?.assetID }
        return HStack(spacing: 9) {
            Image(systemName: mediaIcon(asset?.kind ?? "video")).foregroundStyle(Studio.purple)
            Button {
                guard let asset, let target else { return }
                store.selectedAssetID = asset.id
                selectedSegmentID = store.timelineSegments(for: asset).first { $0.target.startMS == target.startMS && $0.target.endMS == target.endMS }?.id
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(asset?.name ?? "历史素材").font(.system(size: 10, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(target?.rangeLabel ?? "整个素材").font(.system(size: 9, design: .monospaced)).foregroundStyle(Studio.cyan)
                }.frame(width: 135, alignment: .leading)
            }.buttonStyle(.plain)
            Button { store.removeSelection(selection.id) } label: { Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(Studio.muted) }.buttonStyle(.plain).help("移除选段，不影响原件")
        }.padding(.horizontal, 10).padding(.vertical, compact ? 6 : 9).background(Studio.raised, in: RoundedRectangle(cornerRadius: 7))
    }

    private func imageSelection(_ asset: LibraryAsset) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("图片素材", systemImage: "photo").font(.system(size: 13, weight: .semibold))
            Text("原图直接预览。收集后导出原始文件，不做重编码。").font(.system(size: 11)).foregroundStyle(Studio.muted)
            Button { store.saveWhole(asset: asset) } label: { Label("收集这张图片", systemImage: "plus.circle").font(.system(size: 11)) }.buttonStyle(.bordered)
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var exportSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    Text("导出选段").font(.system(size: 22, weight: .semibold))
                    Text("\(store.snapshot.selections.count) 个源区间 · 保留原始编码").font(.system(size: 12)).foregroundStyle(Studio.muted)
                }
                Spacer()
                Button { showExportSheet = false } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundStyle(Studio.muted) }.buttonStyle(.plain)
            }
            Text("每个选段生成独立文件。视频按关键帧边界无重编码裁剪，起止位置可能有偏差；导出清单会记录请求与实际范围。图片直接复制。")
                .font(.system(size: 12)).lineSpacing(5).foregroundStyle(Studio.muted)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(store.snapshot.selections) { selection in
                        HStack { basketChip(selection); Text(selection.reason).font(.system(size: 10)).lineLimit(2).foregroundStyle(Studio.muted); Spacer(minLength: 0) }
                    }
                }
            }.frame(minHeight: 100, maxHeight: 280).disabled(exporter.isExporting)
            if exporter.isExporting {
                HStack {
                    ProgressView(value: exporter.progress).tint(Studio.purple)
                    Button("取消") { exporter.cancel() }.buttonStyle(.bordered)
                }
            }
            if !exporter.status.isEmpty { Text(exporter.status).font(.system(size: 11)).foregroundStyle(Studio.cyan) }
            if let error = exporter.errorMessage { Text(error).font(.system(size: 11)).foregroundStyle(.orange).textSelection(.enabled) }
            HStack {
                Button("导出引用清单…") { exportReferences() }.buttonStyle(.bordered).disabled(exporter.isExporting || store.snapshot.selections.isEmpty)
                Spacer()
                if let url = exporter.outputURL {
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(.bordered)
                }
                Button(exporter.isExporting ? "正在导出…" : "选择位置并导出…") { exportMedia() }
                    .buttonStyle(.borderedProminent).tint(Studio.purple).foregroundStyle(Studio.background)
                    .disabled(exporter.isExporting || store.snapshot.selections.isEmpty)
            }.font(.system(size: 12))
        }.padding(26).frame(width: 650).background(Studio.panel).preferredColorScheme(.dark)
    }

    private var libraryInfo: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(store.snapshot.name).font(.system(size: 16, weight: .semibold))
            Text("\(store.snapshot.assets.count) 个素材 · \(store.snapshot.observations.count) 条观察").font(.system(size: 12)).foregroundStyle(Studio.muted)
            Text(store.libraryURL.path).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
            ForEach(store.snapshot.sources) { source in Label(source.name, systemImage: "externaldrive").font(.system(size: 11)) }
            Button("在 Finder 中显示资料库") { NSWorkspace.shared.activateFileViewerSelecting([store.libraryURL]) }.buttonStyle(.bordered)
        }.padding(22).frame(width: 350).background(Studio.panel).foregroundStyle(Studio.text)
    }

    private var statusBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.shield").foregroundStyle(Studio.cyan)
            Text(store.statusMessage).lineLimit(1)
            Spacer()
            if exporter.isExporting { ProgressView().controlSize(.mini); Text(exporter.status).lineLimit(1) }
            Text("LOCAL FIRST").tracking(1.2).foregroundStyle(Studio.muted.opacity(0.6))
        }.font(.system(size: 9)).foregroundStyle(Studio.muted).padding(.horizontal, 17).padding(.vertical, 9)
            .background(Studio.background).overlay(alignment: .top) { divider }
    }

    private func noteEditor(_ asset: LibraryAsset) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextEditor(text: $note).font(.system(size: 11)).scrollContentBackground(.hidden).padding(7)
                .frame(height: 90).background(Studio.raised, in: RoundedRectangle(cornerRadius: 7))
            Button("保存备注") { store.saveNote(note, for: asset) }.buttonStyle(.bordered).disabled(note == store.note(for: asset))
        }.padding(.top, 10)
    }
    private func rangeEditor(_ asset: LibraryAsset) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("起点", value: $rangeStart, format: .number.precision(.fractionLength(0...3)))
                Text("—")
                TextField("终点", value: $rangeEnd, format: .number.precision(.fractionLength(0...3)))
                Text("秒")
            }.textFieldStyle(.roundedBorder)
            Button("收集此区间") {
                let duration = Double(store.version(for: asset)?.durationMS ?? 0) / 1000
                guard rangeStart.isFinite, rangeEnd.isFinite, rangeStart >= 0, rangeEnd > rangeStart, rangeEnd <= duration else { store.errorMessage = "请输入素材时长内的有效起止时间。"; return }
                store.saveRange(asset: asset, startMS: Int64((rangeStart * 1000).rounded()), endMS: Int64((rangeEnd * 1000).rounded()), reason: "手动标记")
            }.buttonStyle(.bordered)
        }.padding(.top, 10)
    }
    private var divider: some View { Rectangle().fill(Studio.border).frame(height: 1) }
    private var separator: some View { Rectangle().fill(Studio.border).frame(width: 1) }
    private func badge(_ title: String, color: Color) -> some View {
        Text(title).font(.system(size: 9, weight: .medium)).foregroundStyle(color).padding(.horizontal, 7).padding(.vertical, 4).background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
    }
    private func legend(_ title: String, color: Color) -> some View { HStack(spacing: 4) { RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 6, height: 6); Text(title) } }
    private func empty(_ title: String, detail: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: icon).font(.system(size: 24)).foregroundStyle(Studio.purple)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail).font(.system(size: 11)).foregroundStyle(Studio.muted).lineSpacing(5)
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func mediaIcon(_ kind: String) -> String { kind == "image" ? "photo" : kind == "audio" ? "waveform" : "video" }
    private func compactTime(_ ms: Int64) -> String { LibraryTarget.time(max(0, ms / 1000 * 1000)) }
    private func locationLabel(_ asset: LibraryAsset) -> String {
        guard let location = store.snapshot.locations.first(where: { $0.versionID == asset.currentVersionID }), let source = store.snapshot.sources.first(where: { $0.id == location.sourceID }) else { return "位置待关联" }
        return source.name + " / " + location.relativePath
    }
    private func resetAsset() {
        if !segments.contains(where: { $0.id == selectedSegmentID }) { selectedSegmentID = nil }
        previewing = false; playback = nil; playhead = 0; zoom = 1
        timelinePosition.scrollTo(x: 0)
        mediaURL = nil; note = store.selectedAsset.map { store.note(for: $0) } ?? ""
        rangeStart = 0; rangeEnd = min(3, Double(store.selectedAsset.flatMap { store.version(for: $0)?.durationMS } ?? 3000) / 1000)
    }
    private func locateSelectedMedia() async {
        mediaURL = nil; guard let asset = store.selectedAsset else { return }
        locating = true
        let snapshot = store.snapshot
        let url = await LibraryMediaIO.shared.read { StudioMedia.resolve(asset: asset, snapshot: snapshot) }
        guard !Task.isCancelled, store.selectedAsset?.currentVersionID == asset.currentVersionID else { return }
        mediaURL = url; locating = false
    }
    private func startPlayback(_ asset: LibraryAsset, start: Double, end: Double?) {
        guard mediaURL != nil else { return }
        playhead = start; previewing = true
        playback = PlaybackRequest(assetID: asset.id, seconds: start, endSeconds: end)
    }
    private func openSegment(_ segment: LibraryTimelineSegment, asset: LibraryAsset) {
        if zoom == 1, let duration = store.version(for: asset)?.durationMS, duration > 240_000 {
            zoom = min(64, pow(2, ceil(log2(Double(duration) / 240_000))))
        }
        selectedSegmentID = segment.id
        startPlayback(asset, start: Double(segment.target.startMS ?? 0) / 1000, end: segment.target.endMS.map { Double($0) / 1000 })
    }
    private func toggleSegment(_ segment: LibraryTimelineSegment, asset: LibraryAsset) {
        if store.isSelected(segment.target) {
            let ids = store.snapshot.selections.filter { item in
                guard let target = store.snapshot.targets.first(where: { $0.id == item.targetID }) else { return false }
                return target.versionID == segment.target.versionID && target.kind == segment.target.kind && target.startMS == segment.target.startMS && target.endMS == segment.target.endMS
            }.map(\.id)
            for id in ids { store.removeSelection(id) }
        } else if let observation = segment.observations.first { store.saveSelection(observation) }
        else if let start = segment.target.startMS, let end = segment.target.endMS { store.saveRange(asset: asset, startMS: start, endMS: end, reason: segment.text) }
    }
    private func jumpHit(_ direction: Int, asset: LibraryAsset) {
        guard !hits.isEmpty else { return }
        let current = hits.firstIndex { $0.id == selectedSegmentID }
        let index = current.map { ($0 + direction + hits.count) % hits.count } ?? (direction > 0 ? 0 : hits.count - 1)
        openSegment(hits[index], asset: asset)
    }
    private func reconcileSearchSelection() {
        guard !store.isSearching else { return }
        if !visibleResults.contains(where: { $0.asset.id == store.selectedAssetID }) { store.selectedAssetID = visibleResults.first?.asset.id }
    }
    private func applyQAQuery() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--timeline-query"), args.indices.contains(i + 1) else { return }
        if store.query != args[i + 1] { store.query = args[i + 1] }
    }
    private func applyQASelection() {
        guard !qaApplied, ProcessInfo.processInfo.arguments.contains("--timeline-select-first"), let asset = store.selectedAsset, let segment = hits.first else { return }
        qaApplied = true
        if let duration = store.version(for: asset)?.durationMS, duration > 240_000 {
            zoom = min(64, pow(2, ceil(log2(Double(duration) / 240_000))))
        }
        selectedSegmentID = segment.id; playhead = Double(segment.target.startMS ?? 0) / 1000
        // Capture keeps a decoded still so AppKit's offscreen screenshot includes video pixels.
        _ = asset
    }
    private func importMedia() {
        let panel = NSOpenPanel(); panel.title = "登记素材 · 原件保留原处"; panel.prompt = "添加到资料库"
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = true; panel.allowedContentTypes = [.movie, .image, .audio]
        guard panel.runModal() == .OK else { return }
        importing = true
        Task { await store.importFiles(panel.urls); importing = false }
    }
    private func exportReferences() {
        let panel = NSSavePanel(); panel.title = "导出选段引用清单"; panel.nameFieldStringValue = "XmediaHub-选段清单.json"; panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try store.exportCollection(to: url) } catch { store.errorMessage = error.localizedDescription }
    }
    private func exportMedia() {
        let panel = NSOpenPanel(); panel.title = "选择独立的导出目录"; panel.prompt = "导出到这里"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.directoryURL = LibraryMediaExporter.suggestedDestination(snapshot: store.snapshot)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await exporter.export(snapshot: store.snapshot, libraryURL: store.libraryURL, destinationRoot: url) }
    }
}

private enum StudioMedia {
    static func resolve(asset: LibraryAsset, snapshot: LibrarySnapshot) -> URL? {
        guard let version = snapshot.versions.first(where: { $0.id == asset.currentVersionID && $0.assetID == asset.id }) else { return nil }
        for location in snapshot.locations where location.versionID == version.id && location.available {
            guard let source = snapshot.sources.first(where: { $0.id == location.sourceID }),
                  let url = try? MediaPath.validate(relativePath: location.relativePath, root: URL(fileURLWithPath: source.rootPath), requireSMB: false) else { continue }
            if let fingerprint = version.fingerprint {
                guard (try? MediaVersion.fingerprint(url)) == fingerprint else { continue }
            } else if !asset.isExample { continue }
            return url
        }
        return nil
    }
}

struct StudioArtwork: View {
    let asset: LibraryAsset
    let snapshot: LibrarySnapshot
    let fit: Bool
    var timeMS: Int64 = 0
    @State private var image: NSImage?
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Studio.raised
                if let image {
                    if fit { Image(nsImage: image).resizable().scaledToFit().frame(width: geometry.size.width, height: geometry.size.height).background(.black) }
                    else { Image(nsImage: image).resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height).clipped() }
                } else {
                    Image(systemName: asset.kind == "audio" ? "waveform" : asset.kind == "image" ? "photo" : "video")
                        .font(.system(size: fit ? 48 : 24, weight: .ultraLight)).foregroundStyle(Studio.purple.opacity(0.5))
                }
            }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .task(id: asset.currentVersionID + "|" + String(timeMS)) {
            image = nil
            let resolved = await LibraryMediaIO.shared.read { StudioMedia.resolve(asset: asset, snapshot: snapshot) }
            guard !Task.isCancelled, let resolved else { return }
            if asset.kind == "image" {
                let loaded = await LibraryMediaIO.shared.read { NSImage(contentsOf: resolved) }
                if !Task.isCancelled { image = loaded }
            } else if asset.kind == "video" {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: resolved)); generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: fit ? 1280 : 420, height: fit ? 800 : 280)
                if let frame = try? await generator.image(at: CMTime(value: timeMS, timescale: 1000)), !Task.isCancelled { image = NSImage(cgImage: frame.image, size: .zero) }
            }
        }
    }
}
