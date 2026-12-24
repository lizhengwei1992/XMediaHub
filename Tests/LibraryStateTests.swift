import XCTest
@testable import XMediaHub

final class LibraryStateTests: XCTestCase {
    private var asset: MediaAsset {
        MediaAsset(id: "sample", name: "sample.mov", relative_path: "sample.mov", kind: "video", duration: 20, width: 1920, height: 1080, version: "v1")
    }
    private var evidence: Evidence {
        Evidence(id: "e1", asset_id: "sample", asset_version: "v1", start: 3, end: 8, text: "海边散步", tags: ["海边"], channel: "visual", model: "fixture")
    }

    func testStaleAndOutOfBoundsEvidenceCannotBeApplied() {
        XCTAssertTrue(evidence.isValid(for: asset))
        let changed = MediaAsset(id: "sample", name: "sample.mov", relative_path: "sample.mov", kind: "video", duration: 20, width: 1920, height: 1080, version: "v2")
        XCTAssertFalse(evidence.isValid(for: changed))
        let beyond = Evidence(id: "e2", asset_id: "sample", asset_version: "v1", start: 18, end: 30, text: "bad", tags: [], channel: "speech", model: "fixture")
        XCTAssertFalse(beyond.isValid(for: asset))
    }

    func testControlConfigurationCannotSendTokenToRemoteHost() {
        for endpoint in ["http://example.com", "https://example.com", "http://user:password@localhost:9878", "http://127.0.0.1:9878?target=remote"] {
            XCTAssertThrowsError(try HubConfig(apiURL: endpoint, token: "test-token", sourceRoot: "/Volumes/test", outputRoot: "/Volumes/output").validate())
        }
    }

    @MainActor
    func testHumanStateAndExactSelectionSurviveRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = HubConfig(apiURL: "http://127.0.0.1:1", token: "fixture-token", sourceRoot: "/Volumes/fixture-input", outputRoot: "/Volumes/fixture-output")
        try JSONEncoder().encode(configuration).write(to: directory.appendingPathComponent("config.json"))
        let store = HubStore(supportDirectory: directory)
        store.assets = [asset]
        store.evidence = [evidence]
        store.toggleFavorite(asset)
        store.saveNote(asset, text: "下次剪辑使用")
        let hit = SearchHit(id: evidence.id, evidence: evidence, asset: asset, reason: "fixture")
        store.saveSelection(hit)
        store.saveSelection(hit)
        let reopened = HubStore(supportDirectory: directory)
        XCTAssertTrue(reopened.favorites.contains(asset.id))
        XCTAssertEqual(reopened.notes[asset.id], "下次剪辑使用")
        XCTAssertEqual(reopened.savedSelections.count, 1)
        XCTAssertEqual(reopened.savedSelections.first?.start, 3)
        XCTAssertEqual(reopened.savedSelections.first?.end, 8)
        XCTAssertEqual(reopened.savedSelections.first?.assetVersion, "v1")
        XCTAssertEqual(reopened.localSearch("海边").count, 1)
        XCTAssertEqual(reopened.localSearch("下次剪辑").count, 1)
    }
}
