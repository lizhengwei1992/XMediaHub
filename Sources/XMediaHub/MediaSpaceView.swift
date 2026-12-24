import SwiftUI
import AppKit
import AVKit
import ImageIO

/// A read-only projection of the metadata experiment; browsing never starts analysis.
struct MediaSpaceView: View {
    @ObservedObject var store: MediaSpaceStore
    @State private var perspective = Self.initialPerspective
    @State private var query = ""
    @State private var locationFilter = "all"
    @State private var selectedMonth = "all"
    @State private var selectedYear = "all"
    @State private var clusterIDs: Set<String>?
    @State private var fitRequest = 0
    @State private var satellite = false
    @State private var mapEnabled = true
    @State private var showInspector = Self.initialPerspective != "time"
    @State private var timePresentation = "galaxy"
    @State private var galaxyRunning = true
    @State private var galaxyZoom = 1.0
    @State private var galaxyResetRequest = 0
    @State private var galaxyShowsFilmstrip = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static var initialPerspective: String {
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--media-space-view"), args.indices.contains(index + 1),
           ["map", "time"].contains(args[index + 1]) { return args[index + 1] }
        return "map"
    }
    private var locatedCount: Int { store.items.filter { $0.location?.isMappable == true }.count }
    private var years: [String] { Array(Set(store.items.compactMap { $0.dayKey.map { String($0.prefix(4)) } }).sorted().reversed()) }
    private var months: [String] {
        Array(Set(store.items.compactMap { item -> String? in
            guard let day = item.dayKey, selectedYear == "all" || day.hasPrefix(selectedYear) else { return nil }
            return String(day.prefix(7))
        }).sorted().reversed())
    }
    private var filtered: [MediaSpaceItem] {
        store.sortedItems.filter { item in
            (query.isEmpty || item.filename.localizedCaseInsensitiveContains(query) || item.relativePath.localizedCaseInsensitiveContains(query)) &&
            (locationFilter == "all" || (locationFilter == "located" ? item.location?.isMappable == true : item.location?.isMappable != true)) &&
            (selectedYear == "all" || item.dayKey?.hasPrefix(selectedYear) == true) &&
            (selectedMonth == "all" || (selectedMonth == "unknown" ? item.captureTime?.dayKey == nil : item.captureTime?.dayKey?.hasPrefix(selectedMonth) == true))
        }
    }
    private var visible: [MediaSpaceItem] {
        guard let clusterIDs else { return filtered }
        return filtered.filter { clusterIDs.contains($0.id) }
    }
    private var undatedCount: Int {
        store.items.filter { item in
            item.dayKey == nil &&
            (query.isEmpty || item.filename.localizedCaseInsensitiveContains(query) || item.relativePath.localizedCaseInsensitiveContains(query)) &&
            (locationFilter == "all" || (locationFilter == "located" ? item.location?.isMappable == true : item.location?.isMappable != true))
        }.count
    }
    private var isSphereView: Bool { perspective == "time" && timePresentation == "galaxy" }
    private var visibleYearCount: Int { Set(visible.compactMap { $0.dayKey.map { String($0.prefix(4)) } }).count }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                header
                if store.isLoading && store.items.isEmpty {
                    Spacer(); ProgressView("正在读取素材索引…"); Spacer()
                } else if store.items.isEmpty {
                    ContentUnavailableView("素材空间尚未准备好", systemImage: "square.stack.3d.up",
                        description: Text(store.error ?? "导入元数据索引后，可以按时间和地点浏览素材。"))
                } else {
                    controls
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            if perspective == "map" { mapArea }
                            else { timeArea }
                            if perspective != "time" || timePresentation != "galaxy" || galaxyShowsFilmstrip || selectedMonth == "unknown" {
                                filmstrip
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        if showInspector, geometry.size.width >= 720 {
                            Rectangle().fill(WorkspaceTheme.border).frame(width: 1)
                            inspector.frame(width: geometry.size.width < 1050 ? 270 : 310)
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { showInspector && geometry.size.width < 720 },
                set: { if !$0 { showInspector = false } }
            )) {
                inspector.frame(width: 360, height: min(600, max(300, geometry.size.height * 0.85)))
            }
        }
        .background(WorkspaceTheme.background).foregroundStyle(WorkspaceTheme.text)
        .tint(WorkspaceTheme.mint)
        .onChange(of: query) { _, _ in clusterIDs = nil }
        .onChange(of: locationFilter) { _, _ in clusterIDs = nil }
        .onChange(of: selectedMonth) { _, _ in clusterIDs = nil }
        .onChange(of: visible.map(\.id)) { _, ids in reconcileSelection(ids) }
        .onAppear { reconcileSelection(visible.map(\.id)) }
    }

    private func reconcileSelection(_ ids: [String]) {
        if let selected = store.selectedID, ids.contains(selected) { return }
        store.selectedID = ids.first
    }

    private var header: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("素材空间").font(.system(size: 20, weight: .semibold))
                Text("沿着时间与地点，重新遇见每个瞬间。")
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(store.items.count) 份素材").font(.system(size: 15, weight: .medium)).monospacedDigit()
                Text("元数据实验 · 原件只读").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            }
            Button { showInspector.toggle() } label: { Image(systemName: "sidebar.right").frame(width: 30, height: 30) }
                .buttonStyle(.plain).help("显示或收起素材详情")
                .accessibilityIdentifier("media-space-inspector-toggle")
        }.padding(.horizontal, 24).padding(.vertical, isSphereView ? 13 : 18)
            .background(WorkspaceWindowDragArea())
            .overlay(alignment: .bottom) { WorkspaceTheme.border.frame(height: 1) }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                HStack(spacing: 3) {
                    modeButton("地点", icon: "map", value: "map")
                    modeButton("时间", icon: "clock", value: "time")
                }.padding(3).background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 9))
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceTheme.muted)
                    TextField("筛选文件名或目录", text: $query).textFieldStyle(.plain)
                        .accessibilityIdentifier("media-space-filter")
                    if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
                }.font(.system(size: 12)).padding(10)
                    .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 8))
                Picker("月份", selection: $selectedMonth) {
                    Text("全部日期").tag("all")
                    ForEach(months, id: \.self) { Text($0).tag($0) }
                    if selectedYear == "all" { Text("时间未知").tag("unknown") }
                }.labelsHidden().frame(width: 125).accessibilityLabel("按拍摄月份筛选")
            }
            HStack(spacing: 8) {
                filterButton("全部 \(store.items.count)", value: "all")
                filterButton("有地点 \(locatedCount)", value: "located")
                filterButton("地点未知 / 待核验 \(store.items.count - locatedCount)", value: "unknown")
                Spacer(minLength: 4)
                if clusterIDs != nil {
                    Button { clusterIDs = nil } label: { Label("退出集合", systemImage: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.mint)
                }
                Text("\(visible.count) 个结果").foregroundStyle(WorkspaceTheme.muted).monospacedDigit()
            }.font(.system(size: 11))
        }.padding(.horizontal, 22).padding(.vertical, isSphereView ? 10 : 14)
    }

    private func modeButton(_ title: String, icon: String, value: String) -> some View {
        Button {
            perspective = value
            if value == "time" && timePresentation == "galaxy" { showInspector = false }
            if value == "map" { selectedYear = "all"; clusterIDs = nil }
        } label: {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 15).padding(.vertical, 8)
                .foregroundStyle(perspective == value ? WorkspaceTheme.mint : WorkspaceTheme.muted)
                .background(perspective == value ? WorkspaceTheme.background : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).accessibilityIdentifier("media-space-" + value)
            .accessibilityAddTraits(perspective == value ? .isSelected : [])
    }
    private func filterButton(_ title: String, value: String) -> some View {
        Button { locationFilter = value } label: {
            Text(title).padding(.horizontal, 10).padding(.vertical, 6)
                .foregroundStyle(locationFilter == value ? WorkspaceTheme.mint : WorkspaceTheme.muted)
                .background(locationFilter == value ? WorkspaceTheme.mint.opacity(0.1) : .clear, in: Capsule())
        }.buttonStyle(.plain).accessibilityIdentifier("media-space-location-" + value)
    }

    private var mapArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("拍摄地点", systemImage: "location.circle").font(.system(size: 12, weight: .medium))
                Spacer()
                Toggle("联网底图", isOn: $mapEnabled).toggleStyle(.checkbox).font(.system(size: 11))
                if mapEnabled {
                    Button { satellite.toggle() } label: { Image(systemName: satellite ? "map" : "globe.americas") }
                        .buttonStyle(.plain).help(satellite ? "标准地图" : "卫星地图")
                    Button { fitRequest += 1; clusterIDs = nil } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .buttonStyle(.plain).help("显示全部拍摄点")
                }
            }.padding(.horizontal, 14).frame(height: 39).background(WorkspaceTheme.panel)
            if locationFilter == "unknown" || filtered.allSatisfy({ $0.location?.isMappable != true }) {
                ContentUnavailableView("这些素材没有可用坐标", systemImage: "location.slash",
                    description: Text("仍可在下方查看素材，或切换时间视角。不会根据画面猜测拍摄地点。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if mapEnabled {
                MediaSpaceMapView(store: store, items: filtered, selectedID: store.selectedID,
                                  fitRequest: fitRequest, satellite: satellite,
                                  onSelect: { store.selectedID = $0; showInspector = true },
                                  onCluster: { ids in clusterIDs = Set(ids); store.selectedID = ids.first; showInspector = true })
                    .accessibilityIdentifier("media-space-native-map")
            } else {
                ContentUnavailableView("联网底图已关闭", systemImage: "map",
                    description: Text("下方的素材与已有坐标仍可浏览。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text(mapEnabled ? "Apple 地图按需加载当前视口；未批量查询地名。点选叠卡查看该地点集合。" : "地图关闭时不创建地图视图；已有时间与坐标来自本机索引。")
                .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 7)
                .background(WorkspaceTheme.panel)
        }.clipShape(RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 18)
    }

    private var timeArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: timePresentation == "galaxy" ? "globe" : "clock").foregroundStyle(WorkspaceTheme.mint)
                    Text(timePresentation == "galaxy" ? "时间球体" : "时间回放")
                        .font(.system(size: 13, weight: .semibold))
                    if timePresentation == "galaxy" {
                        Text("CHRONOS").font(.system(size: 8, weight: .medium, design: .monospaced))
                            .tracking(2).foregroundStyle(WorkspaceTheme.muted)
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 2) {
                    timeStyleButton("3D 球壳", value: "galaxy", icon: "globe")
                    timeStyleButton("日期列表", value: "list", icon: "list.bullet")
                }.padding(3).background(WorkspaceTheme.background.opacity(0.7), in: Capsule())
            }.padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color(red: 0.035, green: 0.043, blue: 0.075))
            if timePresentation == "galaxy" { galaxyArea }
            else { chronologicalTimeArea }
        }.clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(LinearGradient(
                colors: [WorkspaceTheme.mint.opacity(0.24), WorkspaceTheme.violet.opacity(0.06), WorkspaceTheme.violet.opacity(0.2)],
                startPoint: .topLeading, endPoint: .bottomTrailing)).allowsHitTesting(false))
            .padding(.horizontal, 16).padding(.bottom, 12)
    }

    private func timeStyleButton(_ title: String, value: String, icon: String) -> some View {
        Button { timePresentation = value } label: {
            Label(title, systemImage: icon).font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .foregroundStyle(timePresentation == value ? WorkspaceTheme.text : WorkspaceTheme.muted)
                .background(timePresentation == value ? WorkspaceTheme.violet.opacity(0.18) : .clear, in: Capsule())
        }.buttonStyle(.plain).accessibilityIdentifier("media-space-time-" + value)
            .accessibilityAddTraits(timePresentation == value ? .isSelected : [])
    }

    private var galaxyArea: some View {
        ZStack {
            if visible.contains(where: { $0.dayKey != nil }) {
                MediaSpaceGalaxyView(store: store, items: visible, selectedID: showInspector ? store.selectedID : nil,
                                     isPlaying: galaxyRunning && !reduceMotion && scenePhase == .active,
                                     zoom: galaxyZoom, resetRequest: galaxyResetRequest,
                                     onSelect: { id in
                                         galaxyRunning = false; store.selectedID = id; showInspector = true
                                     }, onZoom: { galaxyZoom = $0 })
                    .accessibilityIdentifier("media-space-galaxy")
            } else {
                ContentUnavailableView(selectedMonth == "unknown" ? "这些记忆还没有年份" : "没有符合条件的时间记录",
                    systemImage: "sparkles", description: Text("可以在下方查看素材。保留未知日期，不把它们放进任意一年。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            VStack(spacing: 0) {
            HStack(spacing: 8) {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        galaxyYearButton("全部年份", value: "all")
                        ForEach(years, id: \.self) { galaxyYearButton($0, value: $0) }
                    }
                }.scrollIndicators(.hidden)
                let unknown = undatedCount
                if unknown > 0 {
                    Button {
                        selectedYear = "all"; selectedMonth = selectedMonth == "unknown" ? "all" : "unknown"
                        clusterIDs = nil
                    } label: {
                        Label("未定年 \(unknown)", systemImage: "questionmark.circle")
                            .font(.system(size: 10)).foregroundStyle(selectedMonth == "unknown" ? WorkspaceTheme.mint : WorkspaceTheme.muted)
                    }.buttonStyle(.plain).accessibilityIdentifier("media-space-galaxy-undated")
                }
            }.padding(.horizontal, 14).padding(.vertical, 10)
                .background(LinearGradient(colors: [.black.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom))
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(selectedYear == "all" ? "每一年，都是记忆的一层。" : "\(selectedYear) · 这一年的瞬间")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(WorkspaceTheme.text.opacity(0.85))
                    Text("\(visibleYearCount) 层年份 · \(visible.filter { $0.dayKey != nil }.count) 份记忆")
                        .font(.system(size: 9, design: .monospaced)).foregroundStyle(WorkspaceTheme.muted)
                }
                Spacer()
            }.padding(.horizontal, 23).padding(.top, 8).allowsHitTesting(false)
            Spacer(minLength: 0)
            HStack {
                Text("拖动旋转 · 滚轮 / 双指缩放 · 点选查看")
                    .font(.system(size: 9)).foregroundStyle(WorkspaceTheme.muted)
                Spacer(minLength: 0)
                Text("内层更早 · 外层更近").font(.system(size: 9)).foregroundStyle(WorkspaceTheme.muted)
            }.padding(.horizontal, 23).padding(.bottom, 10).allowsHitTesting(false)
            HStack(spacing: 10) {
                Button { galaxyRunning.toggle() } label: {
                    Label(reduceMotion ? "减少动态效果" : (galaxyRunning ? "暂停旋转" : "自动旋转"),
                          systemImage: galaxyRunning && !reduceMotion ? "pause.fill" : "play.fill")
                }.buttonStyle(.plain).disabled(reduceMotion).accessibilityIdentifier("media-space-galaxy-play")
                Text("球面位置为浏览布局")
                    .font(.system(size: 9)).foregroundStyle(WorkspaceTheme.muted).lineLimit(1)
                Spacer(minLength: 8)
                Button { galaxyShowsFilmstrip.toggle() } label: { Image(systemName: "rectangle.stack") }
                    .buttonStyle(.plain).foregroundStyle(galaxyShowsFilmstrip ? WorkspaceTheme.mint : WorkspaceTheme.muted)
                    .help(galaxyShowsFilmstrip ? "收起底部胶片" : "显示底部胶片")
                    .accessibilityLabel("切换底部胶片").accessibilityIdentifier("media-space-galaxy-filmstrip")
                Button { galaxyZoom = max(0.55, galaxyZoom / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                    .buttonStyle(.plain).accessibilityLabel("缩小星系").accessibilityIdentifier("media-space-galaxy-zoom-out")
                Text("\(Int((galaxyZoom * 100).rounded()))%")
                    .monospacedDigit().frame(width: 35).foregroundStyle(WorkspaceTheme.muted)
                Button { galaxyZoom = min(4, galaxyZoom * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                    .buttonStyle(.plain).accessibilityLabel("放大星系").accessibilityIdentifier("media-space-galaxy-zoom-in")
                Button {
                    galaxyZoom = 1; galaxyResetRequest += 1
                } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .buttonStyle(.plain).accessibilityLabel("复位星系视角").accessibilityIdentifier("media-space-galaxy-reset")
            }.font(.system(size: 10)).padding(.horizontal, 14).frame(height: 39)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(WorkspaceTheme.border).allowsHitTesting(false))
                .padding(.horizontal, 14).padding(.bottom, 12)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.018, green: 0.025, blue: 0.048))
    }

    private func galaxyYearButton(_ title: String, value: String) -> some View {
        Button {
            selectedMonth = "all"; clusterIDs = nil; selectedYear = value
            galaxyZoom = 1; galaxyResetRequest += 1
        } label: {
            Text(title).font(.system(size: 10, weight: .medium, design: .monospaced))
                .padding(.horizontal, 9).padding(.vertical, 5)
                .foregroundStyle(selectedYear == value && selectedMonth != "unknown" ? WorkspaceTheme.mint : WorkspaceTheme.muted)
                .background(selectedYear == value && selectedMonth != "unknown" ? WorkspaceTheme.mint.opacity(0.1) : .clear, in: Capsule())
        }.buttonStyle(.plain).accessibilityIdentifier("media-space-galaxy-year-" + value)
    }

    private var chronologicalTimeArea: some View {
        let ids = Set(visible.map(\.id))
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                yearNavigation
                HStack {
                    Label("拍摄当地日期", systemImage: "calendar").font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text("日期来自元数据 · 不补造未知时区").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                }.padding(.horizontal, 18).padding(.vertical, 12)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(store.dayGroups) { group in
                            let count = group.items.filter { ids.contains($0.id) }.count
                            if count > 0 {
                                Button { proxy.scrollTo("timeline-day-" + group.id, anchor: .top) } label: {
                                    VStack(spacing: 5) {
                                        Text(group.date.map { String($0.suffix(5)).replacingOccurrences(of: "-", with: ".") } ?? "未知")
                                            .font(.system(size: 10, design: .monospaced))
                                        Rectangle().fill(store.selectedItem?.dayKey == group.date ? WorkspaceTheme.mint : WorkspaceTheme.border)
                                            .frame(width: 1, height: store.selectedItem?.dayKey == group.date ? 14 : 8)
                                    }.frame(width: 61, height: 34, alignment: .bottom)
                                        .foregroundStyle(store.selectedItem?.dayKey == group.date ? WorkspaceTheme.mint : WorkspaceTheme.muted)
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).help("\(group.title) · \(count) 份素材")
                            }
                        }
                    }.padding(.horizontal, 18)
                }.frame(height: 42)
                    .overlay(alignment: .bottom) { WorkspaceTheme.border.frame(height: 1) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(store.dayGroups) { group in
                            let items = group.items.filter { ids.contains($0.id) }
                            if !items.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    HStack(spacing: 10) {
                                        Circle().fill(WorkspaceTheme.mint).frame(width: 7, height: 7)
                                        Text(group.title).font(.system(size: 18, weight: .medium, design: .monospaced))
                                        Rectangle().fill(WorkspaceTheme.border).frame(height: 1)
                                        Text("\(items.count) 份").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                                    }
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 210), spacing: 12)], spacing: 14) {
                                        ForEach(items) { item in
                                            assetCard(item, compact: false).id(item.id)
                                        }
                                    }
                                }.id("timeline-day-" + group.id)
                            }
                        }
                        if visible.isEmpty {
                            ContentUnavailableView("没有符合筛选的素材", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }.padding(.horizontal, 18).padding(.bottom, 20)
                }
            }
            .onChange(of: store.selectedID) { _, id in
                guard let id, ids.contains(id) else { return }
                proxy.scrollTo(id, anchor: .center)
            }
        }.background(WorkspaceTheme.panel.opacity(0.4))
    }

    private var yearNavigation: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text(selectedYear == "all" ? "时间回放" : selectedYear)
                    .font(.system(size: selectedYear == "all" ? 20 : 28, weight: .medium, design: .monospaced))
                Text(selectedYear == "all" ? "\(years.count) 个年份 · \(visible.count) 份素材" : "\(visible.count) 份素材 · 当地日期")
                    .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
            }.frame(minWidth: 100, alignment: .leading)
            ScrollView(.horizontal) {
                HStack(alignment: .bottom, spacing: 20) {
                    yearButton("全部", value: "all", count: store.items.count)
                    ForEach(years, id: \.self) { year in
                        yearButton(year, value: year, count: store.items.filter { $0.dayKey?.hasPrefix(year) == true }.count)
                    }
                }.padding(.vertical, 4)
            }.scrollIndicators(.hidden)
        }.padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 8)
    }

    private func yearButton(_ title: String, value: String, count: Int) -> some View {
        Button {
            selectedMonth = "all"; clusterIDs = nil; selectedYear = value
        } label: {
            VStack(spacing: 5) {
                Text("\(count)").font(.system(size: 9, design: .monospaced)).foregroundStyle(WorkspaceTheme.muted)
                Text(title).font(.system(size: 13, weight: selectedYear == value ? .semibold : .regular, design: .monospaced))
                Rectangle().fill(selectedYear == value ? WorkspaceTheme.mint : WorkspaceTheme.border).frame(width: selectedYear == value ? 28 : 1, height: 8)
            }.frame(minWidth: 38).foregroundStyle(selectedYear == value ? WorkspaceTheme.mint : WorkspaceTheme.muted)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(title)年份，\(count)份素材")
            .accessibilityIdentifier("media-space-year-" + value)
            .accessibilityAddTraits(selectedYear == value ? .isSelected : [])
    }

    private var filmstrip: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(clusterIDs == nil ? "素材胶片" : "当前地点集合").font(.system(size: 11, weight: .medium))
                Spacer()
                Text("选择素材查看原件与来源").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(visible) { item in assetCard(item, compact: true).frame(width: 110).id(item.id) }
                    }.padding(.vertical, 3)
                }.onChange(of: store.selectedID) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }.padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 12)
            .frame(height: perspective == "time" && timePresentation == "galaxy" ? 130 : 152).background(WorkspaceTheme.background)
    }

    private func assetCard(_ item: MediaSpaceItem, compact: Bool) -> some View {
        let selected = store.selectedID == item.id
        return Button { store.selectedID = item.id; showInspector = true } label: {
            VStack(alignment: .leading, spacing: 6) {
                MediaSpaceThumbnail(store: store, item: item)
                    .frame(height: compact ? 64 : 108).frame(maxWidth: .infinity)
                    .overlay(alignment: .bottomTrailing) {
                        Text(item.kind == "video" ? item.durationLabel : item.format)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 3).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4)).padding(5)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? WorkspaceTheme.mint : WorkspaceTheme.border, lineWidth: selected ? 2 : 1))
                Text(item.filename).font(.system(size: compact ? 10 : 12, weight: selected ? .semibold : .regular)).lineLimit(1)
                if !compact {
                    Text(item.captureTime?.displayLabel ?? "拍摄时间未知").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted).lineLimit(1)
                }
            }.foregroundStyle(selected ? WorkspaceTheme.mint : WorkspaceTheme.text)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(item.filename)
            .accessibilityLabel("\(item.kindLabel)，\(item.filename)")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var inspector: some View {
        if let item = store.selectedItem {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text("素材详情").font(.system(size: 12, weight: .semibold)); Spacer()
                        Text(item.kindLabel).font(.system(size: 10)).foregroundStyle(WorkspaceTheme.mint)
                        Button { showInspector = false } label: { Image(systemName: "xmark").font(.system(size: 10)) }
                            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.muted).padding(.leading, 6)
                            .accessibilityLabel("收起素材详情").accessibilityIdentifier("media-space-inspector-close")
                    }
                    MediaSpacePreview(store: store, item: item).id(item.id).frame(height: 205)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    Text(item.filename).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                    HStack(spacing: 8) {
                        detailBadge(item.format)
                        detailBadge(item.byteSizeLabel)
                        if item.kind == "video" { detailBadge(item.durationLabel) }
                    }
                    if let width = item.width, let height = item.height {
                        detailRow("画面尺寸", "\(width) × \(height)")
                    }
                    Divider().overlay(WorkspaceTheme.border)
                    Text("时间证据").font(.system(size: 12, weight: .semibold))
                    Text("文件内记录的时间候选，尚未人工核验。").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                    detailRow("拍摄时间", item.captureTime?.displayLabel ?? "未知")
                    if let time = item.captureTime {
                        detailRow("时区", time.timezoneLabel)
                        detailRow("来源字段", time.sourceTag)
                        detailRow("原始值", time.raw)
                    }
                    Divider().overlay(WorkspaceTheme.border)
                    Text("位置证据").font(.system(size: 12, weight: .semibold))
                    if let location = item.location, location.isValid {
                        detailRow("经纬度", String(format: "%.6f, %.6f", location.latitude, location.longitude))
                        if !location.isMappable {
                            Text("原始坐标为 0, 0，可能是设备占位值。保留原始记录，核验前不在地图落点。")
                                .font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        detailRow("坐标基准", location.datumLabel)
                        if let altitude = location.altitudeM { detailRow("海拔", String(format: "%.1f m", altitude)) }
                        if let accuracy = location.accuracyM { detailRow("记录精度", String(format: "%.1f m", accuracy)) }
                        detailRow("来源字段", location.sourceTag)
                    } else {
                        Text("未记录可用 GPS；不会从画面推断位置。").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
                    }
                    Divider().overlay(WorkspaceTheme.border)
                    detailRow("原始目录", item.relativePath)
                    Text("这里只展示已有元数据，不代表已完成画面、人物或语音理解。")
                        .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
                }.padding(18)
            }.background(WorkspaceTheme.panel)
        } else {
            ContentUnavailableView("选择一份素材", systemImage: "photo.on.rectangle.angled", description: Text("查看预览、拍摄时间与位置来源。"))
                .background(WorkspaceTheme.panel)
        }
    }
    private func detailBadge(_ title: String) -> some View {
        Text(title).font(.system(size: 10, design: .monospaced)).padding(.horizontal, 7).padding(.vertical, 5)
            .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 5))
    }
    private func detailRow(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
            Text(value).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A single bounded, background decoder shared by cards and annotation covers.
/// Only a validated derivative URL is passed for grid/annotation thumbnails.
actor MediaSpaceImageCache {
    static let shared = MediaSpaceImageCache()
    private let cache = NSCache<NSURL, CGImage>()
    private let io = LibraryMediaIO(maxConcurrentReads: 2)
    private struct Request {
        let id: UUID
        let task: Task<CGImage?, Never>
        var waiters: Set<UUID>
    }
    private var requests: [NSURL: Request] = [:]
    init() { cache.countLimit = 90; cache.totalCostLimit = 48 * 1024 * 1024 }
    func image(at url: URL, maxPixel: Int = 420, version: String? = nil) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = url.appendingPathComponent("#\(maxPixel)-\(version ?? "")") as NSURL
        if let hit = cache.object(forKey: key) { return hit }
        let waiter = UUID()
        let request: Request
        if var existing = requests[key] {
            existing.waiters.insert(waiter); requests[key] = existing; request = existing
        } else {
            let io = self.io
            let task = Task<CGImage?, Never> {
                await io.read(timeout: 12) {
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                        kCGImageSourceShouldCacheImmediately: true
                    ] as CFDictionary)
                }
            }
            request = Request(id: UUID(), task: task, waiters: [waiter]); requests[key] = request
        }
        return await withTaskCancellationHandler {
            let image = await request.task.value
            if let image { cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
            release(key, requestID: request.id, waiter: waiter)
            return Task.isCancelled ? nil : image
        } onCancel: {
            Task { await self.release(key, requestID: request.id, waiter: waiter) }
        }
    }
    private func release(_ key: NSURL, requestID: UUID, waiter: UUID) {
        guard var request = requests[key], request.id == requestID else { return }
        request.waiters.remove(waiter)
        if request.waiters.isEmpty { request.task.cancel(); requests.removeValue(forKey: key) }
        else { requests[key] = request }
    }
}

