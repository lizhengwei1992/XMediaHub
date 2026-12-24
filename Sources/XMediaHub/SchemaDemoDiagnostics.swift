import Foundation
import AppKit
import SwiftUI

@MainActor
enum SchemaDemoDiagnostics {
    private static var ran = false
    static var outputURL: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--schema-demo-qa"), args.indices.contains(i + 1), args[i + 1].hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }
    static func run(store: LibraryStore, output: URL) async {
        guard !ran else { return }; ran = true
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try await Task.sleep(nanoseconds: 900_000_000)
            var report: [String: Any] = ["scope": "Native schema demo with generated media and explicitly supplied example observations", "real_ai_run": false, "database": "SQLite schema v2", "assets": store.snapshot.assets.count, "observations": store.snapshot.observations.count]
            guard let asset = store.snapshot.assets.first(where: { $0.kind == "video" }) else { throw HubError.message("缺少示例视频") }
            store.selectedAssetID = asset.id
            let before = store.snapshot
            store.saveNote("验收备注：再次打开资料库后保留。", for: asset)
            if let observation = store.observations(for: asset).first(where: { store.target(for: $0)?.kind == "interval" }) { store.saveSelection(observation) }
            let collectionURL = output.appendingPathComponent("collection-references.json")
            try store.exportCollection(to: collectionURL)
            let reopened = LibraryStore(libraryURL: store.libraryURL, seed: false)
            report["stable_library_id"] = before.id == reopened.snapshot.id
            report["note_survived_reopen"] = reopened.note(for: asset).contains("验收备注")
            report["selection_count"] = reopened.snapshot.selections.count
            report["immutable_observations"] = before.observations == reopened.snapshot.observations
            report["export_exists"] = FileManager.default.fileExists(atPath: collectionURL.path)
            // Render the actual production view with AppKit. This works without
            // an unlocked desktop and does not claim visible-window acceptance.
            let captureStore = LibraryStore(libraryURL: store.libraryURL, seed: false)
            captureStore.selectedAssetID = asset.id
            let host = NSHostingView(rootView: LibraryDemoView(store: captureStore))
            let rect = NSRect(x: 0, y: 0, width: 1480, height: 940)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; host.frame = rect
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 800_000_000)
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw HubError.message("无法渲染原生视图") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw HubError.message("无法生成界面截图") }
            try data.write(to: output.appendingPathComponent("schema-demo.png"), options: .atomic)
            window.contentView = nil; window.close()
            report["capture_method"] = "actual SwiftUI view in offscreen NSHostingView; not a screen capture"
            report["visible_window_verified"] = false
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("report.json"), options: .atomic)
        } catch {
            try? Data(error.localizedDescription.utf8).write(to: output.appendingPathComponent("error.txt"))
        }
        if ProcessInfo.processInfo.arguments.contains("--qa-exit") { NSApplication.shared.terminate(nil) }
    }
}
