import Foundation
import XCTest
@testable import XMediaHub

final class LibraryAnalysisImportTests: XCTestCase {
    @MainActor
    func testOptionalRealBatchFixtureAcceptance() throws {
        guard let path = ProcessInfo.processInfo.environment["XMH_ANALYSIS_IMPORT_FIXTURE"] else { throw XCTSkip("Set a private text manifest path to validate real worker output") }
        do {
            let (snapshot, report) = try LibraryAnalysisImport.apply(data: Data(contentsOf: URL(fileURLWithPath: path)), to: LibrarySeed.empty(), sourceRoot: source)
            XCTAssertGreaterThan(report.importedAssets, 0)
            let (again, repeated) = try LibraryAnalysisImport.apply(data: Data(contentsOf: URL(fileURLWithPath: path)), to: snapshot, sourceRoot: source)
            XCTAssertEqual(again, snapshot); XCTAssertEqual(repeated.newRuns, 0)
            let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
            let store = LibraryStore(libraryURL: root.appendingPathComponent("Fixture.xmhlibrary"), seed: false)
            if let legacy = ProcessInfo.processInfo.environment["XMH_LEGACY_IMPORT_FIXTURE"] {
                try store.importLegacySnapshot(at: URL(fileURLWithPath: legacy), sourceRoot: source)
            }
            try store.importAnalysisBatch(at: URL(fileURLWithPath: path), sourceRoot: source)
            let saved = store.snapshot
            try store.importAnalysisBatch(at: URL(fileURLWithPath: path), sourceRoot: source)
            XCTAssertEqual(store.snapshot, saved)
            XCTAssertEqual(LibraryStore(libraryURL: store.libraryURL, seed: false).snapshot, saved)
        } catch {
            XCTFail("Real analysis fixture import: \(String(reflecting: error))")
            throw error
        }
    }
    private let source = URL(fileURLWithPath: "/offline-nas/Originals", isDirectory: true)
    private func fixture(speech: String = "complete") -> [String: Any] {
        ["format": "xmediahub.analysis.v2", "batch_id": "batch-one", "status": "completed",
         "recipe": ["id": "full-v2", "model": "local-vision", "window_seconds": 10, "sample_count": 2],
         "assets": [["id": "external-asset", "version_id": "external-version", "relative_path": "one.MP4", "kind": "video",
                      "fingerprint": String(repeating: "a", count: 64), "fingerprint_method": LibraryAnalysisImport.fingerprintMethod,
                      "duration_ms": 20000, "width": 1920, "height": 1080, "byte_size": 100000,
                      "streams": speech == "no_audio" ? [["codec_type": "video", "codec_name": "hevc"]] : [["codec_type": "video", "codec_name": "hevc"], ["codec_type": "audio", "codec_name": "aac"]],
                      "run_id": "run-one", "created_at": "2026-11-30T02:30:00.123Z", "status": "completed", "unchanged": true, "errors": [],
                      "windows": [["id": "w1", "start_ms": 0, "end_ms": 10000, "sample_ms": [2500, 7500], "description": "海面与远山", "scenes": ["海岸"], "actions": [], "visible_text": [], "quality_notes": ["主体清晰"], "uncertainty": "无法确认帧间动作"],
                                  ["id": "w2", "start_ms": 10000, "end_ms": 20000, "sample_ms": [12500, 17500], "description": "沿海步行", "scenes": ["海岸"], "actions": ["行走"], "visible_text": ["步道"], "quality_notes": [], "uncertainty": ""]],
                      "transcript": [], "speech_status": speech, "summary": "沿海旅行", "detailed_summary": "拍摄海面与沿海步道。"]]]
    }
    private func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: .sortedKeys) }
    private func mutateAsset(_ object: [String: Any], _ change: (inout [String: Any]) -> Void) -> [String: Any] {
        var value = object, assets = value["assets"] as! [[String: Any]]
        change(&assets[0]); value["assets"] = assets; return value
    }
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xmh-analysis-import-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor
    func testRealBatchIsOfflineReadableIdempotentAndSurvivesRestart() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = root.appendingPathComponent("batch.json")
        try data(fixture()).write(to: batch)
        let library = root.appendingPathComponent("Real.xmhlibrary")
        let store = LibraryStore(libraryURL: library, seed: false)
        let first = try store.importAnalysisBatch(at: batch, sourceRoot: source)
        XCTAssertEqual(first.importedAssets, 1); XCTAssertEqual(first.newRuns, 1)
        let snapshot = store.snapshot
        XCTAssertEqual(snapshot.assets.count, 1)
        XCTAssertFalse(snapshot.assets[0].isExample)
        XCTAssertEqual(snapshot.runs[0].provenance, "analysis")
        XCTAssertNotNil(snapshot.runs[0].inputDigest)
        let visual = try XCTUnwrap(snapshot.resultSets.first { $0.dimensionID == "description.visual" })
        XCTAssertEqual(snapshot.coverage.filter { $0.resultSetID == visual.id }.flatMap(\.sampleMS), [2500, 7500, 12500, 17500])
        XCTAssertTrue(store.observations(for: snapshot.assets[0]).contains { $0.text.contains("逐帧") })
        let second = try store.importAnalysisBatch(at: batch, sourceRoot: source)
        XCTAssertEqual(second.newRuns, 0)
        XCTAssertEqual(store.snapshot, snapshot)
        XCTAssertEqual(LibraryStore(libraryURL: library, seed: false).snapshot, snapshot)
        XCTAssertNil(store.mediaURL(for: snapshot.assets[0]))
        store.query = "海岸"
        XCTAssertEqual(store.filteredAssets.count, 1, "Metadata remains searchable without NAS access")
        let evidence = try XCTUnwrap(store.observations(for: snapshot.assets[0]).first)
        store.saveSelection(evidence)
        let output = root.appendingPathComponent("selection.json")
        try store.exportCollection(to: output)
        let exported = try String(contentsOf: output, encoding: .utf8)
        XCTAssertFalse(exported.contains(source.path))
        XCTAssertFalse(exported.contains("rootPath"))
    }

    @MainActor
    func testConflictsInvalidRangesAndUnknownFormatsNeverChangeMemoryOrDisk() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = root.appendingPathComponent("batch.json"), library = root.appendingPathComponent("Real.xmhlibrary")
        let store = LibraryStore(libraryURL: library, seed: false)
        try data(fixture()).write(to: batch)
        try store.importAnalysisBatch(at: batch, sourceRoot: source)
        let snapshot = store.snapshot
        var badFormat = fixture(); badFormat["format"] = "xmediahub.analysis.v99"
        let changedSummary = mutateAsset(fixture()) { $0["summary"] = "changed existing run" }
        let crossVersion = mutateAsset(fixture()) { $0["version_id"] = "other-version"; $0["fingerprint"] = String(repeating: "b", count: 64) }
        let outOfRange = mutateAsset(fixture()) { a in
            var windows = a["windows"] as! [[String: Any]]; windows[1]["end_ms"] = 21000; a["windows"] = windows
        }
        let missingCoverage = mutateAsset(fixture()) { a in a["windows"] = Array((a["windows"] as! [[String: Any]]).prefix(1)) }
        let traversal = mutateAsset(fixture()) { $0["relative_path"] = "../one.MP4" }
        for invalid in [badFormat, changedSummary, crossVersion, outOfRange, missingCoverage, traversal] {
            try data(invalid).write(to: batch)
            XCTAssertThrowsError(try store.importAnalysisBatch(at: batch, sourceRoot: source))
            XCTAssertEqual(store.snapshot, snapshot)
            XCTAssertEqual(LibraryStore(libraryURL: library, seed: false).snapshot, snapshot)
        }
    }

    func testSilenceAndAbsentAudioHaveDifferentCoverageAndNoInventedTranscript() throws {
        let (silent, _) = try LibraryAnalysisImport.apply(data: data(fixture()), to: LibrarySeed.empty(), sourceRoot: source)
        let (absent, _) = try LibraryAnalysisImport.apply(data: data(fixture(speech: "no_audio")), to: LibrarySeed.empty(), sourceRoot: source)
        for snapshot in [silent, absent] {
            let result = try XCTUnwrap(snapshot.resultSets.first { $0.dimensionID == "speech.transcript" })
            XCTAssertFalse(snapshot.observations.contains { $0.resultSetID == result.id })
            let coverage = try XCTUnwrap(snapshot.coverage.first { $0.resultSetID == result.id })
            XCTAssertEqual(coverage.mode, snapshot == silent ? "audio_interval" : "audio_absent")
            XCTAssertEqual(coverage.status, snapshot == silent ? "completed" : "not_applicable")
        }
        let failed = mutateAsset(fixture()) { $0["speech_status"] = "failed" }
        XCTAssertThrowsError(try LibraryAnalysisImport.apply(data: data(failed), to: LibrarySeed.empty(), sourceRoot: source))
    }

    func testCheckpointSkipsUnfinishedAssetsWithoutPretendingTheyWereAnalyzed() throws {
        var input = fixture()
        var assets = input["assets"] as! [[String: Any]]
        assets.append(["id": "not-done", "relative_path": "two.MP4", "status": "running", "unchanged": false])
        input["assets"] = assets; input["status"] = "running"
        let (snapshot, report) = try LibraryAnalysisImport.apply(data: data(input), to: LibrarySeed.empty(), sourceRoot: source)
        XCTAssertEqual(snapshot.assets.count, 1)
        XCTAssertEqual(report.skippedAssets, 1)
        XCTAssertEqual(report.messages.count, 1)
    }

    func testSummaryRepairKeepsItsActualRecipeWithoutExportingRuntimeErrors() throws {
        var input = fixture()
        var recipe = input["recipe"] as! [String: Any]
        recipe["reuse_key"] = "original-recipe"
        input["recipe"] = recipe
        input = mutateAsset(input) { asset in
            asset["summary_repair"] = ["id": "xmediahub.summary-json-schema.v1", "trigger": "previous_summary_validation_failed",
                                       "base_recipe_key": "original-recipe", "response_format": ["type": "json_schema"],
                                       "inherits": ["visual_windows", "full_audio_transcript"], "prompt_suffix": "返回两个必需字段",
                                       "previous_errors": [["error": "/private/runtime/path"]], "token": "never-export"]
        }
        let (snapshot, _) = try LibraryAnalysisImport.apply(data: data(input), to: LibrarySeed.empty(), sourceRoot: source)
        let stored = try XCTUnwrap(snapshot.runs.first?.recipeJSON)
        XCTAssertTrue(stored.contains("xmediahub.summary-json-schema.v1"))
        XCTAssertTrue(stored.contains("返回两个必需字段"))
        XCTAssertFalse(stored.contains("/private/runtime/path"))
        XCTAssertFalse(stored.contains("never-export"))
        let (repeated, _) = try LibraryAnalysisImport.apply(data: data(input), to: snapshot, sourceRoot: source)
        XCTAssertEqual(repeated, snapshot)
        let changed = mutateAsset(input) { asset in
            var repair = asset["summary_repair"] as! [String: Any]
            repair["prompt_suffix"] = "changed execution instruction"; asset["summary_repair"] = repair
        }
        XCTAssertThrowsError(try LibraryAnalysisImport.apply(data: data(changed), to: snapshot, sourceRoot: source))
    }

    func testAudioStreamRangesConfidenceAndRecipeRemainInspectable() throws {
        var input = mutateAsset(fixture()) { asset in
            asset["speech_coverage"] = [["stream_index": 1, "start_ms": 1000, "end_ms": 19000, "mode": "full_audio_with_vad", "status": "succeeded", "input_sha256": String(repeating: "c", count: 64)]]
            asset["transcript"] = [["start_ms": 2000, "end_ms": 4000, "text": "向前走", "stream_index": 1, "avg_logprob": -0.8, "no_speech_prob": 0.2, "requires_review": true]]
            asset["speech_language"] = [["stream_index": 1, "language": "zh", "probability": 0.8]]
        }
        var recipe = input["recipe"] as! [String: Any]
        recipe["visual_prompt_sha256"] = "prompt-hash"; recipe["speech_revision"] = "fixed-asr-revision"
        recipe["source_root"] = "/private/do-not-export"; recipe["token"] = "never-persist"
        input["recipe"] = recipe
        let (snapshot, _) = try LibraryAnalysisImport.apply(data: data(input), to: LibrarySeed.empty(), sourceRoot: source)
        let speechResult = try XCTUnwrap(snapshot.resultSets.first { $0.dimensionID == "speech.transcript" })
        let observation = try XCTUnwrap(snapshot.observations.first { $0.resultSetID == speechResult.id })
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(observation.metadataJSON).utf8)) as? [String: Any])
        XCTAssertEqual(metadata["stream_index"] as? Int, 1)
        XCTAssertEqual(metadata["avg_logprob"] as? Double, -0.8)
        XCTAssertEqual(metadata["requires_review"] as? Bool, true)
        let coverage = try XCTUnwrap(snapshot.coverage.first { $0.resultSetID == speechResult.id })
        let target = try XCTUnwrap(snapshot.targets.first { $0.id == coverage.targetID })
        XCTAssertEqual(target.startMS, 1000); XCTAssertEqual(target.endMS, 19000)
        XCTAssertTrue(try XCTUnwrap(snapshot.runs.first?.recipeJSON).contains("fixed-asr-revision"))
        XCTAssertFalse(try XCTUnwrap(snapshot.runs.first?.recipeJSON).contains("never-persist"))
        XCTAssertFalse(try XCTUnwrap(snapshot.runs.first?.recipeJSON).contains("/private"))
        let badStream = mutateAsset(input) { asset in
            asset["transcript"] = [["start_ms": 0, "end_ms": 4000, "text": "越过音轨", "stream_index": 1]]
        }
        XCTAssertThrowsError(try LibraryAnalysisImport.apply(data: data(badStream), to: LibrarySeed.empty(), sourceRoot: source))
    }

    @MainActor
    func testLegacyNotesSelectionsFavoritesAndEvidenceKeepTheirOwnVersion() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let legacyFile = root.appendingPathComponent("legacy.json"), batch = root.appendingPathComponent("batch.json")
        let fingerprint = String(repeating: "a", count: 64)
        let old: [String: Any] = ["schemaVersion": 1,
            "assets": [["id": "legacy-asset", "name": "one.MP4", "relative_path": "one.MP4", "kind": "video", "duration": 20, "width": 1920, "height": 1080, "version": fingerprint]],
            "evidence": [["id": "old-evidence", "asset_id": "legacy-asset", "asset_version": fingerprint, "start": 0, "end": 10, "text": "原有观察", "tags": ["旧标签"], "channel": "visual", "model": "old-model"]],
            "favorites": ["legacy-asset"], "notes": ["legacy-asset": "保留人工笔记"],
            "savedSelections": [["id": "old-selection", "assetID": "legacy-asset", "assetVersion": fingerprint, "start": 0, "end": 10, "evidenceID": "old-evidence", "text": "人工选段"]]]
        try data(old).write(to: legacyFile); try data(fixture()).write(to: batch)
        let store = LibraryStore(libraryURL: root.appendingPathComponent("Real.xmhlibrary"), seed: false)
        try store.importLegacySnapshot(at: legacyFile, sourceRoot: source)
        let legacy = store.snapshot
        try store.importLegacySnapshot(at: legacyFile, sourceRoot: source)
        XCTAssertEqual(store.snapshot, legacy)
        XCTAssertEqual(legacy.runs.first?.provenance, "legacy")
        XCTAssertEqual(legacy.runs.first?.recipeID, "legacy.unknown")
        XCTAssertEqual(legacy.coverage.first?.status, "unknown")
        XCTAssertEqual(legacy.selections.count, 2)
        try store.importAnalysisBatch(at: batch, sourceRoot: source)
        XCTAssertEqual(store.snapshot.assets.count, 1, "Same source path reuses the old asset identity")
        XCTAssertEqual(store.snapshot.assets[0].id, "legacy-asset")
        XCTAssertEqual(store.snapshot.versions.count, 2, "Unknown legacy metadata is retained, not silently overwritten")
        XCTAssertEqual(store.note(for: store.snapshot.assets[0]), "保留人工笔记")
        XCTAssertEqual(store.snapshot.selections, legacy.selections)
        XCTAssertEqual(store.snapshot.annotations, legacy.annotations)
        XCTAssertEqual(store.snapshot.observations.filter { $0.id == legacy.observations[0].id }, legacy.observations)
        let complete = store.snapshot
        try store.importAnalysisBatch(at: batch, sourceRoot: source)
        try store.importLegacySnapshot(at: legacyFile, sourceRoot: source)
        XCTAssertEqual(store.snapshot, complete)
    }
}
