import AppKit
import CSQLite
import XCTest
@testable import XMediaHub

final class SchemaLibraryTests: XCTestCase {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xmh-schema-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    @MainActor
    func testLibraryIdentityNotesResultsAndCollectionSurviveRestart() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("Library.xmhlibrary")
        let store = LibraryStore(libraryURL: location)
        XCTAssertNil(store.errorMessage)
        let asset = try XCTUnwrap(store.snapshot.assets.first)
        let before = store.snapshot.observations
        let alternatives = store.resultSets(for: asset, dimensionID: "description.visual")
        XCTAssertEqual(alternatives.count, 2)
        store.chooseResult(alternatives[0])
        store.saveNote("人工笔记 A", for: asset)
        store.saveNote("人工笔记 B", for: asset)
        let evidence = try XCTUnwrap(store.observations(for: asset).first { $0.resultSetID == alternatives[0].id })
        store.saveSelection(evidence)
        store.saveSelection(evidence)
        XCTAssertNil(store.errorMessage)
        let reopened = LibraryStore(libraryURL: location)
        XCTAssertEqual(reopened.snapshot.id, store.snapshot.id)
        XCTAssertEqual(reopened.snapshot.assets, store.snapshot.assets)
        XCTAssertEqual(reopened.snapshot.observations, before)
        XCTAssertEqual(reopened.snapshot.annotations.count, 2)
        XCTAssertEqual(reopened.note(for: asset), "人工笔记 B")
        XCTAssertEqual(reopened.snapshot.selections.count, 1)
        XCTAssertEqual(reopened.snapshot.collections[0].revision, 2)
        XCTAssertTrue(reopened.observations(for: asset).contains(evidence))
        XCTAssertEqual(reopened.snapshot.annotations[1].supersedesID, reopened.snapshot.annotations[0].id)
    }
    @MainActor
    func testInvalidRangeRollsBackMemoryAndDiskAndSourceOfflineKeepsKnowledge() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("Library.xmhlibrary")
        let store = LibraryStore(libraryURL: location)
        let asset = try XCTUnwrap(store.selectedAsset)
        let before = store.snapshot
        store.saveRange(asset: asset, startMS: 4000, endMS: 4000, reason: "invalid")
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.snapshot, before)
        XCTAssertEqual(LibraryStore(libraryURL: location).snapshot, before)
        store.saveRange(asset: asset, startMS: 0, endMS: 13000, reason: "past duration")
        XCTAssertEqual(store.snapshot, before)
        store.errorMessage = nil
        store.toggleSource(store.snapshot.sources[0])
        XCTAssertFalse(store.snapshot.locations.contains { $0.available })
        XCTAssertEqual(store.snapshot.observations, before.observations)
        XCTAssertEqual(store.observations(for: asset).count, 5)
        XCTAssertNil(store.mediaURL(for: asset))
        XCTAssertNil(store.errorMessage)
    }
    @MainActor
    func testVirtualSelectionsKeepOldVersionAndExportImmutableRevisionWithoutPaths() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("Library.xmhlibrary")
        var store: LibraryStore? = LibraryStore(libraryURL: location)
        let asset = try XCTUnwrap(store!.selectedAsset)
        store!.saveRange(asset: asset, startMS: 2000, endMS: 5000, reason: "人工选段")
        let collection = try XCTUnwrap(store!.snapshot.collections.first)
        let libraryID = store!.snapshot.id
        let db = try LibraryDatabase(url: location.appendingPathComponent("catalog.sqlite"))
        var next = try XCTUnwrap(db.load())
        let old = try XCTUnwrap(next.versions.first { $0.id == asset.currentVersionID })
        let newVersion = LibraryVersion(id: UUID().uuidString, assetID: asset.id, revision: 2, durationMS: 14000, width: old.width, height: old.height, byteSize: 1, fingerprint: "new-fast-stamp", fingerprintMethod: "fixture")
        next.versions.append(newVersion)
        let index = try XCTUnwrap(next.assets.firstIndex { $0.id == asset.id })
        next.assets[index].currentVersionID = newVersion.id
        try db.save(next)
        store = LibraryStore(libraryURL: location)
        let output = root.appendingPathComponent("handoff.json")
        try store!.exportCollection(to: output)
        let text = try String(contentsOf: output, encoding: .utf8)
        let archive = try JSONDecoder().decode(LibraryCollectionArchive.self, from: Data(text.utf8))
        XCTAssertEqual(archive.libraryID, libraryID)
        XCTAssertEqual(archive.collection.revision, collection.revision)
        XCTAssertEqual(archive.targets.first?.versionID, old.id)
        XCTAssertFalse(archive.versions.contains { $0.id == newVersion.id })
        XCTAssertFalse(text.contains(root.path))
        XCTAssertFalse(text.contains("rootPath"))
        XCTAssertFalse(text.contains("token"))
        XCTAssertThrowsError(try store!.exportCollection(to: location.appendingPathComponent("catalog.json")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.appendingPathComponent("catalog.json").path))
    }
    func testImmutableEvidenceAndCrossVersionTargetsCannotOverwriteDatabase() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let db = try LibraryDatabase(url: root.appendingPathComponent("catalog.sqlite"))
        let initial = LibrarySeed.make(at: root)
        try db.save(initial)
        var changed = initial
        let old = changed.observations[0]
        changed.observations[0] = .init(id: old.id, resultSetID: old.resultSetID, targetID: old.targetID, text: "silent replacement", valueJSON: "\"replacement\"")
        XCTAssertThrowsError(try db.save(changed))
        XCTAssertEqual(try db.load(), initial)
        changed = initial
        let otherTarget = try XCTUnwrap(initial.targets.first { $0.versionID != initial.targets[0].versionID })
        changed.observations.append(.init(id: UUID().uuidString, resultSetID: old.resultSetID, targetID: otherTarget.id, text: "wrong source", valueJSON: "\"wrong\""))
        XCTAssertThrowsError(try db.save(changed))
        XCTAssertEqual(try db.load(), initial)
    }
    @MainActor
    func testMissingLibraryIdentityDoesNotReseedExistingRows() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("catalog.sqlite")
        var database: LibraryDatabase? = try LibraryDatabase(url: file)
        let initial = LibrarySeed.make(at: root)
        try database!.save(initial)
        database = nil
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "DELETE FROM library_meta", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        let store = LibraryStore(libraryURL: root)
        XCTAssertNotNil(store.errorMessage)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM observations", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(Int(sqlite3_column_int(statement, 0)), initial.observations.count)
    }
    @MainActor
    func testUnknownSchemaAndCorruptLibraryAreNotReset() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let unknown = root.appendingPathComponent("Future.xmhlibrary")
        try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let path = unknown.appendingPathComponent("catalog.sqlite")
        XCTAssertEqual(sqlite3_open(path.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA user_version=99; CREATE TABLE future_data(value TEXT); INSERT INTO future_data VALUES('keep');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        let bytes = try Data(contentsOf: path)
        let refused = LibraryStore(libraryURL: unknown)
        XCTAssertNotNil(refused.errorMessage)
        XCTAssertTrue(refused.snapshot.assets.isEmpty)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        let broken = root.appendingPathComponent("Broken.xmhlibrary")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let brokenFile = broken.appendingPathComponent("catalog.sqlite")
        let garbage = Data("not a database; preserve me".utf8)
        try garbage.write(to: brokenFile)
        XCTAssertNotNil(LibraryStore(libraryURL: broken).errorMessage)
        XCTAssertEqual(try Data(contentsOf: brokenFile), garbage)
    }
    @MainActor
    func testReimportChangedFileCreatesVersionKeepsIdentityAndPinnedSelection() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let originals = root.appendingPathComponent("Originals")
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        let original = originals.appendingPathComponent("same.png")
        func writeImage(width: Int) throws {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 10, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: original)
        }
        try writeImage(width: 20)
        let library = root.appendingPathComponent("Library.xmhlibrary")
        let store = LibraryStore(libraryURL: library, seed: false)
        await store.importFiles([original])
        let first = try XCTUnwrap(store.selectedAsset)
        store.saveWhole(asset: first)
        store.saveNote("这份记录跟随素材", for: first)
        await store.importFiles([original])
        XCTAssertEqual(store.snapshot.versions.count, 1)
        try writeImage(width: 30)
        let changedBytes = try Data(contentsOf: original)
        XCTAssertNil(store.mediaURL(for: first))
        await store.importFiles([original])
        let second = try XCTUnwrap(store.selectedAsset)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(first.id, second.id)
        XCTAssertNotEqual(first.currentVersionID, second.currentVersionID)
        XCTAssertEqual(store.snapshot.assets.count, 1)
        XCTAssertEqual(store.snapshot.versions.count, 2)
        XCTAssertEqual(store.version(for: second)?.revision, 2)
        XCTAssertEqual(store.note(for: second), "这份记录跟随素材")
        XCTAssertTrue(store.observations(for: second).isEmpty)
        let selection = try XCTUnwrap(store.snapshot.selections.first)
        XCTAssertEqual(store.snapshot.targets.first { $0.id == selection.targetID }?.versionID, first.currentVersionID)
        XCTAssertEqual(try Data(contentsOf: original), changedBytes)
        let reopened = LibraryStore(libraryURL: library, seed: false)
        XCTAssertEqual(reopened.snapshot.versions, store.snapshot.versions)
        XCTAssertEqual(reopened.snapshot.selections, store.snapshot.selections)
    }
    func testSourcePathTraversalRejectedAndNoPartialCommit() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let db = try LibraryDatabase(url: root.appendingPathComponent("catalog.sqlite"))
        let good = LibrarySeed.make(at: root)
        try db.save(good)
        var bad = good
        bad.locations[0].relativePath = "../escape.mov"
        XCTAssertThrowsError(try db.save(bad))
        XCTAssertEqual(try db.load(), good)
    }
}
