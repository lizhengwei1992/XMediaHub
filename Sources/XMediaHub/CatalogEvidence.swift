import Foundation

/// An immutable field revision at a whole-asset or half-open interval scope.
struct CatalogEvidence: Codable, Identifiable, Equatable {
    let versionID: String
    let startMs: Int?
    let endMs: Int?
    let producer: String
    let recipeVersion: String
    let property: LibraryProperty

    var id: String { property.id }
    var field: String { property.field }
    var fieldVersion: Int { property.fieldVersion }
    var text: String { property.text }
}

struct CatalogEvidenceHit: Identifiable {
    let id: String
    let asset: CatalogAsset
    let startMs: Int?
    let endMs: Int?
    let text: String
    let field: String
}

/// A later registry version can supply its own typed field validators without
/// migrating item rows, replacing the built-in definitions, or changing queries.
struct CatalogFieldKey: Hashable {
    let field: String
    let version: Int
}

extension CatalogDatabase {
    func createEvidenceTables() throws {
        for sql in [
            """
            CREATE TABLE catalog_evidence (
                id TEXT PRIMARY KEY, version_id TEXT REFERENCES versions NOT NULL, field TEXT NOT NULL,
                field_version INTEGER NOT NULL, start_ms INTEGER, end_ms INTEGER, status TEXT NOT NULL,
                text TEXT NOT NULL, supersedes TEXT UNIQUE REFERENCES catalog_evidence(id), payload TEXT NOT NULL
            )
            """,
            "CREATE INDEX evidence_scope ON catalog_evidence(version_id,field,start_ms,end_ms)",
            "CREATE VIRTUAL TABLE evidence_terms USING fts5(terms,tokenize='trigram')",
            "PRAGMA user_version=2"
        ] { try execute(sql) }
    }

