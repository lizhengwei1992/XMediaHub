import SwiftUI
import AppKit

@main
struct XMediaHubApp: App {
    init() { WorkbenchCommand.runIfRequested() }
    @NSApplicationDelegateAdaptor(HubAppDelegate.self) private var delegate
    var body: some Scene {
        Window("XmediaHub", id: "workspace") {
            HubWorkspaceRoot()
        }
        .defaultSize(width: 1380, height: 780)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands { LibraryCommands() }
    }
}

private struct HubWorkspaceRoot: View {
    @State private var page = ProcessInfo.processInfo.arguments.contains("--media-space") ? "space" :
        (ProcessInfo.processInfo.arguments.contains("--creation") ? "creation" : "agent")
    @StateObject private var creation = CreationStore()
    @State private var minimumWindowSize = WorkspaceWindowPlacement.minimumContentSize(
        in: NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1504, height: 771), titlebarHeight: 28)
    static var usesLegacyWorkspace: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return SchemaDemoDiagnostics.outputURL != nil || LibraryBatchAcceptance.output != nil
            || ["--legacy-workspace", "--media-space", "--media-space-manifest", "--library"].contains(where: arguments.contains)
    }
    var body: some View {
        Group {
            if Self.usesLegacyWorkspace {
                SchemaDemoLauncher(page: $page, creation: creation)
            } else {
                WorkbenchWorkspace(creation: creation)
            }
        }
        .frame(minWidth: minimumWindowSize.width, minHeight: minimumWindowSize.height)
        .background(WorkspaceWindowSizing { size in
            if minimumWindowSize != size { minimumWindowSize = size }
        })
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: .libraryAction)) { _ in page = "library" }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceSettings)) { _ in page = "settings" }
    }
}

private struct LibraryCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { NotificationCenter.default.post(name: .workspaceSettings, object: nil) }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(after: .sidebar) {
            if !HubWorkspaceRoot.usesLegacyWorkspace {
                Button("素材库") { NotificationCenter.default.post(name: .workbenchLibrary, object: nil) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("创空间") { NotificationCenter.default.post(name: .workbenchCreation, object: nil) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("显示或隐藏侧栏") { NotificationCenter.default.post(name: .workbenchSidebar, object: nil) }
                    .keyboardShortcut("s", modifiers: [.command, .control])
            }
        }
        CommandGroup(after: .windowSize) {
            Button("让窗口适合当前屏幕") {
                NotificationCenter.default.post(name: .workspaceFitWindow, object: NSApp.keyWindow)
            }.keyboardShortcut("0", modifiers: [.command, .option])
        }
        CommandGroup(replacing: .newItem) {
            if HubWorkspaceRoot.usesLegacyWorkspace {
                Button("新建资料库…") { NotificationCenter.default.post(name: .libraryAction, object: "new") }
                Button("打开资料库…") { NotificationCenter.default.post(name: .libraryAction, object: "open") }
                Button("返回我的素材库") { NotificationCenter.default.post(name: .libraryAction, object: "home") }
                Divider()
                Button("同步分析结果") { NotificationCenter.default.post(name: .librarySync, object: nil) }
            } else {
                Button("新对话") { NotificationCenter.default.post(name: .workbenchNewChat, object: NSApp.keyWindow) }
                    .keyboardShortcut("n")
            }
        }
    }
}


extension Notification.Name {
    static let workbenchLibrary = Notification.Name("XMediaHub.workbenchLibrary")
    static let workbenchCreation = Notification.Name("XMediaHub.workbenchCreation")
    static let workbenchSidebar = Notification.Name("XMediaHub.workbenchSidebar")
    static let workbenchNewChat = Notification.Name("XMediaHub.workbenchNewChat")
    static let libraryAction = Notification.Name("XmediaHub.libraryAction")
    static let librarySync = Notification.Name("XmediaHub.librarySync")
    static let workspaceSettings = Notification.Name("XmediaHub.workspaceSettings")
}

