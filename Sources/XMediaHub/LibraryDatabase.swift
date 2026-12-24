import Foundation
import CSQLite

struct LibraryDataError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct LibraryCollectionArchive: Codable, Equatable {
    let format: String
    let libraryID: String
    let collection: LibraryCollection
    let selections: [LibrarySelection]
    let targets: [LibraryTarget]
    let versions: [LibraryVersion]
    let assets: [LibraryAsset]
    let observations: [LibraryObservation]
    let resultSets: [LibraryResultSet]
    let runs: [LibraryAnalysisRun]
    let coverage: [LibraryCoverage]
    let dimensions: [LibraryDimension]
    let timeUnit: String
}

/// Small demo data sets use transactional row replacement. The database file and
/// immutable collection revisions survive; no source media is ever opened here.
final class LibraryDatabase {
    private var db: OpaquePointer?
    private let encoder: JSONEncoder = {
        let result = JSONEncoder(); result.outputFormatting = [.sortedKeys]; return result
    }()
    private let decoder = JSONDecoder()
    private let tables = ["assets", "versions", "sources", "locations", "targets", "dimensions", "runs", "result_sets", "coverage", "observations", "preferences", "annotations", "collections", "selections"]

    private let enrichmentTables = ["extraction_runs", "evidence_scopes", "properties", "media_relations", "derived_artifacts"]

