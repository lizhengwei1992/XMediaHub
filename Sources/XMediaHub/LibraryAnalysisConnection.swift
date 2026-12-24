import Foundation
import AppKit
import SwiftUI
import CryptoKit
import Darwin

/// Machine-local bindings. Never included in a collection export.
struct LibraryAnalysisConnection: Codable, Sendable {
    let batchPath: String
    let sourceRoot: String
    let libraryPath: String
    var sshTarget: String? = nil
    var knownHosts: String? = nil
    var expectedHostname: String? = nil
    var remoteBatchPath: String? = nil

    /// The worker publishes text only. Run all SSH and file work away from the UI actor.
    func fetchLatestBatch() async throws -> URL {
        let request = BatchFetch(connection: self)
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) { try request.run() }.value
        } onCancel: {
            request.cancel()
        }
    }
    func matches(_ url: URL) -> Bool {
        URL(fileURLWithPath: libraryPath).standardizedFileURL == url.standardizedFileURL
    }
    static var configURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XmediaHub/library-connection.json")
    }
    static func load() throws -> Self? {
        guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: configURL))
        try value.validate()
        return value
    }

    private func validate() throws {
        guard [batchPath, sourceRoot, libraryPath].allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }), sourceRoot != "/" else {
            throw HubError.message("分析结果的本机访问位置无效。")
        }
        let fields = [sshTarget, knownHosts, expectedHostname, remoteBatchPath]
        guard fields.allSatisfy({ $0 == nil }) || fields.allSatisfy({ $0?.isEmpty == false }) else {
            throw HubError.message("SSH 分析连接必须同时配置目标、主机密钥文件、主机名和远端结果路径。")
        }
        if let target = sshTarget, let hosts = knownHosts, let hostname = expectedHostname, let remote = remoteBatchPath {
            guard !target.hasPrefix("-"), !target.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
                  !hostname.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
                  hosts.hasPrefix("/"), !hosts.unicodeScalars.contains(where: { CharacterSet.newlines.union(.controlCharacters).contains($0) }),
                  remote.hasPrefix("/"), !remote.contains("\0") else {
                throw HubError.message("SSH 分析连接配置无效。")
            }
            let inbox = Self.configURL.deletingLastPathComponent().appendingPathComponent("Analysis Inbox", isDirectory: true).standardizedFileURL
            let targetURL = URL(fileURLWithPath: batchPath).standardizedFileURL
            guard targetURL.deletingLastPathComponent() == inbox else {
                throw HubError.message("SSH 分析结果必须保存到本机 Application Support 的 Analysis Inbox。")
            }
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static let remoteReader = #"""
import hashlib, json, pathlib, socket, sys, time
if socket.gethostname() != sys.argv[1]:
    raise RuntimeError('Remote hostname mismatch')
path = pathlib.Path(sys.argv[2])
for attempt in range(4):
    try:
        raw = path.read_bytes()
        manifest_raw = path.with_name('batch.manifest.json').read_bytes()
    except FileNotFoundError:
        if attempt == 3: raise
        time.sleep(0.25)
        continue
    if not raw or b'\x00' in raw or b'\x00' in manifest_raw:
        raise ValueError('Invalid NUL or empty JSON; refusing repair')
    batch = json.loads(raw)
    manifest = json.loads(manifest_raw)
    digest = hashlib.sha256(raw).hexdigest()
    if manifest.get('sha256') != digest or manifest.get('batch_id') != batch.get('batch_id'):
        if attempt == 3: raise ValueError('Batch publication is inconsistent')
        time.sleep(0.25)
        continue
    if batch.get('format') != 'xmediahub.analysis.v2' or manifest.get('format') != 'xmediahub.analysis.v2':
        raise ValueError('Unexpected batch format')
    print(json.dumps({'batch_json': raw.decode('utf-8'), 'sha256': digest}, ensure_ascii=False))
    break
"""#

    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private(set) var tooLarge = false
        private(set) var failed = false
        let limit: Int
        init(limit: Int) { self.limit = limit }
        func read(_ handle: FileHandle) {
            do {
                while let bytes = try handle.read(upToCount: 65_536), !bytes.isEmpty {
                    lock.lock()
                    let remaining = max(0, limit - buffer.count)
                    buffer.append(bytes.prefix(remaining))
                    if bytes.count > remaining { tooLarge = true }
                    lock.unlock()
                }
            } catch {
                lock.lock(); failed = true; lock.unlock()
            }
        }
        func result() -> (data: Data, tooLarge: Bool, failed: Bool) {
            lock.lock(); defer { lock.unlock() }
            return (buffer, tooLarge, failed)
        }
    }

    private final class BatchFetch: @unchecked Sendable {
        let connection: LibraryAnalysisConnection
        private let process = Process()
        private let lock = NSLock()
        private var cancelled = false
        init(connection: LibraryAnalysisConnection) { self.connection = connection }

        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            if process.isRunning {
                // Only this request's SSH child is signalled; no remote service is stopped.
                process.terminate()
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            }
        }

        private func checkCancellation() throws {
            lock.lock(); defer { lock.unlock() }
            if cancelled { throw CancellationError() }
        }

        func run() throws -> URL {
            try connection.validate()
            try checkCancellation()
            let destination = URL(fileURLWithPath: connection.batchPath).standardizedFileURL
            guard let target = connection.sshTarget, let hosts = connection.knownHosts,
                  let hostname = connection.expectedHostname, let remotePath = connection.remoteBatchPath else {
                return destination
            }
            guard FileManager.default.isReadableFile(atPath: hosts) else {
                throw HubError.message("无法读取已验证的 SSH 主机密钥文件。")
            }
            let inbox = destination.deletingLastPathComponent()
            // Prevent a local inbox symlink from redirecting an SSH result onto a shared volume.
            var component = inbox
            while component.path != "/" {
                if let type = try? FileManager.default.attributesOfItem(atPath: component.path)[.type], type as? FileAttributeType == .typeSymbolicLink {
                    throw HubError.message("分析结果本机目录不能通过符号链接重定向。")
                }
                component.deleteLastPathComponent()
            }
            let command = (["python3", "-c", Self.reader, hostname, remotePath]).map(LibraryAnalysisConnection.shellQuote).joined(separator: " ")
            let quotedHosts = "\"" + hosts.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2", "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=" + quotedHosts, target, command]
            process.standardInput = FileHandle.nullDevice
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output; process.standardError = errors
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            lock.lock()
            if cancelled { lock.unlock(); throw CancellationError() }
            do { try process.run(); lock.unlock() } catch { lock.unlock(); throw error }
            let stdout = Capture(limit: 64 * 1024 * 1024), stderr = Capture(limit: 64 * 1024)
            let readers = DispatchGroup()
            readers.enter()
            DispatchQueue.global(qos: .utility).async { stdout.read(output.fileHandleForReading); readers.leave() }
            readers.enter()
            DispatchQueue.global(qos: .utility).async { stderr.read(errors.fileHandleForReading); readers.leave() }
            guard finished.wait(timeout: .now() + 30) == .success else {
                cancel()
                throw HubError.message("获取分析结果超过 30 秒，已终止本次 SSH 请求。")
            }
            guard readers.wait(timeout: .now() + 1) == .success else {
                cancel()
                throw HubError.message("无法完整读取本次 SSH 响应。")
            }
            try checkCancellation()
            let captured = stdout.result()
            guard !captured.tooLarge, !captured.failed, !stderr.result().failed else {
                throw HubError.message("SSH 返回的分析结果过大或读取失败。")
            }
            guard process.terminationStatus == 0 else {
                throw HubError.message("无法读取远端分析结果（SSH 退出码 \(process.terminationStatus)）。")
            }
            struct Envelope: Decodable { let batch_json: String; let sha256: String }
            guard !captured.data.contains(0) else { throw HubError.message("远端响应含无效 NUL，已拒绝导入。") }
            let envelope = try JSONDecoder().decode(Envelope.self, from: captured.data)
            let raw = Data(envelope.batch_json.utf8)
            guard !raw.isEmpty, !raw.contains(0), envelope.sha256.count == 64,
                  SHA256.hash(data: raw).map({ String(format: "%02x", $0) }).joined() == envelope.sha256 else {
                throw HubError.message("分析结果摘要校验失败或包含无效 NUL，已拒绝导入。")
            }
            guard let batch = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  batch["format"] as? String == "xmediahub.analysis.v2", batch["batch_id"] is String, batch["assets"] is [[String: Any]] else {
                throw HubError.message("远端分析结果不是有效的资料库批次。")
            }
            try checkCancellation()
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try inbox.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
                throw HubError.message("分析收件目录必须位于本机磁盘。")
            }
            if let type = try? FileManager.default.attributesOfItem(atPath: destination.path)[.type], type as? FileAttributeType == .typeSymbolicLink {
                throw HubError.message("分析收件文件不能是符号链接。")
            }
            if (try? Data(contentsOf: destination)) != raw {
                try raw.write(to: destination, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            }
            return destination
        }

        private static var reader: String { LibraryAnalysisConnection.remoteReader }
    }
}

@MainActor
enum LibraryBatchAcceptance {
    static var output: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--real-library-qa"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }
    static func run(store: LibraryStore, output: URL) async throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let args = ProcessInfo.processInfo.arguments
        let requestedQuery = args.firstIndex(of: "--timeline-query").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? ""
        var searchChecks: [[String: Any]] = []
        if args.contains("--timeline-acceptance") {
            for query in ["自行车", "小朋友在户外玩耍", "说了妈妈", "飞船在太空战斗"] {
                store.query = query
                await store.prepareSearch()
                let matches = store.searchResults
                searchChecks.append(["query": query, "status": store.searchStatus, "assets": matches.count,
                                     "visual_segments": matches.flatMap(\.segments).filter { $0.matched && $0.channel == "visual" }.count,
                                     "audio_segments": matches.flatMap(\.segments).filter { $0.matched && $0.channel == "audio" }.count,
                                     "top_names": Array(matches.prefix(3).map { $0.asset.name })])
            }
        }
        store.query = requestedQuery
        await store.prepareSearch()
        if let first = store.searchResults.first { store.selectedAssetID = first.asset.id }
        // Optional selection exercise is restricted to an explicitly isolated QA
        // library inside the output folder; never mutate the user's live choices.
        if args.contains("--timeline-acceptance"), args.contains("--library"),
           store.libraryURL.standardizedFileURL.path.hasPrefix(output.standardizedFileURL.path + "/") {
            let candidates = store.searchResults.flatMap { result in result.segments.filter(\.matched).map { (result.asset, $0) } }
            for (asset, segment) in candidates.prefix(2) {
                if let start = segment.target.startMS, let end = segment.target.endMS {
                    store.saveRange(asset: asset, startMS: start, endMS: end, reason: segment.text)
                }
            }
        }
        let snapshot = store.snapshot
        var result: [String: Any] = [
            "library_id": snapshot.id,
            "assets": snapshot.assets.count,
            "versions": snapshot.versions.count,
            "runs": snapshot.runs.count,
            "observations": snapshot.observations.count,
            "coverage_records": snapshot.coverage.count,
            "selections": snapshot.selections.count,
            "annotations": snapshot.annotations.count,
            "example_assets": snapshot.assets.filter(\.isExample).count,
            "provenance": Dictionary(grouping: snapshot.runs, by: \.provenance).mapValues(\.count),
            "error": store.errorMessage as Any? ?? NSNull(),
            "written_at": ISO8601DateFormatter().string(from: Date())
        ]
        result["search_checks"] = searchChecks
        result["displayed_query"] = requestedQuery
        result["search_status"] = store.searchStatus
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("library-report.json"), options: .atomic)
        if !ProcessInfo.processInfo.arguments.contains("--capture-only") {
            result["native_media"] = await LibraryNativeMediaDiagnostics.inspect(store: store)
        }
        result["capture_method"] = "Actual SwiftUI view rendered offscreen in NSHostingView; not a screen capture"
        result["visible_window_verified"] = false
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("library-report.json"), options: .atomic)
        let host = NSHostingView(rootView: LibraryDemoView(store: store))
        let rect = NSRect(x: 0, y: 0, width: 1480, height: 940)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host; host.frame = rect
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw HubError.message("无法渲染资料库视图") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw HubError.message("无法保存资料库视图") }
        try data.write(to: output.appendingPathComponent("media-library.png"), options: .atomic)
        window.contentView = nil; window.close()
    }
}
