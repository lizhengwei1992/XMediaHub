import Foundation
import Combine
import Darwin

/// Copies encoded packets. Keyframe expansion is intentional and is recorded in manifest.json.
@MainActor
final class LibraryMediaExporter: ObservableObject {
    @Published private(set) var isExporting = false
    @Published private(set) var progress = 0.0
    @Published private(set) var status = "直接裁剪 · 不重新编码"
    @Published private(set) var outputURL: URL?
    @Published private(set) var errorMessage: String?
    private var job: LibraryExportJob?

    static func suggestedDestination(snapshot: LibrarySnapshot) -> URL? {
        if let source = snapshot.sources.first(where: { $0.kind == "nas" }) {
            let root = URL(fileURLWithPath: source.rootPath).standardizedFileURL
            if root.pathComponents.count > 3, root.pathComponents[1] == "Volumes" {
                return URL(fileURLWithPath: "/Volumes/" + root.pathComponents[2])
                    .appendingPathComponent("videocut/xmediahub-library-v2/exports", isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("XmediaHub Exports", isDirectory: true)
    }

    func export(snapshot: LibrarySnapshot, libraryURL: URL, destinationRoot: URL, requiresSharedDestination: Bool = true) async {
        guard !isExporting else { return }
        isExporting = true; progress = 0; errorMessage = nil; outputURL = nil
        status = "核验选段与原件版本…"
        let work = LibraryExportJob(snapshot: snapshot, libraryURL: libraryURL, destinationRoot: destinationRoot, requiresSharedDestination: requiresSharedDestination)
        job = work
        defer { isExporting = false; job = nil }
        do {
            let output = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) { [weak self] in
                    try work.run { completed, total, message in
                        Task { @MainActor [weak self] in
                            self?.progress = Double(completed) / Double(max(1, total))
                            self?.status = message
                        }
                    }
                }.value
            } onCancel: { work.cancel() }
            outputURL = output; progress = 1
            status = "已导出 \(snapshot.selections.count) 个文件 · 无重编码 · 范围见 manifest.json"
        } catch {
            errorMessage = error.localizedDescription
            status = "导出未完成 · 原件保持不变"
        }
    }
    func cancel() { job?.cancel(); status = "正在停止导出…" }
}

struct LibraryExportPlan {
    let selection: LibrarySelection
    let asset: LibraryAsset
    let version: LibraryVersion
    let target: LibraryTarget
    let source: URL
    let sourceRoot: URL
    let requestedStart: Double
    let requestedEnd: Double?

    static func make(snapshot: LibrarySnapshot) throws -> [Self] {
        guard !snapshot.selections.isEmpty else { throw HubError.message("请先选择要导出的片段或图片。") }
        return try snapshot.selections.map { selection in
            guard let target = snapshot.targets.first(where: { $0.id == selection.targetID }),
                  let version = snapshot.versions.first(where: { $0.id == target.versionID }),
                  let asset = snapshot.assets.first(where: { $0.id == version.assetID }),
                  let fingerprint = version.fingerprint, !fingerprint.isEmpty else {
                throw HubError.message("选段缺少可验证的素材版本，无法导出。")
            }
            guard target.kind == "whole" || (target.kind == "interval" && asset.kind != "image") else {
                throw HubError.message("单一时间点不能直接裁剪，请选择有起止时间的片段。")
            }
            let start = target.kind == "whole" ? 0 : Double(target.startMS ?? -1) / 1000
            let endMS = target.kind == "whole" ? version.durationMS : target.endMS
            let end = endMS.map { Double($0) / 1000 }
            if asset.kind != "image" {
                guard let end, let duration = version.durationMS, start >= 0, end > start,
                      end * 1000 <= Double(duration) else { throw HubError.message("片段时间区间无效或超过固定版本的时长。") }
            }
            // Resolve the pinned version only. Never silently substitute a newer file.
            let locations = snapshot.locations.filter { $0.versionID == version.id && $0.available }
            for location in locations {
                guard let source = snapshot.sources.first(where: { $0.id == location.sourceID }) else { continue }
                let root = URL(fileURLWithPath: source.rootPath)
                guard let url = try? MediaPath.validate(relativePath: location.relativePath, root: root, requireSMB: source.kind == "nas"),
                      (try? MediaVersion.fingerprint(url)) == fingerprint else { continue }
                return Self(selection: selection, asset: asset, version: version, target: target, source: url,
                            sourceRoot: root, requestedStart: start, requestedEnd: end)
            }
            throw HubError.message("\(asset.name)：固定版本原件离线或指纹已变化，已停止导出。")
        }
    }

