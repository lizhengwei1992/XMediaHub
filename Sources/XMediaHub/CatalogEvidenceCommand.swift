import Foundation
import Darwin

struct CatalogEvidenceEnvelope: Codable {
    static let formatID = "xmediahub.catalog-evidence.v1"
    let format: String
    let libraryID: String
    let evidence: [CatalogEvidence]
}

struct CatalogFieldPlan: Encodable {
    let field: String
    let fieldVersion: Int
    let enabled: Bool
    let applicableVersions: Int
    let versionsWithoutRecord: Int
    let versionsWithRecords: Int
    let versionsWithIntervalRecordsOnly: Int
    let versionsWithFailedOrNotRunRecords: Int
}

struct CatalogEvidencePlan: Encodable {
    let libraryID: String
    let automatic: Bool
    let fields: [CatalogFieldPlan]
}

extension CatalogDatabase {
    /// Counts recorded evidence by current input version. An interval does not imply
    /// full-video coverage. Disabled fields remain visible for policy inspection.
    func evidencePlan() throws -> CatalogEvidencePlan {
        struct Policy: Decodable {
            let disabled: Set<String>
            let automatic: Bool
        }
        let policyURL = url.appendingPathExtension("policy.json")
        let policy: Policy
        if FileManager.default.fileExists(atPath: policyURL.path) {
            policy = try JSONDecoder().decode(Policy.self, from: Data(contentsOf: policyURL))
        } else { policy = Policy(disabled: [], automatic: true) }
        return try transaction(readOnly: true) {
            let totals = try counts()
            let rows = try query("""
                WITH per_version AS (
                    SELECT e.field,e.version_id,
                           MAX(e.start_ms IS NULL) has_whole,MAX(e.status IN ('failed','not_run')) has_retry
                    FROM catalog_evidence e JOIN items i ON i.version_id=e.version_id JOIN sources s ON i.source_id=s.id
                    WHERE (e.field_version=1 OR (e.field='person.cluster_membership' AND e.field_version=2)) AND i.present=1 AND s.enabled=1
                    AND NOT EXISTS(SELECT 1 FROM catalog_evidence n WHERE n.supersedes=e.id)
                    AND (e.field NOT LIKE 'audio.%' OR i.kind='video')
                    GROUP BY e.field,e.version_id
                )
                SELECT field,count(*),sum(has_whole=0),sum(has_retry) FROM per_version GROUP BY field
                """) { ($0.string(0), (Int($0.integer(1)),Int($0.integer(2)),Int($0.integer(3)))) }
            let records = Dictionary(uniqueKeysWithValues: rows)
            let fields = LibraryPropertyRegistry.types.keys.sorted().map { field in
                let (recorded, partial, retry) = records[field] ?? (0,0,0)
                let applicable = field.hasPrefix("audio.") ? totals.videos : totals.total
                return CatalogFieldPlan(field: field, fieldVersion: LibraryPropertyRegistry.currentVersion(field), enabled: !policy.disabled.contains(field),
                                        applicableVersions: applicable, versionsWithoutRecord: applicable - recorded,
                                        versionsWithRecords: recorded, versionsWithIntervalRecordsOnly: partial,
                                        versionsWithFailedOrNotRunRecords: retry)
            }
            return CatalogEvidencePlan(libraryID: libraryID,automatic: policy.automatic,fields: fields)
        }
    }
}

enum CatalogEvidenceCommand {
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard ["--import-evidence","--plan-evidence"].contains(args.first) else { return }
        do {
            let result = try run(args)
            FileHandle.standardOutput.write(result + Data([10]))
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func run(_ args: [String]) throws -> Data {
        let importing = args.first == "--import-evidence"
        let base = importing ? 2 : 1
        guard importing || args.first == "--plan-evidence",
              args.count == base || (args.count == base + 2 && args[base] == "--catalog") else {
            throw LibraryDataError(message: "用法：--import-evidence envelope.json [--catalog file] 或 --plan-evidence [--catalog file]")
        }
        let url = args.count > base ? URL(fileURLWithPath: args[base+1])
            : UserDefaults.standard.string(forKey: "workbench.catalogFile").map { URL(fileURLWithPath: $0) } ?? CatalogDatabase.defaultURL
        guard FileManager.default.fileExists(atPath: url.path) else { throw LibraryDataError(message: "请先登记素材并指定已有资料库。") }
        let database = try CatalogDatabase(url: url)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        if importing {
            let file = URL(fileURLWithPath: args[1])
            let info = try file.resourceValues(forKeys: [.isRegularFileKey,.fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, size <= 64 * 1024 * 1024 else {
                throw LibraryDataError(message: "请选择小于 64 MiB 的理解结果 JSON 批次。")
            }
            let envelope = try JSONDecoder().decode(CatalogEvidenceEnvelope.self, from: Data(contentsOf: file))
            guard envelope.format == CatalogEvidenceEnvelope.formatID else { throw LibraryDataError(message: "不支持此批次格式。") }
            try database.ingestEvidence(envelope.evidence, libraryID: envelope.libraryID)
            struct Receipt: Encodable { let libraryID: String; let accepted: Int }
            return try encoder.encode(Receipt(libraryID: database.libraryID, accepted: envelope.evidence.count))
        }
        return try encoder.encode(database.evidencePlan())
    }
}