private struct SchemaDemoLauncher: View {
    @Binding var page: String
    @ObservedObject var creation: CreationStore
    @State private var chosen: URL?
    @State private var seed = SchemaDemoDiagnostics.outputURL != nil
    @State private var generation = UUID()
    @State private var error: String?
    var body: some View {
        SchemaDemoRoot(libraryURL: chosen, seed: seed, page: $page, creation: creation).id(generation)
            .onReceive(NotificationCenter.default.publisher(for: .libraryAction)) { event in
                switch event.object as? String {
                case "home": chosen = nil; seed = false; generation = UUID()
                case "new":
                    let panel = NSSavePanel()
                    panel.title = "新建独立资料库"; panel.nameFieldStringValue = "我的素材库.xmhlibrary"
                    panel.canCreateDirectories = true
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    guard !FileManager.default.fileExists(atPath: url.path) else { error = "请选择新的资料库名称，现有目录不会被覆盖。"; return }
                    chosen = url; seed = false; generation = UUID()
                case "open":
                    let panel = NSOpenPanel(); panel.title = "打开资料库文件夹"
                    panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    guard FileManager.default.fileExists(atPath: url.appendingPathComponent("catalog.sqlite").path) else { error = "请选择包含 catalog.sqlite 的 .xmhlibrary 资料库文件夹。"; return }
                    chosen = url; seed = false; generation = UUID()
                default: break
                }
            }
            .alert("资料库未打开", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("知道了") { error = nil } } message: { Text(error ?? "") }
    }
}

struct SchemaDemoRoot: View {
    @StateObject private var store: LibraryStore
    @Binding var page: String
    @ObservedObject var creation: CreationStore
    @State private var lastBatchStamp: Date?
    @State private var syncing = false
    init(libraryURL: URL? = nil, seed: Bool = false, page: Binding<String>, creation: CreationStore) {
        _page = page
        self.creation = creation
        let args = ProcessInfo.processInfo.arguments
        var location: URL? = libraryURL
        if libraryURL == nil, let i = args.firstIndex(of: "--library"), args.indices.contains(i + 1) {
            location = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        } else if libraryURL == nil, let output = SchemaDemoDiagnostics.outputURL {
            location = output.appendingPathComponent("Acceptance.xmhlibrary", isDirectory: true)
        }
        _store = StateObject(wrappedValue: LibraryStore(libraryURL: location, seed: seed))
    }
    var body: some View {
        WorkspaceShell(store: store, creation: creation, page: $page)
            .onReceive(NotificationCenter.default.publisher(for: .librarySync)) { _ in Task { await syncAnalysis(force: true) } }
            .task {
                do {
                    if store.snapshot.sources.contains(where: { $0.kind == "example" }) {
                        _ = try await DemoMediaFactory.prepare(at: store.libraryURL.appendingPathComponent("Example Media"))
                        store.statusMessage = "示例已就绪 · 理解记录独立保存于本地资料库"
                    }
                    if let output = SchemaDemoDiagnostics.outputURL {
                        await SchemaDemoDiagnostics.run(store: store, output: output)
                        return
                    }
                    if let connection = try LibraryAnalysisConnection.load(), connection.matches(store.libraryURL) {
                        let args = ProcessInfo.processInfo.arguments
                        if let index = args.firstIndex(of: "--legacy-snapshot"), args.indices.contains(index + 1) {
                            _ = try store.importLegacySnapshot(at: URL(fileURLWithPath: args[index + 1]), sourceRoot: URL(fileURLWithPath: connection.sourceRoot))
                        }
                    }
                    await syncAnalysis(force: true)
                    if let output = LibraryBatchAcceptance.output {
                        try await LibraryBatchAcceptance.run(store: store, output: output)
                        if ProcessInfo.processInfo.arguments.contains("--qa-exit") { NSApplication.shared.terminate(nil) }
                        return
                    }
                    while !Task.isCancelled {
                        try await Task.sleep(nanoseconds: 30_000_000_000)
                        await syncAnalysis(force: false)
                    }
                } catch is CancellationError {
                    return
                } catch { store.errorMessage = error.localizedDescription }
            }
    }
    private func syncAnalysis(force: Bool) async {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        do {
            guard let connection = try LibraryAnalysisConnection.load(), connection.matches(store.libraryURL) else { return }
            let batch = try await connection.fetchLatestBatch()
            guard FileManager.default.fileExists(atPath: batch.path) else {
                if force { store.statusMessage = "暂时无法读取 NAS 分析结果 · 已有理解保留在本地" }
                return
            }
            let stamp = try batch.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if !force, stamp == lastBatchStamp { return }
            _ = try store.importAnalysisBatch(at: batch, sourceRoot: URL(fileURLWithPath: connection.sourceRoot))
            lastBatchStamp = stamp
        } catch {
            if let output = LibraryBatchAcceptance.output {
                try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try? Data(String(reflecting: error).utf8).write(to: output.appendingPathComponent("sync-error.txt"), options: .atomic)
            }
            if force { store.errorMessage = error.localizedDescription }
            else { store.statusMessage = "分析同步暂未完成 · 已有理解保留在本地" }
        }
    }
}

final class HubAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        if LibraryBatchAcceptance.output == nil && SchemaDemoDiagnostics.outputURL == nil {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
