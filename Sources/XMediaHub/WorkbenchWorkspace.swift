import SwiftUI
import AppKit

private enum WorkbenchPage { case conversation, library, creation, workshop, voices }

struct WorkbenchWorkspace: View {
    @ObservedObject var creation: CreationStore
    @StateObject private var catalog = WorkbenchCatalog()
    @StateObject private var chat = WorkbenchChatStore()
    @StateObject private var photos = PhotoAnalysisStore()
    @StateObject private var exports = WorkbenchExportQueue()
    @State private var page: WorkbenchPage = ProcessInfo.processInfo.arguments.contains("--voice-cloning") ? .voices : (ProcessInfo.processInfo.arguments.contains("--creation") ? .workshop : .conversation)
    @State private var showSettings = false
    @State private var sidebar = true
    @State private var history = true
    @State private var inspection: CatalogAsset?
    @State private var requestedStart: Int?
    @State private var requestedEnd: Int?
    @State private var results: [CatalogAsset]?
    @State private var browserLocation: WorkbenchDirectory?
    @State private var showExports = false
    @State private var typing = false

    var body: some View {
        ZStack {
            if !showSettings || page == .library {
                HStack(spacing: 0) {
                    if sidebar { navigation }
                    ZStack(alignment: .topLeading) {
                        switch page {
                        case .conversation: conversation
                        case .library:
                            WorkbenchBrowser(catalog: catalog, location: $browserLocation, results: $results,
                                             inspect: { inspection = $0 }, backToChat: { page = .conversation })
                                .id(catalog.db?.url)
                        case .creation: creations
                        case .voices:
                            VStack(alignment: .leading, spacing: 0) {
                                Button { page = .creation } label: { Label("创空间", systemImage: "chevron.left") }
                                    .buttonStyle(.plain).padding(.horizontal, 26).padding(.top, sidebar ? 22 : 48)
                                VoiceCloningView(catalog: catalog)
                            }
                        case .workshop:
                            VStack(alignment: .leading, spacing: 0) {
                                Button { page = .creation } label: { Label("创空间", systemImage: "chevron.left") }
                                    .buttonStyle(.plain).padding(.horizontal, 26).padding(.top, sidebar ? 22 : 48)
                                CreationView(store: creation)
                            }
                        }
                        if !sidebar {
                            Button { sidebar = true } label: { Image(systemName: "sidebar.left") }
                                .buttonStyle(.plain).help("展开侧栏")
                                .accessibilityLabel("展开侧栏").padding(.leading, 82).padding(.top, 9)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .opacity(showSettings ? 0 : 1)
                .allowsHitTesting(!showSettings)
                .accessibilityHidden(showSettings)
                .disabled(showSettings)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if showSettings { WorkbenchSettingsView(catalog: catalog, onDismiss: { showSettings = false }) }
        }
        .background(WorkspaceTheme.background).foregroundStyle(WorkspaceTheme.text)
        .environmentObject(photos)
        .tint(WorkbenchStyle.ice)
        .task { await catalog.reload(); await catalog.monitorChanges() }
        .task { await creation.monitorDirected() }
        .onChange(of: catalog.db.map { ObjectIdentifier($0) }, initial: true) { _, _ in
            photos.bind(to: catalog.db) { [weak catalog] in await catalog?.refreshChanges() }
        }
        .onChange(of: catalog.db?.url, initial: true) { _, url in
            chat.bind(databaseURL: url)
            inspection = nil; browserLocation = nil; results = nil
            exports.bind(to: catalog.db)
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceSettings)) { _ in showSettings = true }
        .onReceive(NotificationCenter.default.publisher(for: .workbenchLibrary)) { _ in
            guard !showSettings, NSApp.keyWindow?.sheetParent == nil else { return }
            page = .library; results = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .workbenchCreation)) { _ in
            guard !showSettings, NSApp.keyWindow?.sheetParent == nil else { return }
            page = .creation
        }
        .onReceive(NotificationCenter.default.publisher(for: .workbenchSidebar)) { _ in
            if !showSettings && NSApp.keyWindow?.sheetParent == nil { sidebar.toggle() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .workbenchNewChat)) { _ in newChat() }
        .onReceive(NotificationCenter.default.publisher(for: .workbenchEnglishDraft)) { _ in
            chat.newConversation()
            chat.draft(true)
            page = .conversation
            showSettings = false
        }
        .sheet(item: $inspection, onDismiss: { requestedStart = nil; requestedEnd = nil }) { asset in
            WorkbenchAssetDetail(asset: asset, catalog: catalog, requestedStart: requestedStart, requestedEnd: requestedEnd, addToChat: { start, end in
                chat.attach(asset, startMs: start, endMs: end)
                inspection = nil; page = .conversation
            }, queue: exports)
        }
        .sheet(isPresented: $photos.showing) { PhotoAnalysisSheet(catalog: catalog, jobs: photos) }
        .sheet(isPresented: $showExports) { WorkbenchExportSheet(queue: exports, catalog: catalog) }
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    if chat.hasMessages { chat.newConversation() }
                    page = .conversation
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "camera.aperture").font(.system(size: 25, weight: .light))
                        Text("XMediaHub").font(.system(size: 17, weight: .semibold)).tracking(-0.7)
                    }
                }.buttonStyle(.plain).help("返回素材空间")
                Spacer()
                Button { sidebar = false } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("收起侧栏")
            }.padding(.horizontal, 19).padding(.top, 48).padding(.bottom, 27)
                .background(WorkspaceWindowDragArea())
            WorkbenchNavButton(title: "新对话", symbol: "square.and.pencil", selected: page == .conversation && !chat.hasMessages,
                               shortcut: "⌘ N", action: newChat).accessibilityIdentifier("workspace-new-conversation")
            VStack(spacing: 1) {
                WorkbenchNavButton(title: "素材库", symbol: "photo.on.rectangle.angled", selected: page == .library) {
                    page = .library; results = nil
                }.accessibilityIdentifier("workspace-tab-library")
                WorkbenchNavButton(title: "创空间", symbol: "square.stack.3d.up", selected: page == .creation || page == .workshop || page == .voices) {
                    page = .creation
                }.accessibilityIdentifier("workspace-tab-creation")
            }.padding(.vertical, 17)
            Divider().padding(.horizontal, 18)
            Button { history.toggle() } label: {
                HStack {
                    Text("历史对话").font(.caption.weight(.medium))
                    Spacer(); Image(systemName: history ? "chevron.down" : "chevron.right").font(.caption2)
                }.foregroundStyle(.secondary).padding(.horizontal, 22).frame(height: 42).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(history ? "收起历史对话" : "展开历史对话")
            if history {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(chat.sessions.filter { !$0.title.isEmpty }) { session in
                            WorkbenchNavButton(title: session.title, symbol: "bubble.left", selected: page == .conversation && chat.activeID == session.id,
                                               historyRow: true) {
                                chat.open(session.id); page = .conversation
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if photos.active || photos.processed > 0, photos.batch != nil {
                WorkbenchNavButton(title: photos.active ? "照片分析 · \(photos.processed)/\(photos.batch?.items.count ?? 0)" : "照片分析结果",
                                  symbol: "photo.badge.checkmark", selected: false) { photos.showing = true }
            }
            if !exports.clips.isEmpty || exports.preparing || exports.error != nil {
                WorkbenchNavButton(title: exports.preparing ? "正在导出…" : (exports.error != nil && exports.clips.isEmpty ? "导出列表异常" : "待导出 · \(exports.clips.count)"), symbol: "square.and.arrow.up", selected: false) { showExports = true }
            }
            Divider().padding(.horizontal, 18).padding(.bottom, 7)
            WorkbenchNavButton(title: "设置", symbol: "gearshape", selected: false, shortcut: "⌘ ,") { showSettings = true }
                .accessibilityIdentifier("workspace-tab-settings").padding(.bottom, 13)
        }.frame(width: 196).frame(maxHeight: .infinity)
            .background(WorkbenchStyle.rail).overlay(alignment: .trailing) { Divider() }
    }

    private var conversation: some View {
        GeometryReader { g in
            if chat.hasMessages {
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: "bubble.left.and.text.bubble.right").foregroundStyle(WorkbenchStyle.ice)
                        Text(chat.sessions.first { $0.id == chat.activeID }?.title ?? "对话")
                            .font(.headline).lineLimit(1)
                        Spacer()
                    }.padding(.horizontal, 32).padding(.top, sidebar ? 26 : 46).padding(.bottom, 18)
                        .background(WorkspaceWindowDragArea())
                    Divider()
                    chatPanel.frame(maxWidth: 850).padding(.horizontal, 24).padding(.vertical, 18)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ZStack {
                    WorkbenchOrbit(catalog: catalog, paused: inspection != nil || typing, onInspect: { inspection = $0 })
                    VStack { WorkspaceWindowDragArea().frame(height: 28); Spacer(minLength: 0) }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("素材空间").font(.system(size: 28, weight: .medium)).tracking(0.5)
                        if catalog.db == nil && catalog.error == nil {
                            Text("正在打开资料库…").font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("\(catalog.sources.count) 个来源  /  \(catalog.counts?.images ?? 0) 张照片 · \(catalog.counts?.videos ?? 0) 段视频  /  已有画面描述 \(catalog.understoodImages) 张")
                            .font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        if let error = catalog.error {
                            Button { showSettings = true } label: { Label(error, systemImage: "exclamationmark.circle").lineLimit(2) }
                                .buttonStyle(.plain).font(.caption).foregroundStyle(.orange)
                        } else if catalog.db != nil && !catalog.busy && catalog.sources.isEmpty {
                            Button("添加素材位置") { showSettings = true }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }.padding(.leading, 34).padding(.top, sidebar ? 32 : 49)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .allowsHitTesting(catalog.error != nil || catalog.sources.isEmpty)
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        chatPanel.frame(maxWidth: min(620, g.size.width * 0.77))
                        Color.clear.frame(height: max(64, g.size.height * 0.19)).allowsHitTesting(false)
                    }
                    .frame(maxHeight: .infinity)
                }
            }
        }
    }

    private var chatPanel: some View {
        WorkbenchChatView(chat: chat, catalog: catalog, creation: creation, onInspect: { inspection = $0 }, onShowResults: {
            results = $0; page = .library
        }, onInspectHit: { asset, start, end in
            requestedStart = start; requestedEnd = end; inspection = asset
        }, onInputFocus: { typing = $0 })
    }
    private func newChat() { chat.newConversation(); page = .conversation; showSettings = false }

    private var creations: some View {
        WorkbenchCreationOverview(
            recent: creation.directedHistory.first { $0.request.libraryID == catalog.db?.libraryID },
            openWorkshop: { page = .workshop },
            openVoices: { page = .voices }
        )
    }
}

enum WorkbenchStyle {
    static let rail = Color(red: 0.073, green: 0.083, blue: 0.100)
    static let surface = Color(red: 0.105, green: 0.123, blue: 0.148)
    static let ice = Color(red: 0.69, green: 0.85, blue: 0.96)
}
struct WorkbenchHeading: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 27, weight: .medium)).tracking(0.35)
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).background(WorkspaceWindowDragArea())
    }
}
private struct WorkbenchNavButton: View {
    let title: String
    let symbol: String
    let selected: Bool
    var shortcut: String?
    var historyRow = false
    let action: () -> Void
    @State private var over = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: symbol).font(.system(size: historyRow ? 12 : 15)).frame(width: 18)
                Text(title).font(.system(size: historyRow ? 12 : 13, weight: selected ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength: 0)
                if let shortcut { Text(shortcut).font(.caption2.monospaced()).foregroundStyle(.secondary) }
            }.foregroundStyle(selected ? .white : Color(white: 0.80))
                .padding(.horizontal, 11).frame(height: historyRow ? 32 : 39)
                .background(.white.opacity(selected ? 0.08 : (over ? 0.045 : 0)), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).padding(.horizontal, 10).onHover { over = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
