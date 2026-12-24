import Foundation

struct PhotoAnalysisScope: Equatable, Hashable, Sendable {
    let sourceID: String?
    let folder: String

    init(sourceID: String? = nil, folder: String = "") {
        self.sourceID = sourceID
        self.folder = folder
    }

    fileprivate func filter() throws -> (sql: String, values: [CatalogValue]) {
        guard let sourceID else {
            guard folder.isEmpty else { throw LibraryDataError(message: "请先选择照片目录所属的来源。") }
            return ("", [])
        }
        guard !sourceID.isEmpty, !sourceID.contains("\0"), CatalogDatabase.validRelative(folder) else {
            throw LibraryDataError(message: "照片分析范围无效，请重新选择来源和目录。")
        }
        var sql = " AND i.source_id=?"
        var values: [CatalogValue] = [.text(sourceID)]
        if !folder.isEmpty {
            // Match the directory boundary literally, including names containing % and _.
            sql += " AND instr(i.path, ?) = 1"
            values.append(.text(folder + "/"))
        }
        return (sql, values)
    }
}

struct PhotoAnalysisCoverage: Equatable, Sendable {
    let total: Int
    let described: Int
    var pending: Int { total - described }
}

extension CatalogDatabase {
    private static let currentPhoto = "i.kind='image' AND i.present=1 AND s.enabled=1 AND v.asset_id=i.id"

    // Search includes uncertain observations. Multiple producers covering the
    // same version still count as one photo and old revisions never count.
    private static let photoDescriptionExists = """
        EXISTS (
            SELECT 1 FROM catalog_evidence e
            WHERE e.version_id=v.id AND e.field='visual.description'
              AND e.start_ms IS NULL AND e.end_ms IS NULL
              AND e.status IN ('present','uncertain')
              AND trim(e.text, char(9,10,11,12,13,32,160,12288)) NOT IN ('','尚未运行该提取器','尚未生成内容摘要')
              AND NOT EXISTS (SELECT 1 FROM catalog_evidence n WHERE n.supersedes=e.id)
        )
        """

    func photoCoverage(in scope: PhotoAnalysisScope) throws -> PhotoAnalysisCoverage {
        let filter = try scope.filter()
        return try query("""
            SELECT count(*), coalesce(sum(\(Self.photoDescriptionExists)),0)
            FROM items i JOIN versions v ON v.id=i.version_id JOIN sources s ON s.id=i.source_id
            WHERE \(Self.currentPhoto)\(filter.sql)
            """, filter.values) { PhotoAnalysisCoverage(total: Int($0.integer(0)), described: Int($0.integer(1))) }
            .first ?? PhotoAnalysisCoverage(total: 0, described: 0)
    }

    func pendingPhotos(in scope: PhotoAnalysisScope, limit: Int) throws -> [CatalogAsset] {
        let filter = try scope.filter()
        guard limit > 0 else { return [] }
        // (source_id, path) is unique. Re-reading the first batch after an
        // import advances past completed photos without skipping any rows.
        return try query(Self.selectItems + """
             WHERE \(Self.currentPhoto)\(filter.sql) AND NOT \(Self.photoDescriptionExists)
             ORDER BY i.source_id, i.path LIMIT ?
            """, filter.values + [.integer(Int64(limit))], decode)
    }

    func hasPhotoDescription(versionID: String) throws -> Bool {
        try query("""
            SELECT \(Self.photoDescriptionExists)
            FROM versions v JOIN items i ON i.id=v.asset_id AND i.version_id=v.id
            JOIN sources s ON s.id=i.source_id
            WHERE v.id=? AND \(Self.currentPhoto)
            """, [.text(versionID)]) { $0.integer(0) != 0 }.first ?? false
    }
}
