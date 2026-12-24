import XCTest
import CSQLite
@testable import XMediaHub

final class LibraryEnrichmentTests: XCTestCase {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xmh-v3-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func snapshot() -> LibrarySnapshot {
        var s = LibrarySnapshot(id: "library", name: "Fixture")
        s.assets = [.init(id: "asset", name: "fixture.heic", kind: "image", currentVersionID: "version", isExample: false)]
        s.versions = [.init(id: "version", assetID: "asset", revision: 1, durationMS: nil, width: 100, height: 100, byteSize: 40, fingerprint: "input-digest", fingerprintMethod: "fixture")]
        s.targets = [.init(id: "whole", versionID: "version", kind: "whole", startMS: nil, endMS: nil)]
        s.annotations = [.init(id: "note", assetID: "asset", text: "keep my annotation", createdAt: Date(timeIntervalSince1970: 100), supersedesID: nil)]
        s.collections = [.init(id: "collection", name: "my choices", revision: 1)]
        s.selections = [.init(id: "selection", collectionID: "collection", targetID: "whole", observationID: nil, reason: "keep choice", addedAt: Date(timeIntervalSince1970: 100))]
        return s
    }
    private func enrichment(digest: String = "input-digest") -> LibraryEnrichment {
        let run = LibraryExtractionRun(id: "extract", versionID: "version", tool: "ExifTool", toolVersion: "test", recipeVersion: "metadata-v1", parameters: .object(["groupNames": .bool(true)]), inputDigest: digest, state: "complete", createdAt: Date(timeIntervalSince1970: 200))
        let scope = LibraryEvidenceScope(id: "scope", targetID: "whole")
        let property = LibraryProperty(id: "property", runID: "extract", scopeID: "scope", field: "capture.time", fieldVersion: 1, status: "present", evidenceKind: "embedded", value: .object(["raw": .string("2026:08:30 12:30:00"), "timezoneStatus": .string("unknown"), "precision": .string("second")]), text: "设备记录了拍摄时间，时区未写入。", sourceTags: ["EXIF:DateTimeOriginal"])
        return LibraryEnrichment(runs: [run], scopes: [scope], properties: [property])
    }
    private func data(_ enrichment: LibraryEnrichment) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(LibraryEnrichmentImport.Batch(format: "xmediahub.enrichment.v3", libraryID: "library", enrichment: enrichment))
    }
    private func sql(_ file: URL, _ statement: String) throws -> [[String]] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, statement, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw LibraryDataError(message: String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        var rows: [[String]] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw LibraryDataError(message: String(cString: sqlite3_errmsg(db))) }
            rows.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
        }
        return rows
    }
    func testAdditiveImportPersistsAndReplaysWithoutChangingNotesAndSelections() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("catalog.sqlite")
        let db = try LibraryDatabase(url: file), initial = snapshot()
        try db.save(initial)
        let next = try LibraryEnrichmentImport.apply(data: data(enrichment()), to: initial)
        XCTAssertEqual(next.annotations, initial.annotations)
        XCTAssertEqual(next.selections, initial.selections)
        XCTAssertEqual(try LibraryEnrichmentImport.apply(data: data(enrichment()), to: next), next)
        try db.save(next)
        XCTAssertEqual(try LibraryDatabase(url: file).load(), next)
        var stripped = next; stripped.enrichment = nil
        XCTAssertThrowsError(try db.save(stripped))
        XCTAssertEqual(try db.load(), next)
    }
    func testRejectsStaleInputAndConflictingImmutableReplay() throws {
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(enrichment(digest: "stale")), to: snapshot()))
        let next = try LibraryEnrichmentImport.apply(data: data(enrichment()), to: snapshot())
        var conflict = enrichment(); let old = conflict.properties[0]
        conflict.properties[0] = .init(id: old.id, runID: old.runID, scopeID: old.scopeID, field: old.field, fieldVersion: 1, status: old.status, evidenceKind: old.evidenceKind, value: old.value, text: "silent replacement")
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(conflict), to: next))
    }
    func testTimeZoneStatusCoordinatesMissingStatusAndRegionsAreValidated() throws {
        func invalid(_ value: LibraryJSONValue?, field: String, status: String = "present") throws {
            var e = enrichment()
            e.properties[0] = .init(id: "property", runID: "extract", scopeID: "scope", field: field, fieldVersion: 1, status: status, evidenceKind: "embedded", value: value, text: "fixture")
            XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(e), to: snapshot()))
        }
        try invalid(.object(["raw": .string("2026:08:30 12:30:00"), "timezoneStatus": .string("unknown"), "precision": .string("second"), "utc": .string("2026-08-30T12:30:00Z")]), field: "capture.time")
        try invalid(.object(["latitude": .number(95), "longitude": .number(20)]), field: "capture.location")
        try invalid(.object([:]), field: "capture.device", status: "not_present")
        try invalid(nil, field: "capture.device")
        var e = enrichment()
        e.scopes[0].region = .init(x: 0.9, y: 0, width: 0.3, height: 0.2)
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(e), to: snapshot()))
        e.scopes[0].region = nil; e.scopes[0].pts = 900
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(e), to: snapshot()))
    }
    func testAnonymousClusterAndCrossVersionEvidenceCannotBecomeUnprovenIdentity() throws {
        var e = enrichment()
        e.properties[0] = .init(id: "property", runID: "extract", scopeID: "scope", field: "person.cluster_membership", fieldVersion: 1, status: "present", evidenceKind: "embedded", value: .object(["clusterID": .string("person-candidate-1"), "method": .string("embedding-cosine")]), text: "candidate only")
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(e), to: snapshot()))
        e.properties = enrichment().properties
        var s = snapshot()
        s.versions.append(.init(id: "other-version", assetID: "asset", revision: 2, durationMS: nil, width: 100, height: 100, byteSize: 60, fingerprint: "new", fingerprintMethod: "fixture"))
        s.targets.append(.init(id: "other-target", versionID: "other-version", kind: "whole", startMS: nil, endMS: nil))
        e.scopes = [.init(id: "scope", targetID: "other-target")]
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(e), to: s))
    }
    func testV2MigrationKeepsHistoryAndMakesConsistentV2Backup() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("catalog.sqlite")
        var initial = snapshot()
        initial.dimensions = [.init(id: "description", name: "Description", valueType: "text", schemaVersion: 1, icon: "eye")]
        initial.runs = [.init(id: "old-analysis", versionID: "version", recipeID: "old-recipe", model: "old-model", provenance: "fixture", state: "succeeded", createdAt: Date(timeIntervalSince1970: 100))]
        initial.resultSets = [.init(id: "old-results", runID: "old-analysis", dimensionID: "description", label: "Prior interpretation", createdAt: Date(timeIntervalSince1970: 100))]
        initial.observations = [.init(id: "old-observation", resultSetID: "old-results", targetID: "whole", text: "keep prior evidence", valueJSON: "\"keep prior evidence\"")]
        initial.coverage = [.init(id: "old-coverage", resultSetID: "old-results", targetID: "whole", mode: "image", sampleMS: [], status: "complete", explanation: "fixture")]
        initial.preferences = [.init(versionID: "version", dimensionID: "description", resultSetID: "old-results")]
        initial.selections = [.init(id: "selection", collectionID: "collection", targetID: "whole", observationID: "old-observation", reason: "keep choice", addedAt: Date(timeIntervalSince1970: 100))]
        var db: LibraryDatabase? = try LibraryDatabase(url: file); try db!.save(initial); db = nil
        // Construct the previous on-disk schema using an isolated fixture only.
        for table in ["derived_artifacts", "media_relations", "properties", "evidence_scopes", "extraction_runs"] { _ = try sql(file, "DROP TABLE \(table)") }
        _ = try sql(file, "ALTER TABLE library_meta RENAME TO old_meta")
        _ = try sql(file, "CREATE TABLE library_meta(id TEXT PRIMARY KEY, name TEXT NOT NULL, schema_version INTEGER NOT NULL CHECK(schema_version=2))")
        _ = try sql(file, "INSERT INTO library_meta SELECT id,name,2 FROM old_meta")
        _ = try sql(file, "DROP TABLE old_meta"); _ = try sql(file, "PRAGMA user_version=2")
        let history = try sql(file, "SELECT payload FROM collection_revisions")
        let annotations = try sql(file, "SELECT payload FROM annotations")
        let evidence = try sql(file, "SELECT payload FROM observations")
        db = try LibraryDatabase(url: file)
        XCTAssertEqual(try db!.load(), initial)
        XCTAssertEqual(try sql(file, "SELECT payload FROM collection_revisions"), history)
        XCTAssertEqual(try sql(file, "SELECT payload FROM annotations"), annotations)
        XCTAssertEqual(try sql(file, "SELECT payload FROM observations"), evidence)
        XCTAssertEqual(try sql(file, "PRAGMA user_version"), [["3"]])
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("catalog.pre-v3.") })
        XCTAssertEqual(try sql(backup, "PRAGMA user_version"), [["2"]])
        XCTAssertEqual(try sql(backup, "SELECT payload FROM collection_revisions"), history)
        XCTAssertEqual(try sql(backup, "SELECT payload FROM annotations"), annotations)
        XCTAssertEqual(try sql(backup, "SELECT payload FROM observations"), evidence)
    }
    func testV2JSONStillDecodesWithoutManufacturedEnrichment() throws {
        let encoder = JSONEncoder()
        var old = snapshot(); old.schemaVersion = 2
        let decoded = try JSONDecoder().decode(LibrarySnapshot.self, from: encoder.encode(old))
        XCTAssertEqual(decoded.schemaVersion, 2)
        XCTAssertNil(decoded.enrichment)
        try LibraryDatabase.validate(decoded)
    }
    func testCacheKeyChangesWithToolSettingsAndUpstreamEvidence() throws {
        let version = snapshot().versions[0]
        var run = enrichment().runs[0]
        let baseline = try run.cacheKey(for: version)
        run.dependencyDigests = ["transcript": "reviewed-revision"]
        XCTAssertNotEqual(try run.cacheKey(for: version), baseline)
        let changedTool = LibraryExtractionRun(id: run.id, versionID: run.versionID, tool: run.tool, toolVersion: "new-version", recipeVersion: run.recipeVersion, parameters: run.parameters, inputDigest: run.inputDigest, state: run.state, createdAt: run.createdAt)
        XCTAssertNotEqual(try changedTool.cacheKey(for: version), baseline)
        let changedSettings = LibraryExtractionRun(id: run.id, versionID: run.versionID, tool: run.tool, toolVersion: run.toolVersion, recipeVersion: run.recipeVersion, parameters: .object(["groupNames": .bool(false)]), inputDigest: run.inputDigest, state: run.state, createdAt: run.createdAt)
        XCTAssertNotEqual(try changedSettings.cacheKey(for: version), baseline)
    }
    func testEvidencePropertiesMustExistAndCannotFormCircularProvenance() throws {
        var e = enrichment()
        let summary = LibraryProperty(id: "summary", runID: "extract", scopeID: "scope", field: "summary.evidence", fieldVersion: 1, status: "present", evidenceKind: "inferred", value: .string("fixture description"), text: "fixture description", evidencePropertyIDs: ["property"])
        e.properties.append(summary)
        XCTAssertNoThrow(try LibraryEnrichmentImport.apply(data: data(e), to: snapshot()))
        e.properties[0].evidencePropertyIDs = ["summary"]
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(e), to: snapshot()))
        e.properties[0].evidencePropertyIDs = ["missing"]
        XCTAssertThrowsError(try LibraryEnrichmentImport.apply(data: data(e), to: snapshot()))
    }
    func testFractionalExchangeDatesDecodeWithoutLosingPrecision() throws {
        let encoded = try data(enrichment())
        let raw = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "1970-01-01T00:03:20Z", with: "1970-01-01T00:03:20.125Z")
        let result = try LibraryEnrichmentImport.apply(data: Data(raw.utf8), to: snapshot())
        XCTAssertEqual(try XCTUnwrap(result.enrichment?.runs.first).createdAt.timeIntervalSince1970, 200.125, accuracy: 0.0001)
        XCTAssertNil(LibraryEnrichmentImport.date("2026-12-01T12:00:00"))
    }
}
