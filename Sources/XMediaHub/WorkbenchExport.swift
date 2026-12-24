import SwiftUI
import AppKit

struct WorkbenchExportClip: Identifiable, Codable, Equatable {
    var id = UUID()
    let asset: CatalogAsset
    let startMS: Int?
    let endMS: Int?
    var label: String {
        guard let startMS, let endMS else { return "整个素材" }
        return "\(LibraryTarget.time(Int64(startMS))) – \(LibraryTarget.time(Int64(endMS)))"
    }
}

@MainActor
final class WorkbenchExportQueue: ObservableObject {
    @Published private(set) var clips: [WorkbenchExportClip] = []
    @Published private(set) var preparing = false
    @Published var error: String?
    @Published private(set) var exporter = LibraryMediaExporter()
    private var persistence: URL?
    private var restoreError: String?

    func bind(to db: CatalogDatabase?) {
        let next = db.map {
            $0.url.deletingLastPathComponent().appendingPathComponent("exports-\($0.libraryID).json")
        }
        guard next != persistence else { return }
        persistence = next; error = nil; restoreError = nil; preparing = false
        exporter = LibraryMediaExporter()
        clips = []
        guard let next, FileManager.default.fileExists(atPath: next.path) else { return }
        do { clips = try JSONDecoder().decode([WorkbenchExportClip].self, from: Data(contentsOf: next)) }
        catch {
            restoreError = "读取导出列表失败，已保留原列表文件。\(error.localizedDescription)"
            self.error = restoreError
        }
    }
    private func save(_ proposed: [WorkbenchExportClip]) -> Bool {
        if let restoreError { error = restoreError; return false }
        guard let persistence else { error = "资料库尚未打开。"; return false }
        do {
            try JSONEncoder().encode(proposed).write(to: persistence, options: .atomic)
            clips = proposed; error = nil
            if !preparing { exporter = LibraryMediaExporter() }
            return true
        } catch { self.error = "保存导出列表失败：\(error.localizedDescription)"; return false }
    }
    @discardableResult
    func append(_ asset: CatalogAsset, from: Int?, to: Int?) -> Bool {
        guard !clips.contains(where: { $0.asset.id == asset.id && $0.asset.versionID == asset.versionID && $0.startMS == from && $0.endMS == to }) else {
            error = nil; return false
        }
        return save(clips + [.init(asset: asset, startMS: from, endMS: to)])
    }
    func remove(_ clip: WorkbenchExportClip) {
        guard !preparing else { return }
        _ = save(clips.filter { $0.id != clip.id })
    }
    func run(db: CatalogDatabase, destination: URL) async {
        guard !preparing, !exporter.isExporting, !clips.isEmpty else { return }
        let selected = clips, runner = LibraryMediaExporter()
        exporter = runner
        preparing = true; error = nil
        defer { if runner === exporter { preparing = false } }
        do {
            let snapshot = try await Task.detached(priority: .userInitiated) {
                var state = LibrarySnapshot(id: db.libraryID, name: "素材工作台")
                state.sources = try db.sources().map { source in
                    let isLocal = (try? source.root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
                    return LibrarySource(id: source.id, name: source.name, kind: isLocal ? "local" : "nas", rootPath: source.root.path)
                }
                for clip in selected {
                    let a = clip.asset
                    guard let live = try db.asset(id: a.id), live.versionID == a.versionID,
                          live.url == a.url, live.matchesCurrentFile() else {
                        throw LibraryDataError(message: "\(a.filename) 的原件离线或版本已变化，请重新选择。")
                    }
                    let token = clip.id.uuidString
                    if !state.assets.contains(where: { $0.id == a.id }) {
                        state.assets.append(.init(id: a.id, name: a.filename, kind: a.kind, currentVersionID: a.versionID, isExample: false))
                        let fp = try MediaVersion.fingerprint(live.url)
                        guard live.matchesCurrentFile() else { throw LibraryDataError(message: "原件在导出准备期间发生变化。") }
                        state.versions.append(.init(id: a.versionID, assetID: a.id, revision: 1,
                            durationMS: a.duration.map { Int64(($0 * 1000).rounded()) }, width: a.width ?? 0,
                            height: a.height ?? 0, byteSize: a.byteSize, fingerprint: fp, fingerprintMethod: "sampled"))
                        state.locations.append(.init(id: a.id, versionID: a.versionID, sourceID: a.sourceID, relativePath: a.relativePath, available: true))
                    }
                    state.targets.append(.init(id: token, versionID: a.versionID, kind: clip.startMS == nil ? "whole" : "interval",
                        startMS: clip.startMS.map(Int64.init), endMS: clip.endMS.map(Int64.init)))
                    state.selections.append(.init(id: token, collectionID: "export", targetID: token, observationID: nil,
                                                  reason: "用户选择", addedAt: Date()))
                }
                return state
            }.value
            guard runner === exporter else { return }
            await runner.export(snapshot: snapshot, libraryURL: db.url.deletingLastPathComponent(),
                                destinationRoot: destination, requiresSharedDestination: false)
        } catch { if runner === exporter { self.error = error.localizedDescription } }
    }
}
struct WorkbenchExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var queue: WorkbenchExportQueue
    @ObservedObject var catalog: WorkbenchCatalog
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("导出列表").font(.title2.weight(.medium))
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("照片按原文件复制，视频按相邻关键帧裁剪。实际起止时间会保存在导出清单中。").font(.callout).foregroundStyle(.secondary)
            List(queue.clips) { clip in
                HStack {
                    VStack(alignment: .leading) {
                        Text(clip.asset.filename).lineLimit(1).truncationMode(.middle)
                        Text(clip.label + " · " + clip.asset.sourceName + "/" + clip.asset.relativePath)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button { queue.remove(clip) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).help("移出列表")
                        .disabled(queue.preparing).accessibilityLabel("从导出列表移除 " + clip.asset.filename)
                }
            }.frame(minHeight: 160)
            WorkbenchExportStatus(exporter: queue.exporter, preparing: queue.preparing)
            if let error = queue.error { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(queue.preparing || queue.exporter.isExporting ? "正在导出…" : "导出 \(queue.clips.count) 项") {
                    guard let db = catalog.db else { return }
                    let root: URL
                    if let path = UserDefaults.standard.string(forKey: "workbench.exportRoot"), !path.isEmpty {
                        root = URL(fileURLWithPath: path, isDirectory: true)
                    } else {
                        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
                        panel.canCreateDirectories = true; panel.prompt = "导出到此处"
                        guard panel.runModal() == .OK, let url = panel.url else { return }
                        root = url
                    }
                    Task { await queue.run(db: db, destination: root) }
                }.buttonStyle(.borderedProminent).disabled(queue.clips.isEmpty || queue.preparing || queue.exporter.isExporting)
            }
        }.padding(24).frame(width: 560, height: 450)
    }
}
private struct WorkbenchExportStatus: View {
    @ObservedObject var exporter: LibraryMediaExporter
    let preparing: Bool
    var body: some View {
        if exporter.isExporting {
            ProgressView(value: exporter.progress)
            HStack { Text(exporter.status).font(.caption); Spacer(); Button("取消") { exporter.cancel() } }
        } else if preparing {
            ProgressView("正在核对原件和选段…").controlSize(.small)
        } else if let error = exporter.errorMessage {
            Text(error).font(.caption).foregroundStyle(.orange)
        } else if let output = exporter.outputURL {
            Button { NSWorkspace.shared.open(output) } label: { Label("在 Finder 中查看导出结果", systemImage: "folder") }
        }
    }
}
