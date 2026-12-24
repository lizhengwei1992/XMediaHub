import XCTest
@testable import XMediaHub

final class WorkspaceSearchScopeTests: XCTestCase {
    @MainActor
    func testSourceScopeUsesCurrentVersionAndPreservesOfflineKnowledge() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xmh-scope-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var snapshot = LibrarySeed.make(at: root)
        let source = LibrarySource(id: "second-source", name: "Other media", kind: "local", rootPath: root.appendingPathComponent("other").path)
        snapshot.sources.append(source)
        let first = snapshot.assets[0]
        snapshot.locations.append(.init(id: "offline-current", versionID: first.currentVersionID, sourceID: source.id, relativePath: "first.mp4", available: false))
        let second = snapshot.assets[1]
        snapshot.locations.append(.init(id: "historical-only", versionID: second.currentVersionID, sourceID: source.id, relativePath: "old.mp4", available: true))
        let version = LibraryVersion(id: "new-version", assetID: second.id, revision: 2, durationMS: 12000, width: 640, height: 360, byteSize: 1, fingerprint: nil, fingerprintMethod: "fixture")
        snapshot.versions.append(version)
        snapshot.assets[1].currentVersionID = version.id
        try LibraryDatabase(url: root.appendingPathComponent("catalog.sqlite")).save(snapshot)
        let store = LibraryStore(libraryURL: root, seed: false)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.scopedSearchResults.count, snapshot.assets.count)
        store.searchSourceID = source.id
        XCTAssertEqual(store.scopedSearchResults.map(\.asset.id), [first.id])
        XCTAssertFalse(store.scopedSearchResults[0].segments.isEmpty, "Offline originals retain their saved understanding")
        store.searchSourceID = "removed-source"
        XCTAssertTrue(store.scopedSearchResults.isEmpty, "A missing source must not silently search every source")
        store.searchSourceID = nil
        XCTAssertEqual(store.scopedSearchResults.count, snapshot.assets.count)
        XCTAssertEqual(store.snapshot, snapshot, "Filtering never mutates library data")
    }
}
