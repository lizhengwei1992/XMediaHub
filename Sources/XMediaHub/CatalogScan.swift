import Foundation
import UniformTypeIdentifiers
import Darwin

extension CatalogDatabase {
    /// A successful enumeration retires missing entries only within the selected folder.
    /// Reads and thumbnail generation happen outside SQLite write transactions.
    func scan(sourceID: String, relativeFolder: String, mediaKind: String? = nil) throws -> CatalogScanReport {
        let fm = FileManager.default
        guard mediaKind == nil || ["image","video"].contains(mediaKind!) else { throw LibraryDataError(message: "不支持的素材筛选类型。") }
        guard Self.validRelative(relativeFolder), let source = try sources().first(where: { $0.id == sourceID }) else {
            throw LibraryDataError(message: "请重新选择来源和有效的相对文件夹。")
        }
        let root = source.root.standardizedFileURL
        let target = relativeFolder.isEmpty ? root : root.appendingPathComponent(relativeFolder, isDirectory: true)
        guard target.resolvingSymlinksInPath().standardizedFileURL.path == target.path else {
            throw LibraryDataError(message: "素材目录包含符号链接，请选择实际的原片目录。")
        }
        let volumePath = try root.resourceValues(forKeys: [.volumeURLKey]).volume?.path
        if root.path.hasPrefix("/Volumes/"), volumePath == "/" || volumePath == nil {
            throw LibraryDataError(message: "素材卷尚未挂载。")
        }
        let startIdentity = try Self.directoryIdentity(target)
        let cache = try thumbnailCache(excluding: sources().map(\.root))
        let excluded = Self.exclusions(source: source, cache: cache)
        guard !excluded(target) else { throw LibraryDataError(message: "请选择原片目录，当前目录已排除。") }
        if let path = UserDefaults.standard.string(forKey: "workbench.exportRoot"), path.hasPrefix("/") {
            try validateExportExclusion(path, source: source, target: target)
        }
        // A rejected request must not invalidate another scan already processing this source.
        let token = UUID().uuidString
        try execute("UPDATE sources SET scan_token=? WHERE id=? AND enabled=1", [.text(token), .text(sourceID)])

        func ensureCurrent() throws {
            let active = try query("SELECT scan_token FROM sources WHERE id=? AND enabled=1", [.text(sourceID)]) { $0.string(0) }.first
            guard active == token else { throw LibraryDataError(message: "此扫描已被较新的扫描取代，或来源已移除。") }
        }
        func directory(_ path: String) throws {
            guard !path.isEmpty else { return }
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            try execute("""
                INSERT INTO folders(source_id,path,parent,generation) VALUES(?,?,?,?)
                ON CONFLICT(source_id,path) DO UPDATE SET generation=excluded.generation
                """, [.text(sourceID), .text(path), .text(parent), .text(token)])
        }
        var report = CatalogScanReport()
        try transaction {
            try ensureCurrent()
            var ancestor = ""
            for name in relativeFolder.split(separator: "/") {
                ancestor = ancestor.isEmpty ? String(name) : ancestor + "/" + name
                try directory(ancestor)
            }
        }
        var traversalError: Error?
        let keys: Set<URLResourceKey> = [.isDirectoryKey,.isRegularFileKey,.isSymbolicLinkKey,.isAliasFileKey,.isPackageKey]
        guard let entries = fm.enumerator(at: target, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles,.skipsPackageDescendants],
                                          errorHandler: { _, error in traversalError = error; return false }) else {
            throw LibraryDataError(message: "无法列举素材文件夹。")
        }
        for case let url as URL in entries {
            try Task.checkCancellation()
            let info = try url.resourceValues(forKeys: keys)
            if excluded(url) || info.isSymbolicLink == true || info.isAliasFile == true || info.isPackage == true {
                if info.isDirectory == true { entries.skipDescendants() }
                continue
            }
            let filePath = url.standardizedFileURL.path
            guard filePath.hasPrefix(root.path + "/") else { throw LibraryDataError(message: "素材超出登记来源。") }
            let path = String(filePath.dropFirst(root.path.count + 1))
            guard Self.validRelative(path) else { throw LibraryDataError(message: "无法安全定位此文件。") }
            if info.isDirectory == true {
                try transaction { try ensureCurrent(); try directory(path) }
                continue
            }
            guard info.isRegularFile == true, let kind = Self.kind(url), mediaKind == nil || mediaKind == kind else { continue }
            let stamp = try CatalogFileIdentity.read(url)
            let existing = try query("""
                SELECT i.id,i.version_id,i.signature,v.thumbnail FROM items i JOIN versions v ON v.id=i.version_id
                WHERE i.source_id=? AND i.path=?
                """, [.text(sourceID), .text(path)]) { ($0.string(0),$0.string(1),$0.string(2),$0.optionalString(3)) }.first
            let unchanged = existing?.2 == stamp.signature
            let id = existing?.0 ?? UUID().uuidString
            let version = unchanged ? existing!.1 : UUID().uuidString
            let cover = cache?.appendingPathComponent(version + ".jpg")
            let needsCover = cover.map { existing?.3 != $0.path || !fm.fileExists(atPath: $0.path) } ?? false
            var metadata: CatalogMetadata?
            if !unchanged || needsCover {
                metadata = autoreleasepool { CatalogMetadata.read(url: url, kind: kind, cache: cover) }
                guard stamp == (try CatalogFileIdentity.read(url)) else {
                    throw LibraryDataError(message: "素材采集过程中发生变更，请重试本目录。")
                }
            }
            try transaction {
                try ensureCurrent()
                if unchanged {
                    try execute("UPDATE items SET generation=?,present=1 WHERE id=?", [.text(token), .text(id)])
                    if let thumbnail = metadata?.thumbnail {
                        try execute("UPDATE versions SET thumbnail=? WHERE id=?", [.text(thumbnail.path), .text(version)])
                    }
                } else if let metadata {
                    let folder = path.split(separator: "/").dropLast().joined(separator: "/")
                    try execute("""
                        INSERT INTO items(id,source_id,path,folder,filename,kind,version_id,signature,generation,present,sample_key)
                        VALUES(?,?,?,?,?,?,?,?,?,1,?)
                        ON CONFLICT(source_id,path) DO UPDATE SET version_id=excluded.version_id,signature=excluded.signature,
                        generation=excluded.generation,present=1,kind=excluded.kind
                        """, [.text(id),.text(sourceID),.text(path),.text(folder),.text(url.lastPathComponent),.text(kind),.text(version),
                              .text(stamp.signature),.text(token),.integer(Int64.random(in: 0...Int64.max))])
                    try execute("""
                        INSERT INTO versions(id,asset_id,bytes,width,height,duration,capture,capture_day,latitude,longitude,thumbnail,modified_ms,digest)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """, [.text(version),.text(id),.integer(stamp.bytes),metadata.width.map { .integer(Int64($0)) } ?? .null,
                              metadata.height.map { .integer(Int64($0)) } ?? .null,metadata.duration.map(CatalogValue.real) ?? .null,
                              metadata.date.map { .real($0.timeIntervalSince1970) } ?? .null,metadata.day.map(CatalogValue.text) ?? .null,
                              metadata.latitude.map(CatalogValue.real) ?? .null,metadata.longitude.map(CatalogValue.real) ?? .null,
                              metadata.thumbnail.map { .text($0.path) } ?? .null,.integer(stamp.modifiedMS),.text(stamp.digest)])
                    let rowID = try query("SELECT rowid FROM items WHERE id=?", [.text(id)]) { $0.integer(0) }[0]
                    try execute("DELETE FROM item_terms WHERE rowid=?", [.integer(rowID)])
                    try execute("INSERT INTO item_terms(rowid,terms) VALUES(?,?)", [.integer(rowID),.text([path, source.name, metadata.day ?? ""].joined(separator: " "))])
                }
            }
            report.scanned += 1
            if unchanged { report.unchanged += 1 }
            else if existing == nil { report.inserted += 1 }
            else { report.updated += 1 }
        }
        if let traversalError { throw traversalError }
        guard try Self.directoryIdentity(target) == startIdentity else { throw LibraryDataError(message: "扫描时目录挂载发生变化。") }
        let prefix = relativeFolder.isEmpty ? "" : relativeFolder + "/"
        try transaction {
            try ensureCurrent()
            let scope: [CatalogValue] = [.text(sourceID), .text(token), .text(prefix), .text(prefix)]
            let unseen = "source_id=? AND generation!=? AND substr(path,1,length(?))=?"
            let itemFilter = unseen + (mediaKind == nil ? "" : " AND kind=?")
            let itemScope = scope + (mediaKind.map { [CatalogValue.text($0)] } ?? [])
            report.missing = try query("SELECT count(*) FROM items WHERE present=1 AND " + itemFilter, itemScope) { Int($0.integer(0)) }[0]
            try execute("UPDATE items SET present=0 WHERE present=1 AND " + itemFilter, itemScope)
            // Partial media-kind scans cannot prove a folder or a prior full scope is gone.
            if mediaKind == nil {
                try execute("DELETE FROM folders WHERE " + unseen, scope)
                try execute("DELETE FROM scopes WHERE source_id=? AND substr(path,1,length(?))=?", [.text(sourceID),.text(prefix),.text(prefix)])
                let covered = try scanScopes(sourceID: sourceID).contains { $0.isEmpty || relativeFolder.hasPrefix($0 + "/") }
                if !covered {
                    try execute("INSERT OR IGNORE INTO scopes VALUES(?,?)", [.text(sourceID),.text(relativeFolder)])
                }
            }
            try execute("UPDATE sources SET scan_token=NULL WHERE id=?", [.text(sourceID)])
        }
        return report
    }

    func validateExportExclusion(_ path: String, source: CatalogSource, target: URL) throws {
        let export = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        guard export.hasPrefix(target.path + "/") else { return }
        let prefix = String(export.dropFirst(source.root.path.count + 1)) + "/"
        let conflicts = try query("""
            SELECT 1 FROM items WHERE source_id=? AND present=1 AND substr(path,1,length(?))=? LIMIT 1
            """, [.text(source.id), .text(prefix), .text(prefix)]) { _ in true }
        if !conflicts.isEmpty {
            throw LibraryDataError(message: "当前导出目录中已有登记的原片。请先在设置中更改导出目录，避免扫描时遗漏这些素材。")
        }
    }

    private static func directoryIdentity(_ url: URL) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw LibraryDataError(message: "目录不可访问，请检查卷和目录授权。")
        }
        return "\(info.st_dev):\(info.st_ino)"
    }

    private static func kind(_ url: URL) -> String? {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return nil }
        if type.conforms(to: .image) { return "image" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "video" }
        return nil
    }

    private func thumbnailCache(excluding sources: [URL]) throws -> URL? {
        let configured = UserDefaults.standard.string(forKey: "workbench.cacheRoot")
        let root = configuredCache ?? configured.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let folder = root.appendingPathComponent("XMediaHub-Thumbnails/" + libraryID, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard !sources.contains(where: { folder.path == $0.path || folder.path.hasPrefix($0.path + "/") }) else {
            throw LibraryDataError(message: "缩略图缓存位于原片来源内，请先调整缓存位置。")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func exclusions(source: CatalogSource, cache: URL?) -> (URL) -> Bool {
        let roots = ["workbench.exportRoot","workbench.creationOutput","workbench.backupRoot"]
            .compactMap { UserDefaults.standard.string(forKey: $0) }
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
            + [cache?.path].compactMap { $0 }
        let ignored: Set<String> = ["#recycle","@eadir","$recycle.bin","system volume information"]
        return { url in
            let path = url.standardizedFileURL.path
            let components = path.dropFirst(source.root.standardizedFileURL.path.count).split(separator: "/").map { $0.lowercased() }
            if components.contains(where: { $0.hasPrefix(".") || ignored.contains($0) }) { return true }
            if source.root.lastPathComponent.lowercased() == "dj_action6",
               let first = components.first, ["xmediahub","videocut"].contains(first) { return true }
            return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }
}