    /// One worker envelope commits atomically. Identical replays are accepted.
    /// Different results must use new IDs and can explicitly supersede an earlier revision.
    func ingestEvidence(_ batch: [CatalogEvidence], libraryID: String,
                        extensions: [CatalogFieldKey: (LibraryProperty) throws -> Void] = [:]) throws {
        guard self.libraryID == libraryID else { throw LibraryDataError(message: "理解结果属于其他资料库。") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try transaction {
            for e in batch {
                let property = e.property
                guard !e.id.isEmpty, !e.producer.isEmpty, !e.recipeVersion.isEmpty, !property.runID.isEmpty, !property.scopeID.isEmpty,
                      e.fieldVersion > 0, !e.field.isEmpty else { throw LibraryDataError(message: "理解结果缺少字段版本、证据范围或提取来源。") }
                if LibraryPropertyRegistry.supports(e.field,version:e.fieldVersion) {
                    try LibraryPropertyRegistry.validate(property)
                } else if let validate = extensions[CatalogFieldKey(field: e.field, version: e.fieldVersion)] {
                    try validate(property)
                } else { throw LibraryDataError(message: "尚未安装这个字段版本的注册定义。") }

                let payload = String(decoding: try encoder.encode(e), as: UTF8.self)
                if let old = try query("SELECT payload FROM catalog_evidence WHERE id=?", [.text(e.id)], { $0.string(0) }).first {
                    guard old == payload else { throw LibraryDataError(message: "相同证据 ID 已存在不同内容。") }
                    continue
                }

                let input = try query("""
                    SELECT i.kind,v.duration FROM versions v JOIN items i ON v.asset_id=i.id JOIN sources s ON s.id=i.source_id
                    WHERE v.id=? AND i.version_id=v.id AND i.present=1 AND s.enabled=1
                    """, [.text(e.versionID)]) { ($0.string(0),$0.double(1)) }.first
                guard let input else { throw LibraryDataError(message: "理解结果指向缺失或过期的素材版本。") }
                switch (e.startMs,e.endMs) {
                case (.none,.none): break
                case (.some(let start),.some(let end)):
                    guard input.0 == "video", let duration = input.1, duration.isFinite,
                          start >= 0, start < end, Double(end) <= ceil(duration * 1000) else {
                        throw LibraryDataError(message: "视频理解区间超出当前素材时长。")
                    }
                default: throw LibraryDataError(message: "视频理解区间必须包含起点与终点。")
                }
                if let supersedes = property.supersedesID {
                    let prior = try query("SELECT payload FROM catalog_evidence WHERE id=?", [.text(supersedes)]) {
                        try JSONDecoder().decode(CatalogEvidence.self, from: Data($0.string(0).utf8))
                    }.first
                    guard let prior, prior.versionID == e.versionID, prior.field == e.field,
                          prior.startMs == e.startMs, prior.endMs == e.endMs else { throw LibraryDataError(message: "修订必须引用相同素材范围与字段。") }
                }
                for id in property.evidencePropertyIDs ?? [] {
                    guard let owner = try query("SELECT version_id FROM catalog_evidence WHERE id=?", [.text(id)], { $0.string(0) }).first,
                          owner == e.versionID else { throw LibraryDataError(message: "引用的属性证据未登记或跨素材版本。") }
                }
                try execute("""
                    INSERT INTO catalog_evidence(id,version_id,field,field_version,start_ms,end_ms,status,text,supersedes,payload)
                    VALUES(?,?,?,?,?,?,?,?,?,?)
                    """, [.text(e.id),.text(e.versionID),.text(e.field),.integer(Int64(e.fieldVersion)),
                          e.startMs.map { .integer(Int64($0)) } ?? .null,e.endMs.map { .integer(Int64($0)) } ?? .null,
                          .text(property.status),.text(e.text),property.supersedesID.map(CatalogValue.text) ?? .null,.text(payload)])
                try execute("INSERT INTO evidence_terms(rowid,terms) SELECT rowid,text FROM catalog_evidence WHERE id=?", [.text(e.id)])
            }
        }
    }

    func evidence(asset: CatalogAsset) throws -> [CatalogEvidence] {
        try query("""
            SELECT e.payload FROM catalog_evidence e
            JOIN versions v ON v.id=e.version_id
            WHERE v.asset_id=? AND e.version_id=? AND NOT EXISTS(SELECT 1 FROM catalog_evidence n WHERE n.supersedes=e.id)
            ORDER BY e.start_ms,e.end_ms,e.field,e.id
            """, [.text(asset.id),.text(asset.versionID)]) {
                try JSONDecoder().decode(CatalogEvidence.self, from: Data($0.string(0).utf8))
            }
    }

    func evidenceHits(text: String, kind: String? = nil, limit: Int = 80, within versionIDs: [String]? = nil) throws -> [CatalogEvidenceHit] {
        let groups = text.split(whereSeparator: \.isWhitespace).map { [String($0)] }
        return try evidenceHits(groups: groups, kind: kind, limit: limit, within: versionIDs, photoDescriptions: false)
    }

    func relatedPhotoHits(text: String, limit: Int, within versionIDs: [String]?) throws -> [CatalogEvidenceHit] {
        let groups = PhotoSearchTerms.groups(for: text)
        return try evidenceHits(groups: groups, kind: "image", limit: limit, within: versionIDs, photoDescriptions: true)
    }

    private func evidenceHits(groups: [[String]], kind: String?, limit: Int, within versionIDs: [String]?,
                              photoDescriptions: Bool) throws -> [CatalogEvidenceHit] {
        guard !groups.isEmpty, limit > 0 else { return [] }
        var conditions = ["i.present=1","s.enabled=1","e.status IN ('present','uncertain')",
                          "NOT EXISTS(SELECT 1 FROM catalog_evidence n WHERE n.supersedes=e.id)"]
        if photoDescriptions {
            conditions.append("e.field='visual.description' AND e.start_ms IS NULL AND e.end_ms IS NULL")
        }
        var args: [CatalogValue] = []
        if let versionIDs {
            guard !versionIDs.isEmpty else { return [] }
            conditions.append("v.id IN (SELECT value FROM json_each(?))")
            args.append(.text(String(decoding: try JSONEncoder().encode(versionIDs), as: UTF8.self)))
        }
        if let kind {
            conditions.append("i.kind=?")
            args.append(.text(kind))
        }
        // All concepts must be present in the same current evidence row, before LIMIT.
        for alternatives in groups {
            let clauses = alternatives.map { word in
                if word.unicodeScalars.count >= 3 {
                    args.append(.text("\"" + word.replacingOccurrences(of: "\"", with: "\"\"") + "\""))
                    return "e.rowid IN (SELECT rowid FROM evidence_terms WHERE evidence_terms MATCH ?)"
                }
                args.append(.text(word))
                return "instr(lower(e.text),lower(?))>0"
            }
            conditions.append("(" + clauses.joined(separator: " OR ") + ")")
        }
        args.append(.integer(Int64(min(max(0,limit),500))))
        // Return snapshots from one SQLite read. The evidence payload follows the
        // shared asset projection so the current version and interval stay paired.
        let sql = Self.selectItems(withEvidence: true) +
            " JOIN catalog_evidence e ON e.version_id=v.id WHERE " + conditions.joined(separator: " AND ") +
            " ORDER BY i.filename,e.start_ms IS NULL,e.start_ms,e.id LIMIT ?"
        return try query(sql,args) { row in
            let item = try decode(row)
            let e = try JSONDecoder().decode(CatalogEvidence.self, from: Data(row.string(row.columnCount - 1).utf8))
            return CatalogEvidenceHit(id: e.id, asset: item, startMs: e.startMs, endMs: e.endMs, text: e.text, field: e.field)
        }
    }
}
