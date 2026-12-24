import Foundation
import CryptoKit

/// JSON without an untyped Any bridge. Integer EXIF counters/PTS remain Int64.
indirect enum LibraryJSONValue: Codable, Equatable {
    case null, bool(Bool), integer(Int64), number(Double), string(String)
    case array([LibraryJSONValue]), object([String: LibraryJSONValue])
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let x = try? c.decode(Bool.self) { self = .bool(x) }
        else if let x = try? c.decode(Int64.self) { self = .integer(x) }
        else if let x = try? c.decode(Double.self) { self = .number(x) }
        else if let x = try? c.decode(String.self) { self = .string(x) }
        else if let x = try? c.decode([LibraryJSONValue].self) { self = .array(x) }
        else { self = .object(try c.decode([String: LibraryJSONValue].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let x): try c.encode(x)
        case .integer(let x): try c.encode(x)
        case .number(let x): try c.encode(x)
        case .string(let x): try c.encode(x)
        case .array(let x): try c.encode(x)
        case .object(let x): try c.encode(x)
        }
    }
    var object: [String: LibraryJSONValue]? { if case .object(let x) = self { return x }; return nil }
    var string: String? { if case .string(let x) = self { return x }; return nil }
    var number: Double? {
        switch self { case .integer(let x): return Double(x); case .number(let x): return x; default: return nil }
    }
    var type: String {
        switch self {
        case .null: return "null"
        case .bool: return "boolean"
        case .integer, .number: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }
}

struct LibraryExtractionRun: Codable, Identifiable, Equatable {
    let id: String
    let versionID: String
    let tool: String
    let toolVersion: String
    let recipeVersion: String
    let parameters: LibraryJSONValue
    /// Exact fingerprint/digest of the registered input version, not its path.
    let inputDigest: String
    let state: String // complete, partial, failed
    let createdAt: Date
    var dependencyDigests: [String: String]? = nil

    /// Deliberately excludes run ID and execution date. A new model, recipe, settings, input
    /// version, or upstream evidence digest must create a new cache namespace.
    func cacheKey(for version: LibraryVersion) throws -> String {
        guard version.id == versionID && version.fingerprint == inputDigest else { throw LibraryDataError(message: "缓存输入版本不匹配。") }
        let value = LibraryJSONValue.object([
            "versionID": .string(versionID), "inputDigest": .string(inputDigest),
            "fingerprintMethod": .string(version.fingerprintMethod), "tool": .string(tool),
            "toolVersion": .string(toolVersion), "recipeVersion": .string(recipeVersion),
            "parameters": parameters,
            "dependencyDigests": .object((dependencyDigests ?? [:]).mapValues { .string($0) })
        ])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }
}
struct LibraryNormalizedRegion: Codable, Equatable {
    let x: Double; let y: Double; let width: Double; let height: Double
    // Top-left origin, after applying display orientation; normalized 0...1.
}
struct LibraryEvidenceScope: Codable, Identifiable, Equatable {
    let id: String
    let targetID: String
    var streamIndex: Int? = nil
    var pts: Int64? = nil
    var timeBaseNumerator: Int64? = nil
    var timeBaseDenominator: Int64? = nil
    var frameIndex: Int64? = nil
    var region: LibraryNormalizedRegion? = nil
    var trackID: String? = nil
}
struct LibraryProperty: Codable, Identifiable, Equatable {
    let id: String
    let runID: String
    let scopeID: String
    let field: String
    let fieldVersion: Int
    let status: String // present, uncertain, not_present, not_run, unsupported, failed
    let evidenceKind: String // embedded, measured, inferred, human
    let value: LibraryJSONValue?
    let text: String
    var confidence: Double? = nil
    var sourceTags: [String] = []
    var evidenceObservationIDs: [String] = []
    var supersedesID: String? = nil
    var evidencePropertyIDs: [String]? = nil
}
struct LibraryMediaRelation: Codable, Identifiable, Equatable {
    let id: String
    let fromVersionID: String
    let toVersionID: String
    let runID: String
    let kind: String // live_photo_pair, proxy_of, exact_duplicate, near_duplicate, burst_peer, derived_from
    let evidenceKind: String
    let evidence: LibraryJSONValue
    var confidence: Double? = nil
}
struct LibraryDerivedArtifact: Codable, Identifiable, Equatable {
    let id: String
    let runID: String
    let scopeID: String
    let kind: String // thumbnail, keyframe, waveform, depth_map, embedding, raw_metadata, contact_sheet
    let storageRootID: String // separate derived-media store, never an original-source path
    let relativePath: String
    let sha256: String
    let byteSize: Int64
    let mediaType: String
    let rebuildable: Bool
}
struct LibraryEnrichment: Codable, Equatable {
    var runs: [LibraryExtractionRun] = []
    var scopes: [LibraryEvidenceScope] = []
    var properties: [LibraryProperty] = []
    var relations: [LibraryMediaRelation] = []
    var artifacts: [LibraryDerivedArtifact] = []
    var isEmpty: Bool { runs.isEmpty && scopes.isEmpty && properties.isEmpty && relations.isEmpty && artifacts.isEmpty }
}

/// Registry version 1: adding fields requires a named type and validation, not arbitrary asset columns.
enum LibraryPropertyRegistry {
    static func currentVersion(_ field: String) -> Int { field == "person.cluster_membership" ? 2 : 1 }
    static func supports(_ field: String, version: Int) -> Bool {
        types[field] != nil && (version == 1 || field == "person.cluster_membership" && version == 2)
    }
    static let types: [String: String] = [
        "metadata.raw": "object", "metadata.time_candidates": "array", "file.identity": "object", "technical.container": "object",
        "technical.streams": "array", "capture.time": "object", "capture.location": "object",
        "capture.device": "object", "capture.exposure": "object", "capture.orientation": "object",
        "capture.auxiliary": "object", "visual.description": "string", "visual.objects": "array",
        "visual.scenes": "array", "visual.actions": "array", "visual.ocr": "array",
        "visual.labels": "array", "visual.saliency": "array", "visual.spatial_relations": "array",
        "visual.composition": "array", "visual.uncertainties": "array",
        "visual.quality": "object", "visual.color": "object", "audio.transcript": "string",
        "audio.events": "array", "audio.music": "object", "audio.levels": "object",
        "audio.speech_activity": "array", "audio.transcript_detail": "object", "capture.motion_samples": "array",
        "person.face_detection": "object",
        "person.embedded_regions": "array", "person.body_pose": "array",
        "person.cluster_membership": "object", "summary.evidence": "string"
    ]
    static func validate(_ property: LibraryProperty) throws {
        func require(_ value: Bool, _ message: String) throws { if !value { throw LibraryDataError(message: message) } }
        try require(supports(property.field,version:property.fieldVersion), "未知属性或属性结构版本。")
        try require(["present","uncertain","not_present","not_run","unsupported","failed"].contains(property.status), "未知属性提取状态。")
        try require(["embedded","measured","inferred","human"].contains(property.evidenceKind), "未知属性证据类型。")
        if let confidence = property.confidence { try require(confidence.isFinite && (0...1).contains(confidence), "属性置信度须在 0–1 之间。") }
        if ["present", "uncertain"].contains(property.status) {
            guard let value = property.value else { throw LibraryDataError(message: "有值属性必须包含结构化值。") }
            try require(value.type == types[property.field], "属性值不符合登记类型。")
            // Encoding also rejects nonfinite numbers anywhere in nested values.
            _ = try JSONEncoder().encode(value)
            if property.field == "capture.location" {
                guard let object = value.object, let latitude = object["latitude"]?.number, let longitude = object["longitude"]?.number else { throw LibraryDataError(message: "坐标须同时包含纬度和经度。") }
                try require((-90...90).contains(latitude) && (-180...180).contains(longitude), "地理坐标越界。")
                if let accuracy = object["accuracyM"] { try require(accuracy.number.map { $0 >= 0 } == true, "定位误差须为非负米数。") }
                if let altitude = object["altitudeM"] { try require(altitude.number != nil, "海拔须使用米数。") }
            }
            if property.field == "capture.time" {
                guard let object = value.object, let raw = object["raw"]?.string, !raw.isEmpty,
                      let zone = object["timezoneStatus"]?.string, ["known_offset", "unknown", "inferred"].contains(zone),
                      let precision = object["precision"]?.string, ["year","month","day","second","subsecond"].contains(precision) else { throw LibraryDataError(message: "拍摄时间须保留原始值、时区状态和精度。") }
                if zone == "unknown" { try require(object["utc"] == nil && object["offsetMinutes"] == nil, "未知时区不能伪造 UTC 时间或时区偏移。") }
                if zone != "unknown" {
                    guard let offset = object["offsetMinutes"]?.number else { throw LibraryDataError(message: "已知或推断时区须显式记录偏移。") }
                    try require((-840...840).contains(offset) && offset.rounded() == offset, "时区偏移无效。")
                }
                if let utc = object["utc"] { try require(utc.string.flatMap(LibraryEnrichmentImport.date) != nil, "UTC 拍摄时间须为带时区的 ISO8601 日期。") }
            }
            if property.field == "person.cluster_membership" {
                guard let object = value.object, let method = object["method"]?.string, !method.isEmpty else { throw LibraryDataError(message: "人物归组须记录提取方法。") }
                if property.fieldVersion == 1 {
                    try require(object["clusterID"]?.string?.isEmpty == false,"人物归组须记录匿名组 ID，不是实名识别。")
                } else {
                    guard case .array(let memberships) = object["memberships"], !memberships.isEmpty,
                          object["verified_identity"] == .bool(false) else {
                        throw LibraryDataError(message:"人物候选集合须逐脸记录，且不能声称已经实名确认。")
                    }
                    var faceIDs = Set<String>()
                    for entry in memberships {
                        guard let member = entry.object, let id = member["faceID"]?.string,!id.isEmpty,faceIDs.insert(id).inserted else {
                            throw LibraryDataError(message:"人物候选包含空或重复的人脸 ID。")
                        }
                        if let cluster = member["clusterID"], cluster != .null {
                            try require(cluster.string?.isEmpty == false,"匿名组 ID 必须是非空字符串，未归组用 null。")
                        }
                    }
                }
                try require(property.evidenceKind == "inferred" || property.evidenceKind == "human", "人物聚类是推断或人工确认。")
            }
        } else { try require(property.value == nil, "未提取/未检出/失败不能伪装成一个有效值。") }
    }
}

extension LibraryEnrichment {
    func validate(in snapshot: LibrarySnapshot) throws {
        func require(_ value: Bool, _ message: String) throws { if !value { throw LibraryDataError(message: message) } }
        func index<T: Identifiable>(_ rows: [T]) throws -> [String: T] where T.ID == String {
            try require(Set(rows.map(\.id)).count == rows.count && rows.allSatisfy { !$0.id.isEmpty }, "属性记录 ID 为空或重复。")
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        }
        let runs = try index(runs), scopes = try index(scopes), properties = try index(properties)
        _ = try index(relations); _ = try index(artifacts)
        let versions = Dictionary(uniqueKeysWithValues: snapshot.versions.map { ($0.id, $0) })
        let targets = Dictionary(uniqueKeysWithValues: snapshot.targets.map { ($0.id, $0) })
        let observations = Dictionary(uniqueKeysWithValues: snapshot.observations.map { ($0.id, $0) })
        for run in runs.values {
            guard let version = versions[run.versionID] else { throw LibraryDataError(message: "属性提取源版本不存在。") }
            try require(!run.tool.isEmpty && !run.toolVersion.isEmpty && !run.recipeVersion.isEmpty && run.parameters.object != nil, "提取器和参数来源缺失。")
            try require(!run.inputDigest.isEmpty && run.inputDigest == version.fingerprint, "提取输入指纹与素材版本不一致。")
            try require(["complete", "partial", "failed"].contains(run.state), "未知提取任务状态。")
            try require((run.dependencyDigests ?? [:]).allSatisfy { !$0.key.isEmpty && !$0.value.isEmpty }, "上游证据摘要不能为空。")
            _ = try JSONEncoder().encode(run.parameters)
        }
        for scope in scopes.values {
            try require(targets[scope.targetID] != nil, "属性范围目标不存在。")
            if let index = scope.streamIndex { try require(index >= 0, "流编号无效。") }
            if let index = scope.frameIndex { try require(index >= 0, "帧编号无效。") }
            if let track = scope.trackID { try require(!track.isEmpty, "轨迹编号不能为空。") }
            if scope.pts != nil || scope.timeBaseNumerator != nil || scope.timeBaseDenominator != nil {
                try require(scope.pts != nil && (scope.timeBaseNumerator ?? 0) > 0 && (scope.timeBaseDenominator ?? 0) > 0 && scope.streamIndex != nil, "原生 PTS 必须同时记录流编号和有理时基。")
            }
            if let rect = scope.region {
                try require([rect.x, rect.y, rect.width, rect.height].allSatisfy(\.isFinite) && rect.x >= 0 && rect.y >= 0 && rect.width > 0 && rect.height > 0 && rect.x + rect.width <= 1.000001 && rect.y + rect.height <= 1.000001, "区域须为显示方向下左上原点的归一化坐标。")
            }
        }
        for property in properties.values {
            try LibraryPropertyRegistry.validate(property)
            guard let run = runs[property.runID], let scope = scopes[property.scopeID], let target = targets[scope.targetID] else { throw LibraryDataError(message: "属性提取来源或范围缺失。") }
            try require(run.versionID == target.versionID, "属性跨素材版本关联。")
            for id in property.evidenceObservationIDs { try require(observations[id].flatMap { targets[$0.targetID]?.versionID } == run.versionID, "语言描述引用了不同版本或不存在的证据。") }
            for id in property.evidencePropertyIDs ?? [] {
                try require(id != property.id && properties[id].flatMap { runs[$0.runID]?.versionID } == run.versionID, "语言描述引用了不同版本、不存在或自身的属性证据。")
            }
            if let prior = property.supersedesID {
                guard let before = properties[prior], let priorRun = runs[before.runID] else { throw LibraryDataError(message: "属性修订前驱不存在。") }
                try require(prior != property.id && before.field == property.field && before.scopeID == property.scopeID && priorRun.createdAt <= run.createdAt, "属性修订链无效。")
                var seen = Set([property.id]); var next: String? = prior
                while let id = next { try require(seen.insert(id).inserted, "属性修订不能形成环。"); next = properties[id]?.supersedesID }
            }
        }
        // Evidence is a dependency DAG; a cycle cannot establish a provenance chain.
        var pending: [String: Int] = [:], dependents: [String: [String]] = [:], queue: [String] = []
        for property in properties.values {
            let sources = Set(property.evidencePropertyIDs ?? [])
            pending[property.id] = sources.count
            if sources.isEmpty { queue.append(property.id) }
            for source in sources { dependents[source, default: []].append(property.id) }
        }
        var cursor = 0
        while cursor < queue.count {
            for dependent in dependents[queue[cursor]] ?? [] {
                pending[dependent, default: 0] -= 1
                if pending[dependent] == 0 { queue.append(dependent) }
            }
            cursor += 1
        }
        try require(cursor == properties.count, "属性证据引用不能形成环。")
        for relation in relations {
            try require(versions[relation.fromVersionID] != nil && versions[relation.toVersionID] != nil && relation.fromVersionID != relation.toVersionID && runs[relation.runID]?.versionID == relation.fromVersionID, "媒体关系的源或目标版本无效。")
            try require(["live_photo_pair","proxy_of","exact_duplicate","near_duplicate","burst_peer","derived_from"].contains(relation.kind) && ["embedded","measured","inferred","human"].contains(relation.evidenceKind) && relation.evidence.object != nil, "媒体关系类型或依据无效。")
            if let confidence = relation.confidence { try require(confidence.isFinite && (0...1).contains(confidence), "媒体关系置信度无效。") }
        }
        for artifact in artifacts {
            try require(runs[artifact.runID]?.versionID != nil && scopes[artifact.scopeID].flatMap { targets[$0.targetID]?.versionID } == runs[artifact.runID]?.versionID, "衍生物跨版本关联。")
            try require(["thumbnail","keyframe","waveform","depth_map","embedding","raw_metadata","contact_sheet"].contains(artifact.kind), "未知衍生物类型。")
            try require(!artifact.storageRootID.isEmpty && !artifact.relativePath.isEmpty && !artifact.relativePath.hasPrefix("/") && !artifact.relativePath.contains("\\") && !artifact.relativePath.contains("\0") && !artifact.relativePath.split(separator: "/").contains(".."), "衍生物须使用独立存储根与安全相对路径。")
            try require(artifact.byteSize >= 0 && artifact.sha256.count == 64 && artifact.sha256.allSatisfy { $0.isASCII && $0.isHexDigit } && !artifact.mediaType.isEmpty, "衍生物大小、摘要或格式缺失。")
        }
    }
}

/// Additive ingestion for a registered library; this never opens, imports or rewrites original files.
enum LibraryEnrichmentImport {
    struct Batch: Codable {
        let format: String
        let libraryID: String
        let enrichment: LibraryEnrichment
    }
    static func date(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { value in
            let container = try value.singleValueContainer(), raw = try container.decode(String.self)
            guard let date = date(raw) else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected ISO8601 timestamp with timezone") }
            return date
        }
        return decoder
    }
    static func apply(data: Data, to snapshot: LibrarySnapshot) throws -> LibrarySnapshot {
        guard data.count <= 64 * 1024 * 1024 else { throw LibraryDataError(message: "属性批次超过 64 MiB，请分批导入。") }
        try LibraryDatabase.validate(snapshot)
        let batch = try decoder().decode(Batch.self, from: data)
        guard batch.format == "xmediahub.enrichment.v3", batch.libraryID == snapshot.id, snapshot.schemaVersion == 3 else { throw LibraryDataError(message: "属性批次格式或资料库身份不匹配。") }
        func merge<T: Identifiable & Equatable>(_ old: [T], _ added: [T]) throws -> [T] where T.ID == String {
            guard Set(added.map(\.id)).count == added.count else { throw LibraryDataError(message: "批次包含重复 ID。") }
            let known = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
            for row in added { if let prior = known[row.id], prior != row { throw LibraryDataError(message: "不能覆盖已登记的属性证据；请新增修订。") } }
            return old + added.filter { known[$0.id] == nil }
        }
        let old = snapshot.enrichment ?? LibraryEnrichment(), added = batch.enrichment
        var next = snapshot
        let enriched = LibraryEnrichment(runs: try merge(old.runs, added.runs), scopes: try merge(old.scopes, added.scopes), properties: try merge(old.properties, added.properties), relations: try merge(old.relations, added.relations), artifacts: try merge(old.artifacts, added.artifacts))
        next.enrichment = enriched.isEmpty ? nil : enriched
        try LibraryDatabase.validate(next)
        return next
    }
}
