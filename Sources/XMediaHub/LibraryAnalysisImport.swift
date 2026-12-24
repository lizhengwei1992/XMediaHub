import CryptoKit
import Foundation

struct LibraryAnalysisImportReport: Equatable {
    var importedAssets = 0
    var skippedAssets = 0
    var newRuns = 0
    var messages: [String] = []
}

/// Imports text-only worker manifests. This never opens or changes source media.
enum LibraryAnalysisImport {
    static func diagnostic(_ error: Error, stage: String) -> LibraryDataError {
        let detail: String
        switch error {
        case DecodingError.keyNotFound(let key, let context):
            detail = "缺少字段 \((context.codingPath + [key]).map(\.stringValue).joined(separator: "."))；\(context.debugDescription)"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
            detail = "字段 \(context.codingPath.map(\.stringValue).joined(separator: "."))；\(context.debugDescription)"
        default:
            let value = error as NSError
            detail = "\(error.localizedDescription) [\(value.domain):\(value.code)]" + (value.userInfo[NSDebugDescriptionErrorKey].map { " \($0)" } ?? "")
        }
        return LibraryDataError(message: "\(stage)：\(detail)")
    }
    static let fingerprintMethod = "size+mtime_ns+first_last_64KiB/SHA256; change detector, not full hash"
    static let dimensions: [LibraryDimension] = [
        .init(id: "summary.short", name: "内容摘要", valueType: "text", schemaVersion: 1, icon: "text.alignleft"),
        .init(id: "summary.detailed", name: "详细摘要", valueType: "text", schemaVersion: 1, icon: "doc.text"),
        .init(id: "description.visual", name: "画面描述", valueType: "text", schemaVersion: 1, icon: "eye"),
        .init(id: "scene.environment", name: "场景", valueType: "object", schemaVersion: 1, icon: "mountain.2"),
        .init(id: "event.action", name: "动作与事件", valueType: "object", schemaVersion: 1, icon: "figure.walk"),
        .init(id: "text.ocr", name: "可见文字", valueType: "object", schemaVersion: 1, icon: "text.viewfinder"),
        .init(id: "quality.visual_hints", name: "画质观察提示", valueType: "object", schemaVersion: 1, icon: "viewfinder"),
        .init(id: "speech.transcript", name: "语音转录", valueType: "text", schemaVersion: 1, icon: "waveform"),
        .init(id: "media.technical", name: "媒体技术信息", valueType: "object", schemaVersion: 1, icon: "info.circle")
    ]
    private struct Recipe: Decodable {
        let id: String
        let model: String
        let window_seconds: Double
        let sample_count: Int
    }
    private struct Asset: Decodable {
        var id: String, version_id: String
        let relative_path: String, kind: String
        let fingerprint: String, fingerprint_method: String
        let duration_ms: Int64, width: Int, height: Int, byte_size: Int64
        let run_id: String, created_at: String
        let windows: [Window]
        let transcript: [Transcript]
        let speech_status: String
        let speech_coverage: [AudioCoverage]?
        let summary: String, detailed_summary: String
    }
    private struct Window: Decodable {
        let id: String
        let start_ms: Int64, end_ms: Int64
        let sample_ms: [Int64]
        let description: String
        let scenes: [String], actions: [String], visible_text: [String], quality_notes: [String]
        let uncertainty: String
    }
    private struct Transcript: Decodable {
        let start_ms: Int64, end_ms: Int64
        let text: String
        let avg_logprob: Double?, no_speech_prob: Double?
        let stream_index: Int?, requires_review: Bool?
    }
    private struct AudioCoverage: Decodable {
        let stream_index: Int
        let start_ms: Int64, end_ms: Int64
        let mode: String, status: String
        let input_sha256: String?
    }

