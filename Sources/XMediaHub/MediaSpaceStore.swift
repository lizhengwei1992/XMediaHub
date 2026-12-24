import Foundation
import Combine
import Darwin

@MainActor
final class MediaSpaceStore: ObservableObject {
    // Do not share queue slots with the library's background playback/preview reads.
    // Keeping original access separate also lets a clicked item bypass cover requests.
    private static let originalIO = LibraryMediaIO(maxConcurrentReads: 2)
    private static let thumbnailIO = LibraryMediaIO(maxConcurrentReads: 4)
    @Published private(set) var manifest: MediaSpaceManifest?
    @Published var selectedID: String?
    @Published private(set) var error: String?
    @Published private(set) var isLoading = false
    private let arguments: [String]
    private let activeURL: URL
    private let explicitManifestURL: URL?
    private(set) var loadedManifestURL: URL?
    init(manifestURL: URL? = nil, activeURL: URL = MediaSpaceStore.defaultActiveURL, arguments: [String] = ProcessInfo.processInfo.arguments) {
        explicitManifestURL = manifestURL; self.activeURL = activeURL; self.arguments = arguments
    }
    nonisolated static var defaultActiveURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XmediaHub/Experiments/MediaSpace/active.json")
    }
    var items: [MediaSpaceItem] { manifest?.items ?? [] }
    var selectedItem: MediaSpaceItem? { items.first { $0.id == selectedID } }
    var sortedItems: [MediaSpaceItem] { items.sorted { $0.localSortKey < $1.localSortKey } }
    var locatedCount: Int { items.filter { $0.location?.isMappable == true }.count }
    var datedCount: Int { items.filter { $0.dayKey != nil }.count }
    var dayGroups: [MediaSpaceDayGroup] {
        let groups = Dictionary(grouping: sortedItems) { $0.dayKey ?? "unknown-date" }
        let keys = groups.keys.filter { $0 != "unknown-date" }.sorted() + (groups["unknown-date"] == nil ? [] : ["unknown-date"])
        return keys.map { key in .init(id: key, date: key == "unknown-date" ? nil : key, title: key == "unknown-date" ? "拍摄日期未知 / 不完整" : key.replacingOccurrences(of: "-", with: "."), items: groups[key] ?? []) }
    }
    func source(for item: MediaSpaceItem) -> MediaSpaceSource? { manifest?.roots.first { $0.id == item.sourceID } }

    /// Reads two small local JSON documents at most; never scans or registers source media.
    func load(force: Bool = false) async {
        guard !isLoading, force || manifest == nil else { return }
        isLoading = true; error = nil
        let args = arguments, pointer = activeURL, explicit = explicitManifestURL
        let result: Result<(MediaSpaceManifest, URL), Error> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { try MediaSpaceLocalLoader.load(explicit: explicit, arguments: args, activeURL: pointer) })
            }
        }
        defer { isLoading = false }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let (value, url)):
            manifest = value; loadedManifestURL = url
            if !value.items.contains(where: { $0.id == selectedID }) { selectedID = value.items.first?.id }
        case .failure(let issue):
            error = (issue as? MediaSpaceError)?.message ?? "无法读取本机素材空间清单，请检查 JSON 格式与文件权限。"
        }
    }

    /// Resolve at the moment of access on the bounded media I/O queue. The returned
    /// canonical path remains inside the registered real root, including symlink checks.
    func sourceURL(for item: MediaSpaceItem) async -> URL? {
        guard let item = items.first(where: { $0.id == item.id }), let source = source(for: item),
              (try? MediaSpacePaths.relative(item.relativePath)) != nil else { return nil }
        let candidate = URL(fileURLWithPath: source.macPath, isDirectory: true).appendingPathComponent(item.relativePath).path
        return await Self.originalIO.read(timeout: 20) { MediaSpaceFileAccess.resolve(candidate, within: source.macPath) }
    }
    func thumbnailURL(for item: MediaSpaceItem) async -> URL? {
        guard let item = items.first(where: { $0.id == item.id }), let path = item.thumbnailPath,
              let root = manifest?.thumbnailRoots?.first(where: { MediaSpacePaths.contains(path, root: $0) }) else { return nil }
        return await Self.thumbnailIO.read(timeout: 20) { MediaSpaceFileAccess.resolve(path, within: root) }
    }
}

private enum MediaSpaceLocalLoader {
    private struct Active: Decodable { let manifestPath: String }
    static func load(explicit: URL?, arguments: [String], activeURL: URL) throws -> (MediaSpaceManifest, URL) {
        let url: URL
        if let explicit { url = explicit }
        else if let index = arguments.firstIndex(of: "--media-space-manifest") {
            guard arguments.indices.contains(index + 1), !arguments[index + 1].hasPrefix("--") else { throw MediaSpaceError("--media-space-manifest 缺少本机清单路径。") }
            url = URL(fileURLWithPath: try MediaSpacePaths.absolute(arguments[index + 1]))
        } else {
            let active = try JSONDecoder().decode(Active.self, from: readLocal(activeURL, limit: 64 * 1024))
            url = URL(fileURLWithPath: try MediaSpacePaths.absolute(active.manifestPath))
        }
        let value = try JSONDecoder().decode(MediaSpaceManifest.self, from: readLocal(url, limit: 64 * 1024 * 1024))
        try value.validate()
        return (value, url)
    }
    private static func readLocal(_ url: URL, limit: Int) throws -> Data {
        guard url.isFileURL else { throw MediaSpaceError("实验清单必须是本机 JSON 文件。") }
        _ = try MediaSpacePaths.absolute(url.path)
        // Check ancestors from the local root down: never first inspect a child
        // through an unchecked symlink that might point at a remote mount.
        var ancestor = URL(fileURLWithPath: "/", isDirectory: true)
        for part in url.path.split(separator: "/") {
            ancestor.appendPathComponent(String(part))
            if let attributes = try? FileManager.default.attributesOfItem(atPath: ancestor.path), attributes[.type] as? FileAttributeType == .typeSymbolicLink { throw MediaSpaceError("本机清单路径不能经过符号链接。") }
        }
        guard try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else { throw MediaSpaceError("实验清单须保存在本机磁盘；媒体仍可留在 NAS。") }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw MediaSpaceError("无法打开本机实验清单。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 && info.st_size <= limit else { throw MediaSpaceError("实验清单必须是大小受限的普通 JSON 文件。") }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw MediaSpaceError("实验清单超过允许大小。") }
        return data
    }
}

enum MediaSpaceFileAccess {
    static func resolve(_ candidate: String, within root: String) -> URL? {
        guard MediaSpacePaths.contains(candidate, root: root) else { return nil }
        let rootURL = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let sourceURL = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().standardizedFileURL
        guard MediaSpacePaths.contains(sourceURL.path, root: rootURL.path),
              (try? rootURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              (try? sourceURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return sourceURL
    }
}