struct MediaSpaceThumbnail: View {
    let store: MediaSpaceStore
    let item: MediaSpaceItem
    @State private var image: CGImage?
    @State private var loadStatus = "缩略图待加载"
    var body: some View {
        GeometryReader { geo in
            ZStack {
                WorkspaceTheme.raised
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                } else {
                    VStack(spacing: 5) {
                        Image(systemName: item.kind == "video" ? "play.rectangle" : "photo").font(.system(size: 22, weight: .light))
                        Text(item.format).font(.system(size: 9, design: .monospaced))
                    }.foregroundStyle(WorkspaceTheme.muted)
                }
            }
        }.clipped().accessibilityLabel("素材封面").accessibilityValue(loadStatus)
        .task(id: item.id + "|" + (item.thumbnailPath ?? "missing")) {
            image = nil
            guard item.thumbnailPath != nil else { loadStatus = "尚无缩略图引用"; return }
            for attempt in 0..<3 {
                guard !Task.isCancelled else { return }
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(700 * attempt)) }
                guard !Task.isCancelled else { return }
                loadStatus = attempt == 0 ? "缩略图加载中" : "缩略图重试中"
                guard let url = await store.thumbnailURL(for: item), !Task.isCancelled else {
                    if !Task.isCancelled { loadStatus = "缩略图路径暂不可达或等待超时" }
                    continue
                }
                let loaded = await MediaSpaceImageCache.shared.image(at: url)
                guard !Task.isCancelled else { return }
                if let loaded { image = loaded; loadStatus = "缩略图已加载"; return }
                loadStatus = "缩略图解码失败或等待超时"
            }
        }
    }
}

