import Foundation
import CSQLite

struct CatalogSource: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let root: URL
}

struct CatalogAsset: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let versionID: String
    let sourceID: String
    let sourceName: String
    let relativePath: String
    let filename: String
    let url: URL
    let kind: String
    let duration: Double?
    let capturedAt: Date?
    let byteSize: Int64
    let modifiedAtMS: Int64
    let sampleDigest: String
    let width: Int?
    let height: Int?
    let thumbnailURL: URL?
    let latitude: Double?
    let longitude: Double?
    let captureDay: String?
}

struct CatalogCounts: Sendable {
    let images: Int
    let videos: Int
    var total: Int { images + videos }
}

struct CatalogScanReport: Codable, Sendable {
    var scanned = 0
    var inserted = 0
    var updated = 0
    var unchanged = 0
    var missing = 0
}

enum CatalogValue {
    case text(String), integer(Int64), real(Double), null
}

struct CatalogRow {
    let statement: OpaquePointer
    var columnCount: Int32 { sqlite3_column_count(statement) }
    func string(_ i: Int32) -> String { optionalString(i) ?? "" }
    func optionalString(_ i: Int32) -> String? { sqlite3_column_text(statement, i).map { String(cString: $0) } }
    func integer(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
    func double(_ i: Int32) -> Double? {
        sqlite3_column_type(statement, i) == SQLITE_NULL ? nil : sqlite3_column_double(statement, i)
    }
}

final class CatalogDatabase: @unchecked Sendable {
    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XMediaHub/Workspace/catalog.sqlite")
    }
    let url: URL
    private(set) var libraryID = ""
    let configuredCache: URL?
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    init(url: URL, cacheRoot: URL? = nil) throws {
        configuredCache = cacheRoot
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        guard url.isFileURL else { throw LibraryDataError(message: "请选择本机 SQLite 文件。") }
        self.url = file
        let parent = file.deletingLastPathComponent()
        var probe = parent
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        guard try probe.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw LibraryDataError(message: "活动资料库需要保存在本机磁盘。")
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let failure = error
            sqlite3_close(db)
            db = nil
            throw failure
        }
        do {
            sqlite3_busy_timeout(db, 5000)
            try execute("PRAGMA foreign_keys=ON")
            if try query("PRAGMA user_version", [], { $0.integer(0) }).first == 1,
               try query("SELECT name FROM sqlite_master WHERE name='workspace_catalog'", [], { $0.string(0) }).first != nil {
                let snapshot = parent.appendingPathComponent(file.lastPathComponent + ".v1-" + UUID().uuidString + ".sqlite")
                try backup(to: snapshot)
            }
            libraryID = try transaction {
                let version = try query("PRAGMA user_version") { $0.integer(0) }.first
                if version == 0 {
                    let tables = try query("SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") { $0.string(0) }
                    guard tables.isEmpty else { throw LibraryDataError(message: "所选数据库已有其他用途。") }
                    try createSchema()
                } else if version != 1 && version != 2 {
                    throw LibraryDataError(message: "此资料库版本需要升级客户端。")
                }
                guard let id = try query("SELECT library_id FROM workspace_catalog", [], { $0.string(0) }).first,
                      UUID(uuidString: id) != nil else { throw LibraryDataError(message: "所选文件不是工作台资料库。") }
                if version != 2 { try createEvidenceTables() }
                try createPeopleTables()
                try createPlaceTables()
                return id
            }
            try execute("PRAGMA journal_mode=WAL")
        } catch {
            sqlite3_close(db)
            db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    private var error: LibraryDataError {
        LibraryDataError(message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开工作台资料库。")
    }

    private func createSchema() throws {
        for sql in [
            "CREATE TABLE workspace_catalog (library_id TEXT PRIMARY KEY)",
            "CREATE TABLE sources (id TEXT PRIMARY KEY, name TEXT NOT NULL, root TEXT UNIQUE NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, scan_token TEXT)",
            "CREATE TABLE scopes (source_id TEXT REFERENCES sources, path TEXT NOT NULL, PRIMARY KEY(source_id,path))",
            "CREATE TABLE folders (source_id TEXT REFERENCES sources, path TEXT NOT NULL, parent TEXT NOT NULL, generation TEXT NOT NULL, PRIMARY KEY(source_id,path))",
            "CREATE INDEX children ON folders(source_id,parent,path)",
            """
            CREATE TABLE items (
                id TEXT PRIMARY KEY, source_id TEXT REFERENCES sources NOT NULL, path TEXT NOT NULL,
                folder TEXT NOT NULL, filename TEXT NOT NULL, kind TEXT NOT NULL, version_id TEXT NOT NULL,
                signature TEXT NOT NULL, generation TEXT NOT NULL, present INTEGER NOT NULL, sample_key INTEGER NOT NULL,
                UNIQUE(source_id,path)
            )
            """,
            "CREATE INDEX listing ON items(source_id,folder,present,filename COLLATE NOCASE,id)",
            "CREATE INDEX samples ON items(present,sample_key)",
            "CREATE INDEX item_counts ON items(present,kind,source_id)",
            """
            CREATE TABLE versions (
                id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES items, bytes INTEGER NOT NULL,
                width INTEGER, height INTEGER, duration REAL, capture REAL, capture_day TEXT,
                latitude REAL, longitude REAL, thumbnail TEXT, modified_ms INTEGER NOT NULL, digest TEXT NOT NULL
            )
            """,
            "CREATE INDEX version_asset ON versions(asset_id)",
            "CREATE VIRTUAL TABLE item_terms USING fts5(terms, tokenize='trigram')",
            "PRAGMA user_version=1"
        ] { try execute(sql) }
        try execute("INSERT INTO workspace_catalog VALUES(?)", [.text(UUID().uuidString)])
    }

    func transaction<T>(readOnly: Bool = false, _ operation: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let nested = sqlite3_get_autocommit(db) == 0
        let savepoint = "catalog_" + UUID().uuidString.replacingOccurrences(of:"-",with:"")
        try execute(nested ? "SAVEPOINT \(savepoint)" : (readOnly ? "BEGIN DEFERRED" : "BEGIN IMMEDIATE"))
        do {
            let result = try operation()
            try execute(nested ? "RELEASE SAVEPOINT \(savepoint)" : "COMMIT")
            return result
        } catch {
            if nested {
                try? execute("ROLLBACK TO SAVEPOINT \(savepoint)")
                try? execute("RELEASE SAVEPOINT \(savepoint)")
            } else { try? execute("ROLLBACK") }
            throw error
        }
    }

    func execute(_ sql: String, _ values: [CatalogValue] = []) throws {
        _ = try query(sql, values) { _ in () }
    }

    func query<T>(_ sql: String, _ values: [CatalogValue] = [], _ map: (CatalogRow) throws -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        var candidate: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &candidate, nil) == SQLITE_OK, let statement = candidate else { throw error }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .text(let text): rc = sqlite3_bind_text(statement, index, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .integer(let number): rc = sqlite3_bind_int64(statement, index, number)
            case .real(let number): rc = sqlite3_bind_double(statement, index, number)
            case .null: rc = sqlite3_bind_null(statement, index)
            }
            guard rc == SQLITE_OK else { throw error }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try map(CatalogRow(statement: statement)))
            case SQLITE_DONE: return rows
            default: throw error
            }
        }
    }

    func addSource(root: URL, name: String? = nil) throws -> CatalogSource {
        let normalized = root.standardizedFileURL.resolvingSymlinksInPath()
        guard root.isFileURL, normalized.path != "/",
              try normalized.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw LibraryDataError(message: "请选择可读取的素材文件夹。")
        }
        return try transaction {
            let oldName = try query("SELECT name FROM sources WHERE root=?", [.text(normalized.path)]) { $0.string(0) }.first
            let label = name ?? oldName ?? normalized.lastPathComponent
            try execute("""
                INSERT INTO sources(id,name,root) VALUES(?,?,?)
                ON CONFLICT(root) DO UPDATE SET enabled=1, name=excluded.name
                """, [.text(UUID().uuidString), .text(label), .text(normalized.path)])
            guard let source = try sources().first(where: { $0.root.path == normalized.path }) else { throw error }
            if let oldName, oldName != label {
                try execute("DELETE FROM item_terms WHERE rowid IN (SELECT rowid FROM items WHERE source_id=?)", [.text(source.id)])
                try execute("""
                    INSERT INTO item_terms(rowid,terms)
                    SELECT i.rowid,i.path || ' ' || ? || ' ' || coalesce(v.capture_day,'')
                    FROM items i JOIN versions v ON v.id=i.version_id WHERE i.source_id=?
                    """, [.text(label),.text(source.id)])
            }
            return source
        }
    }

    func sources() throws -> [CatalogSource] {
        try query("SELECT id,name,root FROM sources WHERE enabled=1 ORDER BY name,id") {
            CatalogSource(id: $0.string(0), name: $0.string(1), root: URL(fileURLWithPath: $0.string(2), isDirectory: true))
        }
    }

    func removeSource(id: String) throws {
        try execute("UPDATE sources SET enabled=0, scan_token=NULL WHERE id=?", [.text(id)])
    }

    func scanScopes(sourceID: String) throws -> [String] {
        try query("SELECT path FROM scopes WHERE source_id=? ORDER BY path", [.text(sourceID)]) { $0.string(0) }
    }

    func folders(sourceID: String, parent: String = "") throws -> [String] {
        try query("""
            SELECT f.path FROM folders f JOIN sources s ON s.id=f.source_id
            WHERE f.source_id=? AND f.parent=? AND s.enabled ORDER BY f.path
            """, [.text(sourceID), .text(parent)]) { $0.string(0) }
    }

    static var selectItems: String { selectItems(withEvidence: false) }

    static func selectItems(withEvidence: Bool) -> String {
        """
        SELECT i.id,v.id,s.id,s.name,s.root,i.path,i.filename,i.kind,v.bytes,v.width,v.height,
               v.duration,v.capture,v.capture_day,v.latitude,v.longitude,v.thumbnail,v.modified_ms,v.digest\(withEvidence ? ",e.payload" : "")
        FROM items i JOIN versions v ON v.id=i.version_id JOIN sources s ON s.id=i.source_id
        """
    }

    func decode(_ row: CatalogRow) throws -> CatalogAsset {
        let path = row.string(5)
        guard Self.validRelative(path), !path.isEmpty else { throw LibraryDataError(message: "索引中的相对路径无效。") }
        return CatalogAsset(id: row.string(0), versionID: row.string(1), sourceID: row.string(2), sourceName: row.string(3),
                            relativePath: path, filename: row.string(6),
                            url: URL(fileURLWithPath: row.string(4)).appendingPathComponent(path),
                            kind: row.string(7), duration: row.double(11), capturedAt: row.double(12).map(Date.init(timeIntervalSince1970:)),
                            byteSize: row.integer(8), modifiedAtMS: row.integer(17), sampleDigest: row.string(18), width: row.double(9).map(Int.init), height: row.double(10).map(Int.init),
                            thumbnailURL: row.optionalString(16).map { URL(fileURLWithPath: $0) }, latitude: row.double(14),
                            longitude: row.double(15), captureDay: row.optionalString(13))
    }

    static func validRelative(_ path: String) -> Bool {
        path.isEmpty || path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0")
        }
    }

    func assets(sourceID: String, folder: String, offset: Int = 0, limit: Int = 80) throws -> [CatalogAsset] {
        try query(Self.selectItems + """
             WHERE i.source_id=? AND i.folder=? AND i.present=1 AND s.enabled=1
             ORDER BY i.filename COLLATE NOCASE,i.id LIMIT ? OFFSET ?
            """, [.text(sourceID), .text(folder), .integer(Int64(min(500,max(0,limit)))), .integer(Int64(max(0,offset)))], decode)
    }

    func assets(sourceID: String, folder: String, after cursor: CatalogAsset?, limit: Int = 80) throws -> [CatalogAsset] {
        var sql = Self.selectItems + " WHERE i.source_id=? AND i.folder=? AND i.present=1 AND s.enabled=1"
        var values: [CatalogValue] = [.text(sourceID), .text(folder)]
        if let cursor {
            let parent = cursor.relativePath.split(separator: "/").dropLast().joined(separator: "/")
            guard sourceID == cursor.sourceID, folder == parent else { throw LibraryDataError(message: "分页位置属于其他目录。") }
            sql += " AND (i.filename COLLATE NOCASE,i.id) > (?,?)"
            values += [.text(cursor.filename),.text(cursor.id)]
        }
        sql += " ORDER BY i.filename COLLATE NOCASE,i.id LIMIT ?"
        values.append(.integer(Int64(min(500,max(0,limit)))))
        return try query(sql, values, decode)
    }

    func asset(id: String) throws -> CatalogAsset? {
        try query(Self.selectItems + " WHERE i.id=? AND i.present=1 AND s.enabled=1", [.text(id)], decode).first
    }

    func search(_ text: String, kind: String? = nil, limit: Int = 80, within versionIDs: [String]? = nil) throws -> [CatalogAsset] {
        let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var filter = ["i.present=1", "s.enabled=1"]
        var values: [CatalogValue] = []
        // A follow-up is limited to the exact versions in the previous reply.
        // Filter before LIMIT, including when that reply was empty.
        if let versionIDs {
            guard !versionIDs.isEmpty else { return [] }
            filter.append("v.id IN (SELECT value FROM json_each(?))")
            values.append(.text(String(decoding: try JSONEncoder().encode(versionIDs), as: UTF8.self)))
        }
        if let kind {
            filter.append("i.kind=?")
            values.append(.text(kind))
        }
        for term in terms {
            let metadata: String
            let evidence: String
            if term.unicodeScalars.count >= 3 {
                metadata = "i.rowid IN (SELECT rowid FROM item_terms WHERE item_terms MATCH ?)"
                evidence = "e.rowid IN (SELECT rowid FROM evidence_terms WHERE evidence_terms MATCH ?)"
                values.append(.text("\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""))
            } else {
                metadata = "instr(lower(i.path || ' ' || s.name || ' ' || coalesce(v.capture_day,'')),lower(?))>0"
                evidence = "instr(lower(e.text),lower(?))>0"
                values.append(.text(term))
            }
            // Each term can come from a different confirmed/observed dimension,
            // e.g. a named person plus an object in the visual description.
            filter.append("""
                (\(metadata) OR EXISTS(
                  SELECT 1 FROM people_asset_assignments a
                  JOIN people_entities p ON p.id=a.person_id
                  WHERE a.version_id=v.id AND p.merged_into IS NULL AND instr(lower(p.name),lower(?))>0)
                OR EXISTS(SELECT 1 FROM catalog_evidence e WHERE e.version_id=v.id AND e.status IN ('present','uncertain')
                  AND NOT EXISTS(SELECT 1 FROM catalog_evidence n WHERE n.supersedes=e.id) AND \(evidence))
                OR EXISTS(SELECT 1 FROM catalog_place_bindings b JOIN catalog_place_cache c ON c.cell_id=b.cell_id
                  WHERE b.version_id=v.id AND c.status='resolved' AND b.latitude=v.latitude AND b.longitude=v.longitude
                  AND instr(lower(coalesce(json_extract(c.payload,'$.country'),'')||' '||
                    coalesce(json_extract(c.payload,'$.administrativeArea'),'')||' '||
                    coalesce(json_extract(c.payload,'$.locality'),'')||' '||coalesce(json_extract(c.payload,'$.subAdministrativeArea'),'')),lower(?))>0))
                """)
            values.append(.text(term))
            values.append(.text(term.unicodeScalars.count >= 3 ? "\"" + term.replacingOccurrences(of:"\"",with:"\"\"") + "\"" : term))
            values.append(.text(term))
        }
        values.append(.integer(Int64(min(500,max(limit,0)))))
        return try query(Self.selectItems + " WHERE " + filter.joined(separator: " AND ") +
                         " ORDER BY v.capture_day DESC,i.filename COLLATE NOCASE,i.id LIMIT ?", values, decode)
    }

    func counts() throws -> CatalogCounts {
        let rows = try query("""
            SELECT i.kind,COUNT(*) FROM items i JOIN sources s ON s.id=i.source_id
            WHERE i.present=1 AND s.enabled=1 GROUP BY i.kind
            """) { ($0.string(0), Int($0.integer(1))) }
        let grouped = Dictionary(uniqueKeysWithValues: rows)
        return CatalogCounts(images: grouped["image"] ?? 0, videos: grouped["video"] ?? 0)
    }

    func sample(limit: Int = 1000) throws -> [CatalogAsset] {
        let count = min(max(0,limit),1000)
        let pivot = CatalogValue.integer(Int64.random(in: 0...Int64.max))
        var result = try sample(pivot: pivot, older: false, count: count)
        if result.count < count {
            result += try sample(pivot: pivot, older: true, count: count - result.count)
        }
        return result
    }

    /// Samples unseen members through the bounded sample index.
    func replacement(excluding ids: Set<String>) throws -> CatalogAsset? {
        try replacements(excluding: ids, limit: 1).first
    }

    func replacements(excluding ids: Set<String>, limit: Int = 10) throws -> [CatalogAsset] {
        guard ids.count <= 1000 else { throw LibraryDataError(message: "球面同时最多展示 1000 项。") }
        let count = min(10, max(0, limit))
        guard count > 0 else { return [] }
        let pivot = CatalogValue.integer(Int64.random(in: 0...Int64.max))
        let excluded = ids.map(CatalogValue.text)
        let placeholders = Array(repeating: "?", count: excluded.count).joined(separator: ",")
        let filter = excluded.isEmpty ? "" : " AND i.id NOT IN (" + placeholders + ")"
        var result: [CatalogAsset] = []
        for op in [">=", "<"] {
            let sql = Self.selectItems + " WHERE i.present=1 AND s.enabled=1 AND i.sample_key " + op +
                " ?" + filter + " ORDER BY i.sample_key LIMIT ?"
            result += try query(sql, [pivot] + excluded + [.integer(Int64(count - result.count))], decode)
            if result.count == count { break }
        }
        return result
    }

    private func sample(pivot: CatalogValue, older: Bool, count: Int) throws -> [CatalogAsset] {
        let op = older ? "<" : ">="
        return try query(Self.selectItems + " WHERE i.present=1 AND s.enabled=1 AND sample_key \(op) ? ORDER BY sample_key LIMIT ?",
                         [pivot, .integer(Int64(count))], decode)
    }

    /// SQLite produces a consistent snapshot locally before it is copied to the backup destination.
    func backup(to destination: URL) throws {
        let fm = FileManager.default
        guard destination.isFileURL, !fm.fileExists(atPath: destination.path) else {
            throw LibraryDataError(message: "请为备份选择一个新的文件名。")
        }
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite")
        defer { try? fm.removeItem(at: temp) }
        try execute("VACUUM INTO ?", [.text(temp.path)])
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".xmh-backup-" + UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: temp, to: staging)
        try fm.moveItem(at: staging, to: destination)
    }
}
