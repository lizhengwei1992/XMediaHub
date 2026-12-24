import Foundation

enum WorkbenchDetailState {
    /// Disabled markers must never synthesize a range by nudging the other end.
    static func canMarkStart(_ time: Int, end: Int, available: Bool) -> Bool {
        available && time >= 0 && time < end
    }

    static func canMarkEnd(_ time: Int, start: Int, duration: Int, available: Bool) -> Bool {
        available && time > start && time <= duration
    }

    static func readable(_ row: CatalogEvidence) -> Bool {
        (row.property.status == "present" || row.property.status == "uncertain")
            && !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func summary(_ rows: [CatalogEvidence]) -> CatalogEvidence? {
        for field in ["summary.evidence", "visual.description"] {
            let matches = rows.filter { $0.startMs == nil && $0.field == field && readable($0) }
            if let row = matches.first(where: { $0.property.status == "present" }) ?? matches.first { return row }
        }
        return nil
    }

    /// Call off the main thread. Checking a network volume can block even for a stat.
    static func resolve(_ target: CatalogAsset, in database: CatalogDatabase) throws -> (URL?, String) {
        guard let current = try database.asset(id: target.id), current.versionID == target.versionID,
              current.url == target.url else {
            return (nil, "来源已移除或素材已更新，请从素材库重新选择。")
        }
        let source = current.relativePath.split(separator: "/").reduce(current.url) { url, _ in url.deletingLastPathComponent() }
        guard FileManager.default.isReadableFile(atPath: source.path) else {
            return (nil, "无法访问来源「\(current.sourceName)」。请连接磁盘或在访达中挂载共享，再点重试。")
        }
        guard FileManager.default.isReadableFile(atPath: current.url.path) else {
            return (nil, "原件已移动或不可读，请检查文件位置与访问权限。")
        }
        guard current.matchesCurrentFile() else {
            return (nil, "原件与索引不一致或读取失败。请检查文件，必要时重新登记目录。")
        }
        return (current.url, "")
    }
}

extension CatalogDatabase {
    func updateAssetPeople(versionID: String, before: Set<String>, after: Set<String>, newName: String) throws {
        try transaction {
            guard Set(try assetPeople(versionID: versionID).map(\.id)) == before else {
                throw LibraryDataError(message: "人物标签已更新，请关闭编辑框后重新打开。")
            }
            var desired = after
            if !newName.isEmpty { desired.insert(try ensureNamedPerson(name: newName).id) }
            for id in before.subtracting(desired) {
                try setAssetPerson(versionID: versionID, personID: id, isPresent: false)
            }
            for id in desired.subtracting(before) {
                try setAssetPerson(versionID: versionID, personID: id, isPresent: true)
            }
        }
    }
}