private struct MediaSpacePreview: View {
    let store: MediaSpaceStore
    let item: MediaSpaceItem
    @State private var photo: CGImage?
    @State private var player: AVPlayer?
    @State private var loading = false
    @State private var message: String?
    @State private var playbackTask: Task<Void, Never>?
    @State private var playerObservation: NSKeyValueObservation?
    @State private var previewStatus = "尚未读取原件"

    var body: some View {
        ZStack {
            Color.black
            if let player { VideoPlayer(player: player) }
            else if let photo { Image(decorative: photo, scale: 1).resizable().scaledToFit() }
            else { MediaSpaceThumbnail(store: store, item: item).opacity(0.7) }
            if item.kind == "video" && player == nil {
                Button {
                    guard !loading else { return }
                    loading = true; message = nil
                    playbackTask = Task {
                        guard let url = await store.sourceURL(for: item), !Task.isCancelled else {
                            if !Task.isCancelled { message = "原件暂不可达，请检查素材卷连接。"; loading = false; previewStatus = "原片离线" }
                            return
                        }
                        do {
                            let asset = AVURLAsset(url: url)
                            guard try await asset.load(.isPlayable) else {
                                guard !Task.isCancelled else { return }
                                loading = false; message = "系统暂不支持此视频格式，原件未被修改。"; previewStatus = "系统无法播放"
                                return
                            }
                            guard !Task.isCancelled else { return }
                            let nextItem = AVPlayerItem(asset: asset)
                            let next = AVPlayer(playerItem: nextItem)
                            player = next; previewStatus = "正在准备原片"
                            playerObservation = nextItem.observe(\.status, options: [.initial, .new]) { observed, _ in
                                let status = observed.status
                                Task { @MainActor in
                                    guard player?.currentItem === observed else { return }
                                    if status == .readyToPlay {
                                        loading = false; previewStatus = "原片已就绪"; next.play()
                                    } else if status == .failed {
                                        next.pause(); player = nil; loading = false
                                        message = "原片播放失败：素材卷不可达或系统不支持此编码。"
                                        previewStatus = "原片播放失败"
                                    }
                                }
                            }
                        } catch {
                            guard !Task.isCancelled else { return }
                            loading = false; message = "无法打开原片，请检查素材卷连接与视频格式。"; previewStatus = "原片打开失败"
                        }
                    }
                } label: {
                    Label(loading ? "正在连接原件…" : "播放原视频", systemImage: "play.fill")
                        .font(.system(size: 12, weight: .medium)).padding(12)
                        .background(.black.opacity(0.75), in: Capsule())
                }.buttonStyle(.plain).disabled(loading).accessibilityIdentifier("media-space-play")
            }
            if loading && item.kind != "video" { ProgressView().controlSize(.small) }
            if let message {
                VStack { Spacer(); Text(message).font(.system(size: 11)).multilineTextAlignment(.center).padding(9).frame(maxWidth: .infinity).background(.black.opacity(0.8)) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("素材原件预览")
        .accessibilityValue(previewStatus)
        .accessibilityIdentifier("media-space-original-preview")
        .task(id: item.id) {
            guard item.kind != "video" else { return }
            loading = true
            guard let url = await store.sourceURL(for: item), !Task.isCancelled else {
                if !Task.isCancelled { loading = false; message = "原件暂不可达；已有元数据仍可浏览。"; previewStatus = "原图离线" }
                return
            }
            let loaded = await MediaSpaceImageCache.shared.image(at: url, maxPixel: 1300)
            guard !Task.isCancelled else { return }
            photo = loaded; loading = false
            previewStatus = loaded == nil ? "原图无法解码" : "原图已解码"
            if loaded == nil { message = "原件预览暂不可用。" }
        }
        .onDisappear { playbackTask?.cancel(); playerObservation?.invalidate(); playerObservation = nil; player?.pause(); player = nil }
    }
}
