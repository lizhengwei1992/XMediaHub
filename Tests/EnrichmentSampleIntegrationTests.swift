import Foundation
import XCTest
@testable import XMediaHub

/// Opt-in: the caller supplies only text/metadata, and a new local output directory.
/// This harness never locates original media and cannot mutate an existing live catalog.
final class EnrichmentSampleIntegrationTests: XCTestCase {
    private struct Fixture: Decodable {
        let snapshot: LibrarySnapshot
        let batch: LibraryEnrichmentImport.Batch
    }
    func testRealSampleBatchInNewIsolatedLibrary() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["XMEDIAHUB_ENRICHMENT_FIXTURE"],
              let output = environment["XMEDIAHUB_ENRICHMENT_OUTPUT"] else {
            throw XCTSkip("Set private metadata fixture and a fresh local output directory to validate real samples.")
        }
        let outputURL = URL(fileURLWithPath: output, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: outputURL.path) else {
            throw LibraryDataError(message: "Integration output must be a new directory; existing libraries are never overwritten.")
        }
        let decoder = LibraryEnrichmentImport.decoder()
        let input = try Data(contentsOf: URL(fileURLWithPath: path))
        guard input.count <= 128 * 1024 * 1024 else { throw LibraryDataError(message: "Fixture too large; use multiple isolated batches.") }
        let fixture = try decoder.decode(Fixture.self, from: input)
        try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outputURL.path)
        let db = try LibraryDatabase(url: outputURL.appendingPathComponent("catalog.sqlite"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.appendingPathComponent("catalog.sqlite").path)
        try db.save(fixture.snapshot)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let batchData = try encoder.encode(fixture.batch)
        let enriched = try LibraryEnrichmentImport.apply(data: batchData, to: fixture.snapshot)
        try db.save(enriched)
        let reopened = try XCTUnwrap(LibraryDatabase(url: outputURL.appendingPathComponent("catalog.sqlite")).load())
        XCTAssertEqual(reopened, enriched)
        XCTAssertEqual(reopened.annotations, fixture.snapshot.annotations)
        XCTAssertEqual(reopened.selections, fixture.snapshot.selections)
        XCTAssertEqual(try LibraryEnrichmentImport.apply(data: batchData, to: reopened), reopened)
        let report: [String: Any] = ["schema_version": reopened.schemaVersion, "assets": reopened.assets.count,
            "runs": reopened.enrichment?.runs.count ?? 0, "scopes": reopened.enrichment?.scopes.count ?? 0,
            "properties": reopened.enrichment?.properties.count ?? 0, "relations": reopened.enrichment?.relations.count ?? 0,
            "artifacts": reopened.enrichment?.artifacts.count ?? 0, "reopened_equal": reopened == enriched,
            "idempotent_replay": true, "original_media_opened": false, "live_library_modified": false]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: outputURL.appendingPathComponent("acceptance.json"), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.appendingPathComponent("acceptance.json").path)
    }
}
