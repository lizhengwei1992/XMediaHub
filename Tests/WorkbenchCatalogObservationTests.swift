import Foundation
import XCTest
@testable import XMediaHub

final class WorkbenchCatalogObservationTests: XCTestCase {
    /// A background scanner writes through another SQLite connection. Its changes
    /// must update counts and browser revisions without rebuilding the orbit pool.
    @MainActor
    func testBackgroundIndexGrowthKeepsVisibleSampleAndSwitchesLibraries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let photos = root.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "workbench.catalogFile")
        defer {
            if let original { defaults.set(original, forKey: "workbench.catalogFile") }
            else { defaults.removeObject(forKey: "workbench.catalogFile") }
            try? FileManager.default.removeItem(at: root)
        }
        let database = try CatalogDatabase(url: root.appendingPathComponent("catalog.sqlite"))
        let source = try database.addSource(root: photos)
        try append(1...1500, sourceID: source.id, to: database)

        let store = WorkbenchCatalog()
        await store.switchLibrary(to: database.url)
        await store.refreshChanges()
        let connection = try XCTUnwrap(store.db)
        let initial = store.sample
        XCTAssertEqual(initial.count, 1000)
        var previousRevision = store.revision

        for batch in 0..<3 {
            let start = 1501 + batch * 10
            try append(start...(start + 9), sourceID: source.id, to: database)
            await store.refreshChanges()
            XCTAssertTrue(store.db === connection)
            XCTAssertEqual(store.counts?.total, 1510 + batch * 10)
            XCTAssertEqual(store.sample, initial, "Incoming metadata must not replace the 1000 rendered materials")
            XCTAssertGreaterThan(store.revision, previousRevision)
            previousRevision = store.revision
        }

        let empty = try CatalogDatabase(url: root.appendingPathComponent("other.sqlite"))
        let otherSource = try empty.addSource(root: photos)
        await store.switchLibrary(to: empty.url)
        XCTAssertTrue(store.sample.isEmpty)
        XCTAssertEqual(store.db?.libraryID, empty.libraryID)
        XCTAssertNotEqual(store.db?.libraryID, connection.libraryID)
        try append(1...3, sourceID: otherSource.id, to: empty)
        await store.refreshChanges()
        XCTAssertEqual(store.counts?.total, 3)
        XCTAssertTrue(store.sample.isEmpty, "The active orbit admits the new records using its 100 ms cadence")
        let additions = try XCTUnwrap(store.db).replacements(excluding: [], limit: 10)
        XCTAssertEqual(additions.count, 3)
        XCTAssertTrue(additions.allSatisfy { $0.sourceID == otherSource.id })
    }

    private func append(_ range: ClosedRange<Int>, sourceID: String, to db: CatalogDatabase) throws {
        try db.transaction {
            for n in range {
                let id = sourceID + "-\(n)"
                try db.execute("""
                    INSERT INTO items(id,source_id,path,folder,filename,kind,version_id,signature,generation,present,sample_key)
                    VALUES(?,?,?,'',?,'image',?,'fixture','fixture',1,?)
                    """, [.text(id),.text(sourceID),.text("\(n).jpg"),.text("\(n).jpg"),.text("v-" + id),.integer(Int64(n))])
                try db.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest) VALUES(?,?,1,1,'fixture')",
                               [.text("v-" + id),.text(id)])
            }
        }
    }
}
