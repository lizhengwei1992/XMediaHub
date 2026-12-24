import Foundation
import Darwin
import CryptoKit

struct MediaAsset: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let relative_path: String
    let kind: String
    let duration: Double
    let width: Int
    let height: Int
    let version: String
    var thumbnail_path: String? = nil

    var typeLabel: String { ["video": "视频", "image": "图片", "audio": "音频"][kind] ?? "媒体" }
    var durationLabel: String { Self.timestamp(duration) }
    static func timestamp(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < Double(Int.max / 2) else { return "—" }
        let seconds = Int(value)
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

struct Evidence: Codable, Identifiable, Equatable {
    let id: String
    let asset_id: String
    let asset_version: String
    let start: Double
    let end: Double
    let text: String
    let tags: [String]
    let channel: String
    let model: String

    func isValid(for asset: MediaAsset) -> Bool {
        guard asset_id == asset.id, asset_version == asset.version,
              start.isFinite, end.isFinite, start >= 0, end >= start else { return false }
        if asset.kind == "image" { return start == 0 && end == 0 }
        return end > start && end <= asset.duration + 0.1
    }
    var rangeLabel: String { "\(MediaAsset.timestamp(start)) – \(MediaAsset.timestamp(end))" }
    var channelLabel: String { ["visual": "画面观察", "speech": "语音转录", "metadata": "素材信息"][channel] ?? channel }
}

struct AnalysisJob: Codable, Identifiable, Equatable {
    let id: String
    let asset_id: String
    let state: String
    let progress: Double
    let message: String
    var isActive: Bool { ["queued", "running", "cancel_requested"].contains(state) }
    var stateLabel: String { ["queued": "等待中", "running": "分析中", "cancel_requested": "正在取消", "cancelled": "已取消", "succeeded": "已完成", "failed": "失败", "interrupted": "已中断"][state] ?? state }
}

struct SearchHit: Identifiable, Equatable {
    let id: String
    let evidence: Evidence
    let asset: MediaAsset
    let reason: String
}

struct SavedSelection: Codable, Identifiable, Equatable {
    let id: String
    let assetID: String
    let assetVersion: String
    let start: Double
    let end: Double
    let evidenceID: String?
    let text: String
    var rangeLabel: String { "\(MediaAsset.timestamp(start)) – \(MediaAsset.timestamp(end))" }
}

struct HubConfig: Codable, Equatable {
    var apiURL: String
    var token: String
    var sourceRoot: String
    var outputRoot: String
    var sourceMountSource: String? = nil
    var outputMountSource: String? = nil

    static let empty = HubConfig(apiURL: "http://127.0.0.1:9878", token: "", sourceRoot: "", outputRoot: "")
    func validate() throws {
        guard let url = URL(string: apiURL), url.scheme == "http",
              ["127.0.0.1", "localhost", "[::1]", "::1"].contains(url.host ?? ""),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { throw HubError.message("计算服务须使用本机 SSH 隧道的 HTTP 地址。") }
        guard !token.isEmpty, !token.contains("\n"), !token.contains("\r") else { throw HubError.message("缺少有效的计算服务凭据。") }
        guard sourceRoot.hasPrefix("/"), outputRoot.hasPrefix("/"), sourceRoot != "/", outputRoot != "/",
              !sourceRoot.contains("\0"), !outputRoot.contains("\0") else { throw HubError.message("请配置授权的 NAS 素材和产物目录。") }
    }
}

enum HubError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// File URLs never come from a worker-provided absolute path. Check both lexical
/// containment and resolved containment; inspect the open directory's filesystem.
enum MediaPath {
    static func resolve(relativePath: String, root: URL) throws -> URL {
        guard root.isFileURL, !relativePath.isEmpty, !relativePath.hasPrefix("/"),
              !relativePath.contains("\0"), !relativePath.contains("\\"),
              !relativePath.split(separator: "/", omittingEmptySubsequences: false).contains("..") else {
            throw HubError.message("素材路径不在授权目录中。")
        }
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = resolvedRoot.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.path.hasPrefix(resolvedRoot.path + "/") else { throw HubError.message("素材路径越过授权目录。") }
        return candidate
    }

    static func mountSource(of root: URL) throws -> String {
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw HubError.message("NAS 目录不可访问，请检查 Finder 挂载。") }
        defer { close(descriptor) }
        var info = statfs()
        guard fstatfs(descriptor, &info) == 0 else { throw HubError.message("无法核验 NAS 挂载。") }
        let type = withUnsafeBytes(of: info.f_fstypename) { buffer in
            String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard type == "smbfs" else { throw HubError.message("目录不是有效的 SMB 挂载；不会读取同名本地目录。") }
        return withUnsafeBytes(of: info.f_mntfromname) { buffer in
            String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    static func validate(relativePath: String, root: URL, requireSMB: Bool = true, expectedMountSource: String? = nil) throws -> URL {
        let candidate = try resolve(relativePath: relativePath, root: root)
        if requireSMB {
            let rootSource = try mountSource(of: root)
            if let expectedMountSource, expectedMountSource != rootSource {
                throw HubError.message("NAS 挂载身份已改变，请重新核验配置。")
            }
            // Inspect the file itself too: an unexpected nested mount must not
            // become an authorized source just because its parent is on SMB.
            let descriptor = open(candidate.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw HubError.message("原件离线或文件不存在。") }
            defer { close(descriptor) }
            var info = statfs()
            guard fstatfs(descriptor, &info) == 0 else { throw HubError.message("无法核验媒体文件挂载。") }
            let fileSource = withUnsafeBytes(of: info.f_mntfromname) { buffer in
                String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard fileSource == rootSource else { throw HubError.message("媒体位于授权来源之外的挂载。") }
        }
        let values = try candidate.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw HubError.message("该素材不是普通媒体文件。") }
        return candidate
    }
}


/// Fast content version shared with the NAS worker: size, nanosecond mtime and
/// first/last 64 KiB. This is a change detector, not a full-file integrity hash.
enum MediaVersion {
    struct Signature: Equatable {
        let size: Int64
        let seconds: Int64
        let nanoseconds: Int64
        let device: Int32
        let inode: UInt64
    }
    private static func signature(_ info: stat) -> Signature {
        Signature(size: Int64(info.st_size), seconds: Int64(info.st_mtimespec.tv_sec), nanoseconds: Int64(info.st_mtimespec.tv_nsec), device: info.st_dev, inode: info.st_ino)
    }
    static func signature(of url: URL) throws -> Signature {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw HubError.message("原件不可访问或已替换。") }
        return signature(info)
    }
    static func inspect(_ url: URL) throws -> (version: String, signature: Signature) {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw HubError.message("原件无法读取。") }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw HubError.message("原件不是普通文件。") }
        let snapshot = signature(before)
        let stamp = snapshot.seconds * 1_000_000_000 + snapshot.nanoseconds
        var hash = SHA256()
        hash.update(data: Data("\(snapshot.size):\(stamp)".utf8))
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        hash.update(data: try file.read(upToCount: 65_536) ?? Data())
        if snapshot.size > 65_536 {
            try file.seek(toOffset: UInt64(snapshot.size - 65_536))
            hash.update(data: try file.read(upToCount: 65_536) ?? Data())
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, signature(after) == snapshot else { throw HubError.message("校验期间原件发生变化。") }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), snapshot)
    }
    static func fingerprint(_ url: URL) throws -> String { try inspect(url).version }
}
