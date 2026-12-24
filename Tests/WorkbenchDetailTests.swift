import XCTest
@testable import XMediaHub

final class WorkbenchDetailTests: XCTestCase {
    func testOfflineAndCrossedMarkersDoNotMakeOneMillisecondClips() {
        XCTAssertFalse(WorkbenchDetailState.canMarkStart(0, end: 1000, available: false))
        XCTAssertFalse(WorkbenchDetailState.canMarkEnd(200, start: 0, duration: 1000, available: false))
        XCTAssertFalse(WorkbenchDetailState.canMarkEnd(0, start: 0, duration: 1000, available: true))
        XCTAssertFalse(WorkbenchDetailState.canMarkEnd(500, start: 700, duration: 1000, available: true))
        XCTAssertFalse(WorkbenchDetailState.canMarkStart(1000, end: 1000, available: true))
        XCTAssertFalse(WorkbenchDetailState.canMarkEnd(1200, start: 700, duration: 1000, available: true))
        XCTAssertTrue(WorkbenchDetailState.canMarkStart(100, end: 200, available: true))
        XCTAssertTrue(WorkbenchDetailState.canMarkEnd(200, start: 100, duration: 1000, available: true))
    }

    func testUnprocessedFieldsNeverBecomeSummariesOrTimelineHits() {
        func row(_ field: String, _ status: String, start: Int? = nil) -> CatalogEvidence {
            CatalogEvidence(versionID: "v", startMs: start, endMs: start.map { $0 + 200 },
                producer: "fixture", recipeVersion: "test", property: LibraryProperty(id: "e", runID: "one",
                scopeID: "scope", field: field, fieldVersion: 1, status: status, evidenceKind: "inferred",
                value: nil, text: status))
        }
        let empty = [row("summary.evidence", "not_run"), row("summary.evidence", "failed"),
                     row("visual.description", "present", start: 70)]
        XCTAssertNil(WorkbenchDetailState.summary(empty))
        XCTAssertFalse(WorkbenchDetailState.readable(row("visual.description", "unsupported", start: 30)))
        let visual = row("visual.description", "present")
        XCTAssertEqual(WorkbenchDetailState.summary(empty + [visual]), visual)
        let full = row("summary.evidence", "present")
        XCTAssertEqual(WorkbenchDetailState.summary([visual, row("summary.evidence", "uncertain"), full]), full)
    }

    func testPreviewResolvesCurrentFileOfflineSourceAndChangedVersion() throws {
        try withFixture { db, source, item in
            XCTAssertEqual(try WorkbenchDetailState.resolve(item, in: db).0, item.url)
            try Data("fixture changed".utf8).write(to: item.url)
            XCTAssertTrue(try WorkbenchDetailState.resolve(item, in: db).1.contains("不一致"))
            try FileManager.default.moveItem(at: source, to: source.appendingPathExtension("offline"))
            let response = try WorkbenchDetailState.resolve(item, in: db)
            XCTAssertNil(response.0)
            XCTAssertTrue(response.1.contains("挂载"))
        }
    }

    func testPersonEditsAreAtomicAndRejectOutdatedSelections() throws {
        try withFixture { db, _, item in
            let person = try db.ensureNamedPerson(name: "A")
            let v = item.versionID
            try db.updateAssetPeople(versionID: v, before: [], after: [person.id], newName: "")
            XCTAssertThrowsError(try db.updateAssetPeople(versionID: v, before: [], after: [], newName: "B"))
            XCTAssertThrowsError(try db.updateAssetPeople(versionID: v, before: [person.id], after: ["missing"], newName: "B"))
            XCTAssertEqual(try db.assetPeople(versionID: v).map(\.id), [person.id])
            XCTAssertEqual(try db.namedPeople().map(\.name), ["A"])
        }
    }

    func testPersonGalleryIncludesManualTagsWithoutFacesAndTracksRemoval() throws {
        try withFixture { db, source, item in
            let person = try db.ensureNamedPerson(name: "A")
            try Data("second".utf8).write(to: source.appendingPathComponent("two.jpg"))
            _ = try db.scan(sourceID: item.sourceID, relativeFolder: "")
            let rows = try db.assets(sourceID: item.sourceID, folder: "")
            for row in rows {
                try db.setAssetPerson(versionID: row.versionID, personID: person.id, isPresent: true)
            }
            let card = try XCTUnwrap(db.peopleGroups(isConfirmed: true).first)
            XCTAssertEqual(card.photoCount, 2)
            XCTAssertTrue(card.sampleFaces.isEmpty)
            let first = try XCTUnwrap(db.assetsForPerson(person.id, limit: 1).first)
            let second = try XCTUnwrap(db.assetsForPerson(person.id, after: first, limit: 1).first)
            XCTAssertNotEqual(first.id, second.id)
            XCTAssertTrue(try db.assetsForPerson(person.id, after: second).isEmpty)
            try db.setAssetPerson(versionID: first.versionID, personID: person.id, isPresent: false)
            XCTAssertEqual(try db.assetsForPerson(person.id).map(\.id), [second.id])
            try db.removeSource(id: item.sourceID)
            XCTAssertTrue(try db.assetsForPerson(person.id).isEmpty)
        }
    }

    func testExportFolderRejectsSourceDescendantsAndAliasesBeforeSaving() throws {
        try withFixture { db, source, _ in
            let root = source.deletingLastPathComponent()
            let alias = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
            XCTAssertThrowsError(try db.validatedExportDirectory(alias))
            XCTAssertThrowsError(try db.validatedExportDirectory(source.appendingPathComponent("nested")))
            XCTAssertThrowsError(try db.validatedExportDirectory(db.url.deletingLastPathComponent()))
            let output = root.appendingPathComponent("export")
            XCTAssertEqual(try db.validatedExportDirectory(output).path, output.resolvingSymlinksInPath().path)
        }
    }

    private func withFixture(_ run: (CatalogDatabase, URL, CatalogAsset) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: source.appendingPathComponent("one.jpg"))
        let db = try CatalogDatabase(url: root.appendingPathComponent("private/catalog.sqlite"))
        let id = try db.addSource(root: source).id
        _ = try db.scan(sourceID: id, relativeFolder: "")
        let item = try XCTUnwrap(db.assets(sourceID: id, folder: "").first)
        try run(db, source, item)
    }
}