    static func apply(data: Data, to snapshot: LibrarySnapshot, sourceRoot: URL) throws -> (LibrarySnapshot, LibraryAnalysisImportReport) {
        try require(snapshot.schemaVersion == 3, "无法导入未知版本的资料库。")
        try require(!snapshot.assets.contains(where: \.isExample), "真实分析应导入独立真实资料库，不能与示例素材混合。")
        try validateRoot(sourceRoot)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["format"] as? String == "xmediahub.analysis.v2",
              let batchID = object["batch_id"] as? String, !batchID.isEmpty,
              object["status"] is String,
              let recipeObject = object["recipe"] as? [String: Any],
              let assets = object["assets"] as? [[String: Any]] else {
            throw LibraryDataError(message: "分析清单格式或版本无效；资料库未修改。")
        }
        let recipe = try JSONDecoder().decode(Recipe.self, from: jsonData(recipeObject))
        try require(!recipe.id.isEmpty && !recipe.model.isEmpty && recipe.window_seconds > 0 && recipe.sample_count > 0, "分析配方不完整。")
        // Exportable provenance contains only method metadata, never private connection paths.
        let recipeKeys: Set<String> = [
            "id", "model", "model_revision", "model_sha256", "mmproj_sha256", "inference_runtime",
            "window_seconds", "sample_count", "image_long_side", "visual_prompt_sha256", "summary_prompt_sha256",
            "temperature", "visual_max_tokens", "summary_max_tokens", "visual_max_tokens_by_attempt", "summary_max_tokens_by_attempt", "thinking",
            "speech_model", "speech_revision", "speech_sha256", "speech_device", "speech_compute", "speech_threads", "speech_beam_size", "speech_vad", "speech_language", "speech_timestamp_policy",
            "reuse_key", "full_frame_observation", "time_unit", "fingerprint_method", "sample_timestamp_semantics", "visual_prompt", "summary_prompt"
        ]
        let baseRecipe = recipeObject.filter { recipeKeys.contains($0.key) }
        var next = snapshot, report = LibraryAnalysisImportReport()
        for dimension in dimensions { try append(dimension, to: &next.dimensions) }
        var incomingIDs = Set<String>()
        for raw in assets {
            guard ["completed", "succeeded"].contains(raw["status"] as? String ?? ""), raw["unchanged"] as? Bool == true else {
                report.skippedAssets += 1
                report.messages.append("跳过尚未完整完成或原件校验未通过的素材：\(raw["relative_path"] as? String ?? "未知素材")")
                continue
            }
            var asset = try JSONDecoder().decode(Asset.self, from: jsonData(raw))
            try require(incomingIDs.insert(asset.id).inserted, "清单重复列出同一素材。")
            try validate(asset)
            if let errors = raw["errors"] as? [Any] { try require(errors.isEmpty, "完成素材仍带有分析错误，拒绝导入。") }
            guard let streams = raw["streams"] as? [[String: Any]] else { throw LibraryDataError(message: "完整分析缺少实际音视频流信息。") }
            let hasAudio = streams.contains { $0["codec_type"] as? String == "audio" }
            try require(asset.speech_status == "no_audio" ? !hasAudio : hasAudio, "音轨检查状态与容器流信息不一致。")
            let date = try parseDate(asset.created_at)
            let sourceID = try ensureSource(in: &next, root: sourceRoot)
            let localAssetIDs = Set(next.locations.filter { $0.sourceID == sourceID && $0.relativePath == asset.relative_path }.compactMap { location in next.versions.first { $0.id == location.versionID }?.assetID })
            try require(localAssetIDs.count <= 1, "同一来源位置关联多个素材，无法安全合并。")
            if let localID = localAssetIDs.first { asset.id = localID }
            else if next.assets.contains(where: { $0.id == asset.id }) {
                throw LibraryDataError(message: "素材 ID 已用于其他来源位置，拒绝跨来源合并。")
            }
            if let equivalent = next.versions.first(where: {
                $0.assetID == asset.id && $0.fingerprint == asset.fingerprint && $0.fingerprintMethod == asset.fingerprint_method && $0.durationMS == asset.duration_ms && $0.width == asset.width && $0.height == asset.height && $0.byteSize == asset.byte_size
            }) { asset.version_id = equivalent.id }
            let priorVersion = next.versions.first { $0.id == asset.version_id }
            let revision = priorVersion?.revision ?? ((next.versions.filter { $0.assetID == asset.id }.map(\.revision).max() ?? 0) + 1)
            let version = LibraryVersion(id: asset.version_id, assetID: asset.id, revision: revision, durationMS: asset.duration_ms, width: asset.width, height: asset.height, byteSize: asset.byte_size, fingerprint: asset.fingerprint, fingerprintMethod: asset.fingerprint_method)
            try append(version, to: &next.versions)
            if let index = next.assets.firstIndex(where: { $0.id == asset.id }) {
                try require(next.assets[index].kind == asset.kind && !next.assets[index].isExample, "素材身份与已有类型冲突。")
                if priorVersion == nil { next.assets[index].currentVersionID = version.id }
            } else {
                next.assets.append(.init(id: asset.id, name: (asset.relative_path as NSString).lastPathComponent, kind: asset.kind, currentVersionID: version.id, isExample: false))
            }
            let location = LibraryLocation(id: key("location", version.id, sourceID), versionID: version.id, sourceID: sourceID, relativePath: asset.relative_path, available: true)
            if let old = next.locations.first(where: { $0.id == location.id }) {
                try require(old.versionID == location.versionID && old.sourceID == location.sourceID && old.relativePath == location.relativePath, "原件位置身份冲突。")
            } else { next.locations.append(location) }
            let whole = LibraryTarget(id: key("whole", version.id), versionID: version.id, kind: "whole", startMS: nil, endMS: nil)
            try append(whole, to: &next.targets)
            let digest = hash(try jsonData(["asset": raw, "recipe": recipeObject]))
            var effectiveRecipe = baseRecipe
            if let repairValue = raw["summary_repair"] {
                guard let repair = repairValue as? [String: Any],
                      repair["id"] as? String == "xmediahub.summary-json-schema.v1",
                      let baseKey = recipeObject["reuse_key"] as? String,
                      repair["base_recipe_key"] as? String == baseKey else {
                    throw LibraryDataError(message: "摘要修复记录未关联到原分析配方。")
                }
                let repairKeys: Set<String> = ["id", "trigger", "response_format", "prompt_suffix", "prompt_suffix_sha256", "base_recipe_key", "created_at", "inherits"]
                // Raw failure messages remain in the private NAS history. They can contain connection paths.
                effectiveRecipe["summary_repair"] = repair.filter { repairKeys.contains($0.key) }
            }
            let recipeJSON = try jsonText(effectiveRecipe)
            let run = LibraryAnalysisRun(id: asset.run_id, versionID: version.id, recipeID: recipe.id, model: recipe.model, provenance: "analysis", state: "succeeded", createdAt: date, recipeJSON: recipeJSON, inputDigest: digest)
            let isNewRun = !next.runs.contains { $0.id == run.id }
            try append(run, to: &next.runs)
            if !isNewRun { continue } // Exact digest match proved immutable, complete repeat input.
            report.importedAssets += 1; report.newRuns += 1
            let qualification = "依据全时长分窗抽样画面\(asset.speech_status == "no_audio" ? "（原片无音轨）" : "及全音轨转录")归纳，并非逐帧或连续动作验证。"
            for dimension in dimensions {
                let result = LibraryResultSet(id: key("result", run.id, dimension.id), runID: run.id, dimensionID: dimension.id, label: "NAS 实片分析 · \(dimension.name)", createdAt: date)
                try append(result, to: &next.resultSets)
                if !next.preferences.contains(where: { $0.versionID == version.id && $0.dimensionID == dimension.id }) {
                    next.preferences.append(.init(versionID: version.id, dimensionID: dimension.id, resultSetID: result.id))
                }
                switch dimension.id {
                case "summary.short", "summary.detailed":
                    let value = (dimension.id == "summary.short" ? asset.summary : asset.detailed_summary) + "\n\n" + qualification
                    try addObservation(to: &next, result: result, target: whole, identity: "summary", text: value, value: value)
                    try visualCoverage(asset, result: result, into: &next)
                    try audioCoverage(asset, result: result, whole: whole, into: &next)
                case "speech.transcript":
                    for (index, speech) in asset.transcript.enumerated() {
                        let target = LibraryTarget(id: key("speech-target", run.id, String(index)), versionID: version.id, kind: "interval", startMS: speech.start_ms, endMS: speech.end_ms)
                        try append(target, to: &next.targets)
                        var metadata: [String: Any] = ["requires_review": speech.requires_review ?? true]
                        if let value = speech.stream_index { metadata["stream_index"] = value }
                        if let value = speech.avg_logprob { metadata["avg_logprob"] = value }
                        if let value = speech.no_speech_prob { metadata["no_speech_prob"] = value }
                        try addObservation(to: &next, result: result, target: target, identity: String(index), text: speech.text, value: speech.text, metadata: metadata)
                    }
                    try audioCoverage(asset, result: result, whole: whole, into: &next)
                case "media.technical":
                    var values: [String: Any] = ["duration_ms": asset.duration_ms, "width": asset.width, "height": asset.height, "byte_size": asset.byte_size, "streams": raw["streams"] ?? [], "fingerprint_method": asset.fingerprint_method]
                    for key in ["speech_language", "speech_quality", "summary_mode", "summary_levels", "summary_source_record_count", "summary_coverage", "source_start_seconds"] { if let value = raw[key] { values[key] = value } }
                    let text = "\(asset.width) × \(asset.height) · \(LibraryTarget.time(asset.duration_ms)) · \(asset.byte_size) bytes"
                    try addObservation(to: &next, result: result, target: whole, identity: "technical", text: text, value: values)
                    try append(LibraryCoverage(id: key("metadata-coverage", result.id), resultSetID: result.id, targetID: whole.id, mode: "container_metadata", sampleMS: [], status: "completed", explanation: "从容器及音视频流读取的技术信息；不是画质检测。"), to: &next.coverage)
                default:
                    for window in asset.windows {
                        let target = try windowTarget(window, versionID: version.id, into: &next)
                        if dimension.id == "description.visual" {
                            let value = window.description + (window.uncertainty.isEmpty ? "" : "\n不确定性：" + window.uncertainty)
                            try addObservation(to: &next, result: result, target: target, identity: window.id, text: value, value: value)
                        } else {
                            let labels: [String]
                            switch dimension.id {
                            case "scene.environment": labels = window.scenes
                            case "event.action": labels = window.actions
                            case "text.ocr": labels = window.visible_text
                            default: labels = window.quality_notes
                            }
                            // No observation does not mean absence: coverage records that the window was examined.
                            if !labels.isEmpty {
                                let warning = dimension.id == "quality.visual_hints" ? "；仅抽样视觉提示，未做稳定度或逐帧画质测量" : ""
                                let value: [String: Any] = ["labels": labels, "uncertainty": window.uncertainty, "basis": "sampled_frames"]
                                try addObservation(to: &next, result: result, target: target, identity: window.id, text: labels.joined(separator: " · ") + warning, value: value)
                            }
                        }
                    }
                    try visualCoverage(asset, result: result, into: &next)
                }
            }
        }
        try LibraryDatabase.validate(next)
        return (next, report)
    }