    static func validateDestination(_ root: URL, snapshot: LibrarySnapshot, libraryURL: URL, requiresSharedDestination: Bool = true) throws {
        guard root.isFileURL, root.path != "/" else { throw HubError.message("请选择独立的导出文件夹。") }
        let path = canonicalDestination(root).path
        let protected = [libraryURL] + snapshot.sources.map { URL(fileURLWithPath: $0.rootPath) }
        guard !protected.contains(where: {
            let parent = canonicalDestination($0).path
            return path == parent || path.hasPrefix(parent + "/")
        }) else { throw HubError.message("导出文件夹不能位于原件目录或资料库内部，请选择独立产物目录。") }
        var existing = root.standardizedFileURL
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
        let nasSources = snapshot.sources.filter { $0.kind == "nas" }
        if requiresSharedDestination && !nasSources.isEmpty {
            guard let outputMount = try? MediaPath.mountSource(of: existing),
                  nasSources.contains(where: { (try? MediaPath.mountSource(of: URL(fileURLWithPath: $0.rootPath))) == outputMount }) else {
                throw HubError.message("NAS 素材的导出产物需保存在已挂载 NAS 的独立文件夹中。")
            }
        }
    }
    private static func canonicalDestination(_ url: URL) -> URL {
        // Foundation may not resolve ancestor symlinks when the final folder
        // doesn't exist yet. Resolve the deepest existing ancestor explicitly.
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missing.append(ancestor.lastPathComponent); ancestor.deleteLastPathComponent()
        }
        var resolved = ancestor.resolvingSymlinksInPath()
        for component in missing.reversed() { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL
    }
}

struct LibraryExportPacket: Decodable {
    let stream_index: Int
    let pts_time: String?
    let duration_time: String?
    let flags: String?
    let data_hash: String?
    var time: Double? { pts_time.flatMap(Double.init) }
    var end: Double? { time.map { $0 + (duration_time.flatMap(Double.init) ?? 0) } }
    var isKeyframe: Bool { flags?.contains("K") == true }
}

/// Synchronous I/O lives in a detached task. Cancellation/timeout only stops this job's subprocess.
final class LibraryExportJob: @unchecked Sendable {
    let snapshot: LibrarySnapshot
    let libraryURL: URL
    let destinationRoot: URL
    let requiresSharedDestination: Bool
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?
    private var logs: URL?
    init(snapshot: LibrarySnapshot, libraryURL: URL, destinationRoot: URL, requiresSharedDestination: Bool = true) {
        self.snapshot = snapshot; self.libraryURL = libraryURL; self.destinationRoot = destinationRoot
        self.requiresSharedDestination = requiresSharedDestination
    }
    func cancel() {
        lock.lock(); cancelled = true; let active = process; lock.unlock()
        if active?.isRunning == true { active?.terminate() }
    }
    private func checkCancellation() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw HubError.message("导出已取消；已产生的文件保留在本次独立目录，清单标记为未完成。") }
    }
    static func executable(_ name: String) throws -> URL {
        for path in ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/"] {
            let url = URL(fileURLWithPath: path + name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw HubError.message("无重编码导出需要本机安装 FFmpeg（缺少 \(name)）。")
    }
    static func copyArguments(source: URL, output: URL, start: Double, end: Double, video: Bool) -> [String] {
        ["-hide_banner", "-v", "error", "-nostdin", "-n", "-ss", decimal(start), "-i", source.path,
         "-t", decimal(end - start), "-map", "0:V?", "-map", "0:a?", "-c", "copy",
         "-map_metadata", "0", "-avoid_negative_ts", "make_zero"] +
        (video && output.pathExtension == "mov" ? ["-movflags", "+faststart"] : []) + [output.path]
    }
    static func alignedRange(start: Double, end: Double, duration: Double, packets: [LibraryExportPacket]) throws -> (Double, Double) {
        let keys = packets.filter(\.isKeyframe).compactMap(\.time).sorted()
        guard let first = keys.last(where: { $0 <= start + 0.0001 }) else {
            throw HubError.message("无法找到起点之前的关键帧，已停止无重编码导出。")
        }
        let last = keys.first(where: { $0 >= end - 0.0001 }) ?? (end >= duration - 0.05 ? duration : nil)
        guard let last, last > first else { throw HubError.message("无法确定终点之后的关键帧，已停止导出。") }
        return (max(0, first), min(duration, last))
    }
    private static func decimal(_ n: Double) -> String { String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), n) }

    func run(progress: (Int, Int, String) -> Void = { _, _, _ in }) throws -> URL {
        try checkCancellation()
        let plans = try LibraryExportPlan.make(snapshot: snapshot)
        try LibraryExportPlan.validateDestination(destinationRoot, snapshot: snapshot, libraryURL: libraryURL, requiresSharedDestination: requiresSharedDestination)
        let ffmpeg = try Self.executable("ffmpeg"), ffprobe = try Self.executable("ffprobe")
        let logRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XmediaHub/Export Jobs/" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: logRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        logs = logRoot
        try FileManager.default.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        try LibraryExportPlan.validateDestination(destinationRoot, snapshot: snapshot, libraryURL: libraryURL, requiresSharedDestination: requiresSharedDestination)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let output = destinationRoot.appendingPathComponent("XmediaHub-" + stamp + "-" + UUID().uuidString.prefix(8), isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        var records: [[String: Any]] = []
        func writeManifest(_ state: String, error: String? = nil) throws {
            var json: [String: Any] = ["format": "xmediahub.stream-copy-export.v1", "state": state,
                "library_id": snapshot.id, "created_at": stamp, "reencoded": false,
                "boundary_policy": "Expand video to surrounding keyframes; actual primary-stream source packet bounds are measured. Audio packet boundaries may differ.",
                "stream_policy": "Copy playable video/audio streams; omit attached thumbnails, subtitles and proprietary telemetry/data streams.",
                "source_integrity_method": "size + mtime_ns + first/last 64KiB SHA256 change detector, not full-file hash",
                "planned_count": plans.count, "files": records]
            if let error { json["error"] = error }
            try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("manifest.json"), options: .atomic)
        }
        try writeManifest("running")
        do {
            for (index, plan) in plans.enumerated() {
                try checkCancellation()
                progress(index, plans.count, "\(index + 1)/\(plans.count) · 核验并裁剪 \(plan.asset.name)")
                let before = try MediaVersion.inspect(plan.source)
                guard before.version == plan.version.fingerprint else { throw HubError.message("导出前原件发生变化。") }
                let stem = String(format: "%03d-", index + 1) + safeName(plan.source.deletingPathExtension().lastPathComponent)
                var record: [String: Any] = ["selection_id": plan.selection.id, "asset_id": plan.asset.id,
                    "version_id": plan.version.id, "source_fingerprint": before.version,
                    "requested_start_seconds": plan.requestedStart, "source_name": plan.asset.name]
                if let end = plan.requestedEnd { record["requested_end_seconds"] = end }
                if plan.asset.kind == "image" {
                    let file = output.appendingPathComponent(stem + "." + plan.source.pathExtension)
                    try FileManager.default.copyItem(at: plan.source, to: file)
                    guard try contentsEqual(plan.source, file) else { throw HubError.message("图片复制校验失败。") }
                    record["file"] = file.lastPathComponent; record["mode"] = "byte-copy"; record["bytes_equal"] = true
                } else {
                    let sourceInfo = try probeInfo(plan.source, executable: ffprobe)
                    let streams = sourceInfo["streams"] as? [[String: Any]] ?? []
                    let video = streams.first { ($0["codec_type"] as? String) == "video" && (($0["disposition"] as? [String: Int])?["attached_pic"] ?? 0) == 0 }
                    let primary = video ?? streams.first { ($0["codec_type"] as? String) == "audio" }
                    guard let primary, let primaryIndex = primary["index"] as? Int,
                          let duration = plan.requestedEnd.map({ max($0, Double(plan.version.durationMS ?? 0) / 1000) }) else {
                        throw HubError.message("无法读取可裁剪的音视频轨道。")
                    }
                    var start = plan.requestedStart, end = plan.requestedEnd!
                    if video != nil {
                        let a = try packets(plan.source, ffprobe: ffprobe, stream: String(primaryIndex),
                                            interval: "\(Self.decimal(max(0, start - 2)))%\(Self.decimal(min(duration, start + 120)))", hashes: false)
                        let b = end - start < 110 ? a : try packets(plan.source, ffprobe: ffprobe, stream: String(primaryIndex),
                                            interval: "\(Self.decimal(max(0, end - 2)))%\(Self.decimal(min(duration, end + 120)))", hashes: false)
                        (start, end) = try Self.alignedRange(start: start, end: end, duration: duration, packets: a + b)
                    }
                    let ext = video == nil ? "mka" : (["mp4", "mov", "m4v"].contains(plan.source.pathExtension.lowercased()) ? "mov" : "mkv")
                    let file = output.appendingPathComponent(stem + "." + ext)
                    let args = Self.copyArguments(source: plan.source, output: file, start: start, end: end, video: video != nil)
                    _ = try runProcess(ffmpeg, arguments: args, timeout: 3600)
                    progress(index, plans.count, "\(index + 1)/\(plans.count) · 核验原始压缩包与实际边界")
                    let copied = try packets(file, ffprobe: ffprobe, stream: video == nil ? "a:0" : "v:0", interval: nil, hashes: true)
                    let original = try packets(plan.source, ffprobe: ffprobe, stream: String(primaryIndex),
                        interval: "\(Self.decimal(max(0, start - 2)))%\(Self.decimal(min(duration, end + 2)))", hashes: true)
                    guard !copied.isEmpty, video == nil || copied.first?.isKeyframe == true else {
                        throw HubError.message("导出没有以可解码关键帧开始，文件保留为未完成产物。")
                    }
                    // Match an ordered contiguous sequence, not a hash dictionary: identical
                    // silence packets can occur repeatedly at different source timestamps.
                    let hashes = copied.compactMap(\.data_hash)
                    let candidates = original.indices.filter { original[$0].data_hash == hashes.first && $0 + copied.count <= original.count }
                    guard hashes.count == copied.count,
                          let sequenceStart = candidates.first(where: { offset in
                              zip(original[offset..<(offset + copied.count)], hashes).allSatisfy { $0.data_hash == $1 }
                          }) else {
                        throw HubError.message("导出压缩包与原件不一致，未将该文件标记为成功。")
                    }
                    let verified = Array(original[sequenceStart..<(sequenceStart + copied.count)])
                    let outputInfo = try probeInfo(file, executable: ffprobe)
                    let outputStreams = outputInfo["streams"] as? [[String: Any]] ?? []
                    let desired = streams.filter { ($0["codec_type"] as? String) == "video" && (($0["disposition"] as? [String: Int])?["attached_pic"] ?? 0) == 0 } +
                                  streams.filter { ($0["codec_type"] as? String) == "audio" }
                    guard desired.map({ $0["codec_name"] as? String }) == outputStreams.filter({ ["video", "audio"].contains($0["codec_type"] as? String ?? "") }).map({ $0["codec_name"] as? String }) else {
                        throw HubError.message("导出音视频轨道未完整保留。")
                    }
                    record["file"] = file.lastPathComponent; record["mode"] = "stream-copy"
                    record["aligned_start_seconds"] = start; record["aligned_end_seconds"] = end
                    record["actual_primary_source_start_seconds"] = verified.compactMap(\.time).min()
                    record["actual_primary_source_end_seconds"] = verified.compactMap(\.end).max()
                    record["verified_primary_packets"] = verified.count
                    record["packet_sha256_match"] = true
                    record["codecs"] = desired.compactMap { $0["codec_name"] as? String }
                    record["omitted_source_stream_indices"] = streams.filter { stream in !desired.contains { ($0["index"] as? Int) == (stream["index"] as? Int) } }.compactMap { $0["index"] as? Int }
                    record["output_duration_seconds"] = (outputInfo["format"] as? [String: Any])?["duration"]
                }
                let after = try MediaVersion.inspect(plan.source)
                guard before.signature == after.signature, before.version == after.version else { throw HubError.message("导出期间原件发生变化；产物未标记成功。") }
                record["source_unchanged"] = true
                records.append(record); try writeManifest("running")
                progress(index + 1, plans.count, "已完成 \(index + 1)/\(plans.count)")
            }
            try writeManifest("completed")
            return output
        } catch {
            try? writeManifest("incomplete", error: error.localizedDescription)
            throw HubError.message(error.localizedDescription + "\n本次产物与清单：" + output.path)
        }
    }

    private func safeName(_ name: String) -> String {
        String(name.unicodeScalars.map { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ ")).contains($0) ? String($0) : "_" }.joined().prefix(100))
    }
    private func contentsEqual(_ a: URL, _ b: URL) throws -> Bool {
        let fa = try FileHandle(forReadingFrom: a), fb = try FileHandle(forReadingFrom: b)
        defer { try? fa.close(); try? fb.close() }
        while true {
            try checkCancellation()
            let a = try fa.read(upToCount: 1024 * 1024) ?? Data(), b = try fb.read(upToCount: 1024 * 1024) ?? Data()
            if a != b { return false }; if a.isEmpty { return true }
        }
    }
    private func probeInfo(_ url: URL, executable: URL) throws -> [String: Any] {
        let raw = try runProcess(executable, arguments: ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path], timeout: 90)
        guard let value = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else { throw HubError.message("无法解析媒体轨道。") }
        return value
    }
    private func packets(_ url: URL, ffprobe: URL, stream: String, interval: String?, hashes: Bool) throws -> [LibraryExportPacket] {
        var args = ["-v", "error", "-select_streams", stream]
        if let interval { args += ["-read_intervals", interval] }
        args += ["-show_packets", "-show_entries", "packet=stream_index,pts_time,duration_time,flags" + (hashes ? ",data_hash" : "")]
        if hashes { args += ["-show_data_hash", "sha256"] }
        args += ["-of", "json", url.path]
        struct Envelope: Decodable { let packets: [LibraryExportPacket] }
        return try JSONDecoder().decode(Envelope.self, from: runProcess(ffprobe, arguments: args, timeout: 1800)).packets
    }
    private func runProcess(_ executable: URL, arguments: [String], timeout: TimeInterval) throws -> Data {
        try checkCancellation()
        guard let logs else { throw HubError.message("导出日志目录未初始化。") }
        let id = UUID().uuidString
        let stdoutURL = logs.appendingPathComponent(id + ".stdout"), stderrURL = logs.appendingPathComponent(id + ".stderr")
        FileManager.default.createFile(atPath: stdoutURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let stdout = try FileHandle(forWritingTo: stdoutURL), stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stdout.close(); try? stderr.close() }
        let child = Process(); child.executableURL = executable; child.arguments = arguments
        child.standardInput = FileHandle.nullDevice; child.standardOutput = stdout; child.standardError = stderr
        lock.lock(); process = child; lock.unlock()
        defer { lock.lock(); process = nil; lock.unlock() }
        try child.run()
        let deadline = Date().addingTimeInterval(timeout)
        while child.isRunning {
            lock.lock(); let stopped = cancelled; lock.unlock()
            let size = (try? stdoutURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if stopped || Date() > deadline || size > 256 * 1024 * 1024 {
                child.terminate()
                let grace = Date().addingTimeInterval(2)
                while child.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.05) }
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                child.waitUntilExit()
                try checkCancellation()
                throw HubError.message("媒体处理超时或校验输出超过限制；未改写原件。")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        child.waitUntilExit(); try checkCancellation()
        guard child.terminationStatus == 0 else {
            let details = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? "未知媒体处理错误"
            throw HubError.message("\(executable.lastPathComponent) 失败：" + String(details.suffix(2500)))
        }
        return try Data(contentsOf: stdoutURL)
    }
}