    init(url: URL) throws {
        var existingParent = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: existingParent.path), existingParent.path != "/" {
            existingParent.deleteLastPathComponent()
        }
        guard try existingParent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal != false else {
            throw LibraryDataError(message: "活动资料库须放在本机磁盘；NAS 可用于原件、派生产物和备份。")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open library"
            if let db { sqlite3_close(db) }; db = nil
            throw LibraryDataError(message: message)
        }
        do {
            sqlite3_busy_timeout(db, 2000)
            let version = Int(try strings("PRAGMA user_version").first ?? "0") ?? -1
            guard version == 0 || version == 2 || version == 3 else { throw LibraryDataError(message: "资料库结构版本 \(version) 暂不支持；原库未被改写。") }
            if version == 0 {
                guard try strings("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'").isEmpty else { throw LibraryDataError(message: "无法识别资料库结构；不会重置已有数据库。") }
                try createSchema()
            }
            guard try strings("PRAGMA quick_check").first == "ok" else { throw LibraryDataError(message: "资料库完整性检查未通过；请恢复备份。") }
            if version == 2 {
                _ = try load(includeEnrichment: false)
                try backupBeforeMigration(url: url)
                try migrateV2()
            }
            try execute("PRAGMA foreign_keys=ON")
            try execute("PRAGMA journal_mode=WAL")
        } catch { sqlite3_close(db); db = nil; throw error }
    }
    deinit { if let db { sqlite3_close(db) } }

    private func createSchema() throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("CREATE TABLE library_meta(id TEXT PRIMARY KEY, name TEXT NOT NULL, schema_version INTEGER NOT NULL CHECK(schema_version=3))")
            try execute("CREATE TABLE assets(id TEXT PRIMARY KEY, current_version_id TEXT NOT NULL, payload TEXT NOT NULL)")
            try execute("CREATE TABLE versions(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE sources(id TEXT PRIMARY KEY, payload TEXT NOT NULL)")
            try execute("CREATE TABLE locations(id TEXT PRIMARY KEY, version_id TEXT NOT NULL REFERENCES versions(id), source_id TEXT NOT NULL REFERENCES sources(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE targets(id TEXT PRIMARY KEY, version_id TEXT NOT NULL REFERENCES versions(id), kind TEXT NOT NULL CHECK(kind IN ('whole','point','interval')), payload TEXT NOT NULL)")
            try execute("CREATE TABLE dimensions(id TEXT PRIMARY KEY, payload TEXT NOT NULL)")
            try execute("CREATE TABLE runs(id TEXT PRIMARY KEY, version_id TEXT NOT NULL REFERENCES versions(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE result_sets(id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES runs(id), dimension_id TEXT NOT NULL REFERENCES dimensions(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE coverage(id TEXT PRIMARY KEY, result_set_id TEXT NOT NULL REFERENCES result_sets(id), target_id TEXT NOT NULL REFERENCES targets(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE observations(id TEXT PRIMARY KEY, result_set_id TEXT NOT NULL REFERENCES result_sets(id), target_id TEXT NOT NULL REFERENCES targets(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE preferences(id TEXT PRIMARY KEY, version_id TEXT NOT NULL REFERENCES versions(id), dimension_id TEXT NOT NULL REFERENCES dimensions(id), result_set_id TEXT NOT NULL REFERENCES result_sets(id), payload TEXT NOT NULL, UNIQUE(version_id,dimension_id))")
            try execute("CREATE TABLE annotations(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id), payload TEXT NOT NULL)")
            try execute("CREATE TABLE collections(id TEXT PRIMARY KEY, payload TEXT NOT NULL)")
            try execute("CREATE TABLE selections(id TEXT PRIMARY KEY, collection_id TEXT NOT NULL REFERENCES collections(id), target_id TEXT NOT NULL REFERENCES targets(id), observation_id TEXT REFERENCES observations(id), payload TEXT NOT NULL, UNIQUE(collection_id,target_id))")
            try execute("CREATE TABLE collection_revisions(collection_id TEXT NOT NULL, revision INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(collection_id,revision))")
            try execute("CREATE INDEX observation_scope ON observations(result_set_id,target_id)")
            try execute("CREATE INDEX target_version ON targets(version_id)")
            try createEnrichmentTables()
            try execute("PRAGMA user_version=3")
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func createEnrichmentTables() throws {
        try execute("CREATE TABLE extraction_runs(id TEXT PRIMARY KEY, version_id TEXT NOT NULL REFERENCES versions(id), payload TEXT NOT NULL)")
        try execute("CREATE TABLE evidence_scopes(id TEXT PRIMARY KEY, target_id TEXT NOT NULL REFERENCES targets(id), payload TEXT NOT NULL)")
        try execute("CREATE TABLE properties(id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES extraction_runs(id), scope_id TEXT NOT NULL REFERENCES evidence_scopes(id), field TEXT NOT NULL, status TEXT NOT NULL, payload TEXT NOT NULL)")
        try execute("CREATE TABLE media_relations(id TEXT PRIMARY KEY, from_version_id TEXT NOT NULL REFERENCES versions(id), to_version_id TEXT NOT NULL REFERENCES versions(id), run_id TEXT NOT NULL REFERENCES extraction_runs(id), kind TEXT NOT NULL, payload TEXT NOT NULL)")
        try execute("CREATE TABLE derived_artifacts(id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES extraction_runs(id), scope_id TEXT NOT NULL REFERENCES evidence_scopes(id), payload TEXT NOT NULL)")
        try execute("CREATE INDEX property_field_scope ON properties(field,scope_id,status)")
        try execute("CREATE INDEX relation_destination ON media_relations(to_version_id,kind)")
    }

    private func backupBeforeMigration(url: URL) throws {
        let backupURL = url.deletingLastPathComponent().appendingPathComponent("catalog.pre-v3." + UUID().uuidString + ".sqlite")
        var backup: OpaquePointer?
        guard sqlite3_open_v2(backupURL.path, &backup, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let backup else {
            if let backup { sqlite3_close(backup) }
            throw LibraryDataError(message: "无法备份旧资料库；升级未开始。")
        }
        defer { sqlite3_close(backup) }
        guard let operation = sqlite3_backup_init(backup, "main", db, "main") else { throw LibraryDataError(message: "旧资料库备份初始化失败；升级未开始。") }
        let result = sqlite3_backup_step(operation, -1)
        let finish = sqlite3_backup_finish(operation)
        guard result == SQLITE_DONE && finish == SQLITE_OK else { throw LibraryDataError(message: "旧资料库备份未完成；升级未开始。") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
    }

    private func migrateV2() throws {
        try execute("BEGIN IMMEDIATE")
        do {
            // The v2 metadata table has CHECK(schema_version=2); rebuild only this tiny table.
            // All evidence rows and immutable collection revisions remain untouched.
            try execute("ALTER TABLE library_meta RENAME TO library_meta_v2")
            try execute("CREATE TABLE library_meta(id TEXT PRIMARY KEY, name TEXT NOT NULL, schema_version INTEGER NOT NULL CHECK(schema_version=3))")
            try execute("INSERT INTO library_meta SELECT id,name,3 FROM library_meta_v2")
            try execute("DROP TABLE library_meta_v2")
            try createEnrichmentTables()
            try execute("PRAGMA user_version=3")
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func load(includeEnrichment: Bool = true) throws -> LibrarySnapshot? {
        let ids = try strings("SELECT id FROM library_meta")
        guard let id = ids.first else {
            for table in tables + (includeEnrichment ? enrichmentTables : []) + ["collection_revisions"] {
                guard try strings("SELECT COUNT(*) FROM \(table)").first == "0" else {
                    throw LibraryDataError(message: "资料库身份记录缺失，但仍有历史数据；不会重新初始化或覆盖它。")
                }
            }
            return nil
        }
        guard ids.count == 1 else { throw LibraryDataError(message: "资料库身份不唯一。") }
        var s = LibrarySnapshot(id: id, name: try strings("SELECT name FROM library_meta").first ?? "资料库")
        s.schemaVersion = Int(try strings("SELECT schema_version FROM library_meta").first ?? "0") ?? 0
        s.assets = try rows("assets"); s.versions = try rows("versions"); s.sources = try rows("sources")
        s.locations = try rows("locations"); s.targets = try rows("targets"); s.dimensions = try rows("dimensions")
        s.runs = try rows("runs"); s.resultSets = try rows("result_sets"); s.coverage = try rows("coverage")
        s.observations = try rows("observations"); s.preferences = try rows("preferences")
        s.annotations = try rows("annotations"); s.collections = try rows("collections"); s.selections = try rows("selections")
        if includeEnrichment {
            let enrichment = LibraryEnrichment(runs: try rows("extraction_runs"), scopes: try rows("evidence_scopes"), properties: try rows("properties"), relations: try rows("media_relations"), artifacts: try rows("derived_artifacts"))
            s.enrichment = enrichment.isEmpty ? nil : enrichment
        }
        try Self.validate(s)
        return s
    }

    func save(_ s: LibrarySnapshot) throws {
        guard s.schemaVersion == 3 else { throw LibraryDataError(message: "请先升级旧快照到 v3 再保存。") }
        try Self.validate(s)
        let old = try load()
        if let old {
            guard old.id == s.id else { throw LibraryDataError(message: "不能替换资料库身份。") }
            try Self.unchanged(old.versions, s.versions)
            try Self.unchanged(old.targets, s.targets)
            try Self.unchanged(old.runs, s.runs)
            try Self.unchanged(old.resultSets, s.resultSets)
            try Self.unchanged(old.observations, s.observations)
            try Self.unchanged(old.coverage, s.coverage)
            try Self.unchanged(old.annotations, s.annotations)
            let before = old.enrichment ?? LibraryEnrichment(), after = s.enrichment ?? LibraryEnrichment()
            try Self.unchanged(before.runs, after.runs)
            try Self.unchanged(before.scopes, after.scopes)
            try Self.unchanged(before.properties, after.properties)
            try Self.unchanged(before.relations, after.relations)
            try Self.unchanged(before.artifacts, after.artifacts)
            for collection in old.collections {
                guard let next = s.collections.first(where: { $0.id == collection.id }), next.revision >= collection.revision else { throw LibraryDataError(message: "集合历史不能倒退或删除。") }
                let before = old.selections.filter { $0.collectionID == collection.id }
                let after = s.selections.filter { $0.collectionID == collection.id }
                if before != after && next.revision <= collection.revision { throw LibraryDataError(message: "修改集合必须创建新版本。") }
            }
        }
        try execute("BEGIN IMMEDIATE")
        do {
            for table in ["derived_artifacts", "media_relations", "properties", "evidence_scopes", "extraction_runs", "selections", "annotations", "preferences", "observations", "coverage", "result_sets", "runs", "targets", "locations", "versions", "assets", "sources", "dimensions", "collections"] { try execute("DELETE FROM \(table)") }
            try execute("DELETE FROM library_meta")
            try execute("INSERT INTO library_meta VALUES(?,?,3)", [s.id, s.name])
            for x in s.assets { try insert("assets", [x.id, x.currentVersionID], x) }
            for x in s.versions { try insert("versions", [x.id, x.assetID], x) }
            for x in s.sources { try insert("sources", [x.id], x) }
            for x in s.locations { try insert("locations", [x.id, x.versionID, x.sourceID], x) }
            for x in s.targets { try insert("targets", [x.id, x.versionID, x.kind], x) }
            for x in s.dimensions { try insert("dimensions", [x.id], x) }
            for x in s.runs { try insert("runs", [x.id, x.versionID], x) }
            for x in s.resultSets { try insert("result_sets", [x.id, x.runID, x.dimensionID], x) }
            for x in s.coverage { try insert("coverage", [x.id, x.resultSetID, x.targetID], x) }
            for x in s.observations { try insert("observations", [x.id, x.resultSetID, x.targetID], x) }
            for x in s.preferences { try insert("preferences", [x.id, x.versionID, x.dimensionID, x.resultSetID], x) }
            for x in s.annotations { try insert("annotations", [x.id, x.assetID], x) }
            for x in s.collections { try insert("collections", [x.id], x) }
            for x in s.selections { try insert("selections", [x.id, x.collectionID, x.targetID, x.observationID], x) }
            if let e = s.enrichment {
                for x in e.runs { try insert("extraction_runs", [x.id, x.versionID], x) }
                for x in e.scopes { try insert("evidence_scopes", [x.id, x.targetID], x) }
                for x in e.properties { try insert("properties", [x.id, x.runID, x.scopeID, x.field, x.status], x) }
                for x in e.relations { try insert("media_relations", [x.id, x.fromVersionID, x.toVersionID, x.runID, x.kind], x) }
                for x in e.artifacts { try insert("derived_artifacts", [x.id, x.runID, x.scopeID], x) }
            }
            for collection in s.collections {
                let exists = try strings("SELECT payload FROM collection_revisions WHERE collection_id=? AND revision=?", [collection.id, String(collection.revision)])
                if exists.isEmpty {
                    let archive = Self.archive(s, collection: collection)
                    let text = String(decoding: try encoder.encode(archive), as: UTF8.self)
                    try execute("INSERT INTO collection_revisions VALUES(?,?,?)", [collection.id, String(collection.revision), text])
                }
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func collectionArchive(id: String, revision: Int) throws -> LibraryCollectionArchive {
        guard let text = try strings("SELECT payload FROM collection_revisions WHERE collection_id=? AND revision=?", [id, String(revision)]).first else { throw LibraryDataError(message: "找不到该集合版本。") }
        return try decoder.decode(LibraryCollectionArchive.self, from: Data(text.utf8))
    }

    private static func archive(_ s: LibrarySnapshot, collection: LibraryCollection) -> LibraryCollectionArchive {
        let selections = s.selections.filter { $0.collectionID == collection.id }
        let evidenceIDs = Set(selections.compactMap(\.observationID))
        let observations = s.observations.filter { evidenceIDs.contains($0.id) }
        let resultIDs = Set(observations.map(\.resultSetID))
        let results = s.resultSets.filter { resultIDs.contains($0.id) }
        let coverage = s.coverage.filter { resultIDs.contains($0.resultSetID) }
        let targetIDs = Set(selections.map(\.targetID) + coverage.map(\.targetID) + observations.map(\.targetID))
        let targets = s.targets.filter { targetIDs.contains($0.id) }
        let versionIDs = Set(targets.map(\.versionID))
        let versions = s.versions.filter { versionIDs.contains($0.id) }
        let assetIDs = Set(versions.map(\.assetID))
        let archivedAssets = s.assets.filter { assetIDs.contains($0.id) }.map { asset -> LibraryAsset in
            var copy = asset
            if !versionIDs.contains(copy.currentVersionID), let pinned = versions.first(where: { $0.assetID == copy.id }) {
                copy.currentVersionID = pinned.id
            }
            return copy
        }
        let runIDs = Set(results.map(\.runID))
        let dimensionIDs = Set(results.map(\.dimensionID))
        return LibraryCollectionArchive(format: "xmediahub.selection-manifest.v2", libraryID: s.id, collection: collection, selections: selections, targets: targets, versions: versions, assets: archivedAssets, observations: observations, resultSets: results, runs: s.runs.filter { runIDs.contains($0.id) }, coverage: coverage, dimensions: s.dimensions.filter { dimensionIDs.contains($0.id) }, timeUnit: "millisecond; half-open intervals [start,end); source-version coordinates")
    }

    private static func unchanged<T: Identifiable & Equatable>(_ before: [T], _ after: [T]) throws where T.ID: Hashable {
        let next = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
        for row in before where next[row.id] != row { throw LibraryDataError(message: "历史版本、观察和人工修订不可覆盖；请新增记录。") }
    }

    static func validate(_ s: LibrarySnapshot) throws {
        func require(_ condition: Bool, _ message: String) throws { if !condition { throw LibraryDataError(message: message) } }
        func index<T: Identifiable>(_ values: [T]) throws -> [T.ID: T] where T.ID: Hashable {
            try require(Set(values.map(\.id)).count == values.count, "资料库存在重复 ID。")
            return Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
        }
        try require([2, 3].contains(s.schemaVersion) && (s.schemaVersion == 3 || s.enrichment == nil) && !s.id.isEmpty, "资料库版本或身份无效。")
        let assets = try index(s.assets), versions = try index(s.versions), sources = try index(s.sources)
        let targets = try index(s.targets), dimensions = try index(s.dimensions), runs = try index(s.runs)
        let results = try index(s.resultSets), observations = try index(s.observations), annotations = try index(s.annotations), collections = try index(s.collections)
        _ = try index(s.locations); _ = try index(s.coverage); _ = try index(s.preferences); _ = try index(s.selections)
        for x in s.assets { try require(versions[x.currentVersionID]?.assetID == x.id && ["video","audio","image"].contains(x.kind), "素材当前版本或类型不匹配。") }
        for x in s.versions { try require(assets[x.assetID] != nil && x.byteSize >= 0 && x.revision > 0 && (x.durationMS == nil || x.durationMS! >= 0), "素材版本无效。") }
        for x in s.locations {
            try require(versions[x.versionID] != nil && sources[x.sourceID] != nil, "文件位置引用无效。")
            try require(!x.relativePath.isEmpty && !x.relativePath.hasPrefix("/") && !x.relativePath.contains("\\") && !x.relativePath.contains("\0") && !x.relativePath.split(separator: "/").contains(".."), "文件位置越过来源范围。")
        }
        for x in s.targets {
            guard let version = versions[x.versionID] else { throw LibraryDataError(message: "选段源版本不存在。") }
            switch x.kind {
            case "whole": try require(x.startMS == nil && x.endMS == nil, "整素材引用不能伪装成零长度区间。")
            case "point": try require(x.startMS != nil && x.startMS! >= 0 && x.endMS == nil && version.durationMS != nil && x.startMS! < version.durationMS!, "时间点不在素材范围内。")
            case "interval": try require(x.startMS != nil && x.endMS != nil && x.startMS! >= 0 && x.endMS! > x.startMS! && version.durationMS != nil && x.endMS! <= version.durationMS!, "时间区间越界或为空。")
            default: throw LibraryDataError(message: "未知目标类型。")
            }
        }
        for x in s.runs { try require(versions[x.versionID] != nil, "分析输入版本不存在。") }
        for x in s.resultSets { try require(runs[x.runID] != nil && dimensions[x.dimensionID] != nil, "结果集来源或维度不存在。") }
        for x in s.observations {
            try require(results[x.resultSetID] != nil && targets[x.targetID] != nil && runs[results[x.resultSetID]!.runID]?.versionID == targets[x.targetID]?.versionID, "观察关联了不同素材版本。")
            let payload = try JSONSerialization.jsonObject(with: Data(x.valueJSON.utf8), options: .fragmentsAllowed)
            let type = dimensions[results[x.resultSetID]!.dimensionID]!.valueType
            try require((type == "text" && payload is String) || (type == "object" && payload is [String:Any]) || (type == "number" && payload is NSNumber), "观察值不符合维度类型。")
        }
        for x in s.coverage {
            try require(results[x.resultSetID] != nil && targets[x.targetID] != nil && runs[results[x.resultSetID]!.runID]?.versionID == targets[x.targetID]?.versionID, "覆盖范围与结果版本不匹配。")
            let target = targets[x.targetID]!, duration = versions[target.versionID]!.durationMS ?? 0
            try require(x.sampleMS.allSatisfy { $0 >= (target.startMS ?? 0) && $0 < (target.endMS ?? duration) }, "抽样时刻不在覆盖目标范围内。")
        }
        for x in s.preferences {
            guard let result = results[x.resultSetID] else { throw LibraryDataError(message: "采用的结果集不存在。") }
            try require(result.dimensionID == x.dimensionID && runs[result.runID]?.versionID == x.versionID, "采用结果的维度或版本不匹配。")
        }
        for x in s.annotations {
            try require(assets[x.assetID] != nil, "备注对应的素材不存在。")
            if let prior = x.supersedesID { try require(prior != x.id && annotations[prior]?.assetID == x.assetID && annotations[prior]!.createdAt <= x.createdAt, "人工修订链无效。") }
        }
        for x in s.collections { try require(x.revision >= 1, "集合版本必须为正数。") }
        for x in s.selections {
            try require(collections[x.collectionID] != nil && targets[x.targetID] != nil, "集合选段引用无效。")
            if let id = x.observationID { try require(observations[id]?.targetID == x.targetID, "选段证据与源区间不一致。") }
        }
        try s.enrichment?.validate(in: s)
    }

    private func insert<T: Encodable>(_ table: String, _ keys: [String?], _ value: T) throws {
        let payload = String(decoding: try encoder.encode(value), as: UTF8.self)
        let values = keys + [payload]
        try execute("INSERT INTO \(table) VALUES(\(Array(repeating:"?",count:values.count).joined(separator:",")))", values)
    }
    private func rows<T: Decodable>(_ table: String) throws -> [T] {
        try strings("SELECT payload FROM \(table) ORDER BY rowid").map { try decoder.decode(T.self, from: Data($0.utf8)) }
    }
    private func statement(_ sql: String, _ values: [String?]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            if let value { sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) }
            else { sqlite3_bind_null(statement, Int32(index + 1)) }
        }
        return statement
    }
    private func execute(_ sql: String, _ values: [String?] = []) throws {
        let statement = try statement(sql, values); defer { sqlite3_finalize(statement) }
        let rc = sqlite3_step(statement)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw failure() }
    }
    private func strings(_ sql: String, _ values: [String?] = []) throws -> [String] {
        let statement = try statement(sql, values); defer { sqlite3_finalize(statement) }
        var result: [String] = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { return result }
            guard rc == SQLITE_ROW else { throw failure() }
            if let text = sqlite3_column_text(statement, 0) { result.append(String(cString: text)) }
        }
    }
    private func failure() -> LibraryDataError { LibraryDataError(message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "资料库未打开。") }
}