    private struct LegacySnapshot: Decodable {
        let schemaVersion: Int
        let assets: [MediaAsset]
        let evidence: [Evidence]
        let favorites: Set<String>
        let notes: [String: String]
        let savedSelections: [SavedSelection]
    }

    /// Old evidence is archived with unknown recipe/coverage. It never gains new-run provenance.
    static func applyLegacy(data: Data, to snapshot: LibrarySnapshot, sourceRoot: URL) throws -> (LibrarySnapshot, LibraryAnalysisImportReport) {
        let old = try JSONDecoder().decode(LegacySnapshot.self, from: data)
        try require(old.schemaVersion == 1 && snapshot.schemaVersion == 3, "不支持此旧版快照格式。")
        try require(!snapshot.assets.contains(where: \.isExample), "旧版真实素材不能迁入示例资料库。")
        try require(Set(old.assets.map(\.id)).count == old.assets.count, "旧版素材 ID 重复。")
        try validateRoot(sourceRoot)
        var next = snapshot, report = LibraryAnalysisImportReport()
        let sourceID = try ensureSource(in: &next, root: sourceRoot)
        let unknownDate = Date(timeIntervalSince1970: 0) // Explicitly unknown; not a fabricated execution date.
        let dimension = LibraryDimension(id: "legacy.evidence", name: "旧版历史证据", valueType: "object", schemaVersion: 1, icon: "clock.arrow.circlepath")
        try append(dimension, to: &next.dimensions)
        var versionForAsset: [String: String] = [:]
        var localForAsset: [String: String] = [:]
        for asset in old.assets {
            try validPath(asset.relative_path)
            try require(asset.duration.isFinite && asset.duration >= 0 && asset.duration < Double(Int64.max / 1000), "旧版时长无效。")
            let localIDs = Set(next.locations.filter { $0.sourceID == sourceID && $0.relativePath == asset.relative_path }.compactMap { location in next.versions.first { $0.id == location.versionID }?.assetID })
            try require(localIDs.count <= 1, "旧版来源位置关联多个素材。")
            let assetID = localIDs.first ?? asset.id
            if localIDs.isEmpty && next.assets.contains(where: { $0.id == assetID }) { throw LibraryDataError(message: "旧版素材 ID 已用于不同来源。") }
            let versionID = key("legacy-version", sourceID, asset.id, asset.version)
            let prior = next.versions.first { $0.id == versionID }
            let revision = prior?.revision ?? ((next.versions.filter { $0.assetID == assetID }.map(\.revision).max() ?? 0) + 1)
            let version = LibraryVersion(id: versionID, assetID: assetID, revision: revision, durationMS: asset.kind == "image" ? nil : Int64((asset.duration * 1000).rounded()), width: asset.width, height: asset.height, byteSize: 0, fingerprint: asset.version, fingerprintMethod: "legacy change detector; byte size and original method metadata unavailable")
            try append(version, to: &next.versions)
            if !next.assets.contains(where: { $0.id == assetID }) {
                next.assets.append(.init(id: assetID, name: asset.name, kind: asset.kind, currentVersionID: versionID, isExample: false))
                report.importedAssets += 1
            }
            try append(LibraryLocation(id: key("legacy-location", versionID, sourceID), versionID: versionID, sourceID: sourceID, relativePath: asset.relative_path, available: true), to: &next.locations)
            try append(LibraryTarget(id: key("whole", versionID), versionID: versionID, kind: "whole", startMS: nil, endMS: nil), to: &next.targets)
            versionForAsset[asset.id] = versionID; localForAsset[asset.id] = assetID
        }
        var evidenceObservation: [String: String] = [:]
        var evidenceTarget: [String: String] = [:]
        for evidence in old.evidence {
            guard let asset = old.assets.first(where: { $0.id == evidence.asset_id }), let versionID = versionForAsset[asset.id] else { throw LibraryDataError(message: "旧版证据找不到原素材。") }
            try require(evidence.asset_version == asset.version && evidence.isValid(for: asset), "旧版证据关联了不同版本或无效区间；未迁移。")
            let target = try legacyTarget(versionID: versionID, kind: asset.kind, start: evidence.start, end: evidence.end)
            try append(target, to: &next.targets)
            let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(evidence))
            let run = LibraryAnalysisRun(id: key("legacy-run", sourceID, evidence.id), versionID: versionID, recipeID: "legacy.unknown", model: evidence.model, provenance: "legacy", state: "archived", createdAt: unknownDate, recipeJSON: "{\"created_at\":null,\"recipe\":null,\"sampling\":null}", inputDigest: hash(try jsonData(raw)))
            if !next.runs.contains(where: { $0.id == run.id }) { report.newRuns += 1 }
            try append(run, to: &next.runs)
            let result = LibraryResultSet(id: key("legacy-result", run.id), runID: run.id, dimensionID: dimension.id, label: "旧版证据 · 原配方与采样范围未知", createdAt: unknownDate)
            try append(result, to: &next.resultSets)
            let observationID = key("observation", result.id, evidence.id)
            try addObservation(to: &next, result: result, target: target, identity: evidence.id, text: evidence.text, value: raw)
            try append(LibraryCoverage(id: key("legacy-coverage", result.id), resultSetID: result.id, targetID: target.id, mode: "legacy_unknown", sampleMS: [], status: "unknown", explanation: "仅保留旧版声称关联的时间区间；原配方、执行时间、实际抽样点及覆盖程度未记录，不能视为全片分析。"), to: &next.coverage)
            evidenceObservation[evidence.id] = observationID; evidenceTarget[evidence.id] = target.id
        }
        for (oldID, text) in old.notes {
            guard let assetID = localForAsset[oldID] else { throw LibraryDataError(message: "旧版备注找不到素材。") }
            try append(LibraryAnnotation(id: key("legacy-note", sourceID, oldID), assetID: assetID, text: text, createdAt: unknownDate, supersedesID: nil), to: &next.annotations)
        }
        // Selections go into the user's primary collection; favorites retain a separate named collection.
        if next.collections.isEmpty { next.collections.append(.init(id: key("legacy-selections", sourceID), name: "灵感选集", revision: 1)) }
        let collectionID = next.collections[0].id
        let selectionsBefore = next.selections.count
        for selection in old.savedSelections {
            guard let asset = old.assets.first(where: { $0.id == selection.assetID }), let versionID = versionForAsset[asset.id] else { throw LibraryDataError(message: "旧版选段找不到素材。") }
            try require(selection.assetVersion == asset.version, "旧版选段关联了不同原件版本。")
            let target = try legacyTarget(versionID: versionID, kind: asset.kind, start: selection.start, end: selection.end)
            try append(target, to: &next.targets)
            let observationID: String?
            if let evidenceID = selection.evidenceID {
                try require(evidenceTarget[evidenceID] == target.id, "旧版选段与引用证据的时间区间不匹配。")
                observationID = evidenceObservation[evidenceID]
            } else { observationID = nil }
            try append(LibrarySelection(id: key("legacy-selection", sourceID, selection.id), collectionID: collectionID, targetID: target.id, observationID: observationID, reason: selection.text, addedAt: unknownDate), to: &next.selections)
        }
        if next.selections.count > selectionsBefore { next.collections[0].revision += 1 }
        if !old.favorites.isEmpty {
            let favoriteID = key("legacy-favorites", sourceID)
            if !next.collections.contains(where: { $0.id == favoriteID }) { next.collections.append(.init(id: favoriteID, name: "旧版收藏", revision: 1)) }
            let before = next.selections.count
            for oldID in old.favorites.sorted() {
                guard let versionID = versionForAsset[oldID] else { throw LibraryDataError(message: "旧版收藏找不到素材。") }
                try append(LibrarySelection(id: key("legacy-favorite", sourceID, oldID), collectionID: favoriteID, targetID: key("whole", versionID), observationID: nil, reason: "旧版收藏", addedAt: unknownDate), to: &next.selections)
            }
            if before != next.selections.count, let index = next.collections.firstIndex(where: { $0.id == favoriteID }) { next.collections[index].revision += 1 }
        }
        try LibraryDatabase.validate(next)
        report.messages.append("旧版创建时间未知；历史证据保留独立版本与 unknown 配方，不提升为新分析结果。")
        return (next, report)
    }

    private static func legacyTarget(versionID: String, kind: String, start: Double, end: Double) throws -> LibraryTarget {
        if kind == "image" {
            try require(start == 0 && end == 0, "旧版图片选段范围无效。")
            return .init(id: key("whole", versionID), versionID: versionID, kind: "whole", startMS: nil, endMS: nil)
        }
        try require(start.isFinite && end.isFinite && start >= 0 && end > start && end < Double(Int64.max / 1000), "旧版时间区间无效。")
        let first = Int64((start * 1000).rounded()), last = Int64((end * 1000).rounded())
        return .init(id: key("legacy-interval", versionID, String(first), String(last)), versionID: versionID, kind: "interval", startMS: first, endMS: last)
    }

    private static func validate(_ a: Asset) throws {
        try validPath(a.relative_path)
        try require(!a.id.isEmpty && !a.version_id.isEmpty && !a.run_id.isEmpty && a.kind == "video", "素材身份或媒体类型无效。")
        try require(a.duration_ms > 0 && a.width > 0 && a.height > 0 && a.byte_size > 0, "素材技术信息不完整。")
        try require(a.fingerprint_method == fingerprintMethod && a.fingerprint.count == 64 && a.fingerprint.allSatisfy { "0123456789abcdef".contains($0) }, "原件指纹算法不兼容，拒绝错误身份关联。")
        try require(!a.summary.isEmpty && !a.detailed_summary.isEmpty, "完整分析缺少摘要。")
        try require(["completed", "complete", "no_audio"].contains(a.speech_status), "完整分析缺少已完成的音轨检查。")
        try require(a.speech_status != "no_audio" || a.transcript.isEmpty, "无音轨素材不能包含转录。")
        var cursor: Int64 = 0, ids = Set<String>()
        for w in a.windows {
            try require(!w.id.isEmpty && ids.insert(w.id).inserted && w.start_ms == cursor && w.end_ms > w.start_ms && w.end_ms <= a.duration_ms, "视觉分析窗口重复、越界或存在未分析空隙。")
            try require(!w.sample_ms.isEmpty && Set(w.sample_ms).count == w.sample_ms.count && w.sample_ms == w.sample_ms.sorted() && w.sample_ms.allSatisfy { $0 >= w.start_ms && $0 < w.end_ms }, "视觉采样点不在对应窗口内。")
            try require(!w.description.isEmpty, "完整分析窗口缺少实际画面描述。")
            cursor = w.end_ms
        }
        try require(cursor == a.duration_ms, "视觉分析尚未覆盖全时长窗口。")
        for t in a.transcript {
            try require(t.start_ms >= 0 && t.end_ms > t.start_ms && t.end_ms <= a.duration_ms && !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "转录时间区间无效。")
        }
        if let coverage = a.speech_coverage {
            try require(a.speech_status == "no_audio" ? coverage.isEmpty : !coverage.isEmpty, "音轨状态与实际覆盖记录不一致。")
            for c in coverage {
                try require(c.stream_index >= 0 && c.start_ms >= 0 && c.end_ms > c.start_ms && c.end_ms <= a.duration_ms && ["succeeded", "completed"].contains(c.status), "音轨覆盖区间或状态无效。")
            }
            for t in a.transcript {
                if let stream = t.stream_index { try require(coverage.contains { $0.stream_index == stream && $0.start_ms <= t.start_ms && $0.end_ms >= t.end_ms }, "转录区间超出该音轨实际处理范围。") }
            }
        }
    }
    private static func visualCoverage(_ a: Asset, result: LibraryResultSet, into s: inout LibrarySnapshot) throws {
        for w in a.windows {
            let target = try windowTarget(w, versionID: a.version_id, into: &s)
            try append(LibraryCoverage(id: key("visual-coverage", result.id, w.id), resultSetID: result.id, targetID: target.id, mode: "sampled_frames", sampleMS: w.sample_ms, status: "completed", explanation: "窗口内抽取 \(w.sample_ms.count) 帧；记录为请求取帧时刻，实际解码帧可能稍后。未观察帧和连续动作不能由此确认。\(w.uncertainty)"), to: &s.coverage)
        }
    }
    private static func audioCoverage(_ a: Asset, result: LibraryResultSet, whole: LibraryTarget, into s: inout LibrarySnapshot) throws {
        let absent = a.speech_status == "no_audio"
        let text = absent ? "已检查原片：无音轨，未执行转录。" : (a.transcript.isEmpty ? "已处理完整源音轨，未识别出可用语音；不等同于确定无声音。" : "已处理完整源音轨；时间码与内容由自动转录产生，需人工核对。")
        if !absent, let coverage = a.speech_coverage {
            for (index, c) in coverage.enumerated() {
                let target = LibraryTarget(id: key("audio-range", a.version_id, String(c.stream_index), String(c.start_ms), String(c.end_ms)), versionID: a.version_id, kind: "interval", startMS: c.start_ms, endMS: c.end_ms)
                try append(target, to: &s.targets)
                var metadata: [String: Any] = ["stream_index": c.stream_index, "mode": c.mode]
                if let value = c.input_sha256 { metadata["input_sha256"] = value }
                try append(LibraryCoverage(id: key("audio-coverage", result.id, String(index)), resultSetID: result.id, targetID: target.id, mode: "audio_interval", sampleMS: [], status: "completed", explanation: text + " 音轨索引 \(c.stream_index)。", metadataJSON: jsonText(metadata)), to: &s.coverage)
            }
        } else {
            try append(LibraryCoverage(id: key("audio-coverage", result.id), resultSetID: result.id, targetID: whole.id, mode: absent ? "audio_absent" : "audio_interval", sampleMS: [], status: absent ? "not_applicable" : "completed", explanation: text), to: &s.coverage)
        }
    }
    private static func windowTarget(_ w: Window, versionID: String, into s: inout LibrarySnapshot) throws -> LibraryTarget {
        let target = LibraryTarget(id: key("window", versionID, String(w.start_ms), String(w.end_ms)), versionID: versionID, kind: "interval", startMS: w.start_ms, endMS: w.end_ms)
        try append(target, to: &s.targets)
        return target
    }
    private static func addObservation(to s: inout LibrarySnapshot, result: LibraryResultSet, target: LibraryTarget, identity: String, text: String, value: Any, metadata: [String: Any]? = nil) throws {
        try append(LibraryObservation(id: key("observation", result.id, identity), resultSetID: result.id, targetID: target.id, text: text, valueJSON: jsonText(value), metadataJSON: metadata.map { try jsonText($0) }), to: &s.observations)
    }
    private static func ensureSource(in s: inout LibrarySnapshot, root: URL) throws -> String {
        let path = root.standardizedFileURL.path
        if let source = s.sources.first(where: { $0.rootPath == path && $0.kind != "example" }) { return source.id }
        let id = key("nas-source", path)
        try append(LibrarySource(id: id, name: "NAS · " + root.lastPathComponent, kind: "nas", rootPath: path), to: &s.sources)
        return id
    }
    private static func validateRoot(_ root: URL) throws {
        try require(root.isFileURL && root.path.hasPrefix("/") && root.path != "/" && !root.path.contains("\0"), "需要独立的本机 NAS 素材挂载目录。")
    }
    private static func validPath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        try require(!path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0") && !components.contains("..") && !components.contains(".") && !components.contains(""), "原件相对路径越过来源目录。")
    }
    private static func parseDate(_ text: String) throws -> Date {
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let value = fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) else { throw LibraryDataError(message: "分析创建时间无效。") }
        return value
    }
    private static func append<T: Identifiable & Equatable>(_ value: T, to rows: inout [T]) throws where T.ID: Equatable {
        if let existing = rows.first(where: { $0.id == value.id }) {
            try require(existing == value, "清单 ID 与既有记录内容冲突；历史记录不可覆盖。")
        } else { rows.append(value) }
    }
    private static func require(_ condition: Bool, _ message: String) throws { if !condition { throw LibraryDataError(message: message) } }
    private static func key(_ parts: String...) -> String { "import-" + hash(Data(parts.map { "\($0.utf8.count):\($0)" }.joined().utf8)) }
    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) }
    private static func jsonText(_ value: Any) throws -> String { String(decoding: try jsonData(value), as: UTF8.self) }
}
