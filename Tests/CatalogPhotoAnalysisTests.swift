import XCTest
@testable import XMediaHub

final class CatalogPhotoAnalysisTests: XCTestCase {
    private var directory: URL!
    private var db: CatalogDatabase!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        db = try CatalogDatabase(url: directory.appendingPathComponent("catalog.sqlite"))
        // The index must work even when neither source is mounted.
        for id in ["A", "B"] {
            try db.execute("INSERT INTO sources(id,name,root) VALUES(?,?,?)",
                           [.text(id), .text(id), .text(directory.appendingPathComponent(id).path)])
        }
    }

    override func tearDownWithError() throws {
        db = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func add(_ id: String, _ path: String, source: String = "A", kind: String = "image") throws {
        let parts = path.split(separator: "/")
        try db.execute("""
            INSERT INTO items(id,source_id,path,folder,filename,kind,version_id,signature,generation,present,sample_key)
            VALUES(?,?,?,?,?,?,?,'fixture','fixture',1,0)
            """, [.text(id), .text(source), .text(path), .text(parts.dropLast().joined(separator: "/")),
                  .text(String(parts.last!)), .text(kind), .text("v-" + id)])
        try db.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest) VALUES(?,?,1,1,'test')",
                       [.text("v-" + id), .text(id)])
    }

    @discardableResult
    private func describe(_ id: String, text: String = "湖边的树", status: String = "present",
                          field: String = "visual.description", superseding: String? = nil) throws -> String {
        let property = LibraryProperty(id: UUID().uuidString, runID: "test", scopeID: "whole", field: field,
            fieldVersion: 1, status: status, evidenceKind: "inferred",
            value: ["present", "uncertain"].contains(status) ? .string(text) : nil, text: text, supersedesID: superseding)
        let evidence = CatalogEvidence(versionID: "v-" + id, startMs: nil, endMs: nil, producer: "test",
            recipeVersion: "1", property: property)
        try db.ingestEvidence([evidence], libraryID: db.libraryID)
        return property.id
    }

    func testScopesIncludeDescendantsButNotSimilarNamesOtherSourcesOrVideos() throws {
        let folder = "旅行/50%_风景"
        try add("root", "封面.jpg")
        try add("here", folder + "/a.jpg")
        try add("child", folder + "/海边/b.jpg")
        try add("neighbor", folder + "区/c.jpg")
        try add("pattern", "旅行/5000风景/d.jpg")
        try add("other", folder + "/a.jpg", source: "B")
        try add("video", folder + "/e.mov", kind: "video")
        try describe("video")
        try describe("here")
        let scope = PhotoAnalysisScope(sourceID: "A", folder: folder)
        XCTAssertEqual(try db.photoCoverage(in: scope), .init(total: 2, described: 1))
        XCTAssertEqual(try db.pendingPhotos(in: scope, limit: 10).map(\.id), ["child"])
        XCTAssertEqual(try db.photoCoverage(in: .init(sourceID: "A")).pending, 4)
        XCTAssertEqual(try db.photoCoverage(in: .init()), .init(total: 6, described: 1))
        XCTAssertFalse(try db.hasPhotoDescription(versionID: "v-video"))
        XCTAssertThrowsError(try db.photoCoverage(in: .init(folder: folder)))
        XCTAssertThrowsError(try db.pendingPhotos(in: .init(sourceID: "A", folder: "../旅行"), limit: 1))
    }

    func testOnlyCurrentSearchableEvidenceCountsOnceAndFailuresAreRetryable() throws {
        for id in ["both", "hint", "retry", "empty", "placeholder", "notRun", "summary"] {
            try add(id, id + ".jpg")
        }
        try describe("both")
        try describe("both", text: "另一条描述")
        try describe("hint", text: "可能是湖边", status: "uncertain")
        let old = try describe("retry")
        try describe("retry", text: "提取失败", status: "failed", superseding: old)
        try describe("empty", text: " \n\t　")
        try describe("placeholder", text: "尚未运行该提取器")
        try describe("notRun", status: "not_run")
        try describe("summary", field: "summary.evidence")
        XCTAssertEqual(try db.photoCoverage(in: .init()), .init(total: 7, described: 2))
        XCTAssertTrue(try db.hasPhotoDescription(versionID: "v-hint"))
        XCTAssertFalse(try db.hasPhotoDescription(versionID: "v-retry"))
        XCTAssertEqual(try db.pendingPhotos(in: .init(), limit: 10).map(\.id),
                       ["empty", "notRun", "placeholder", "retry", "summary"])
    }

    func testRetiredSourceMissingItemAndReplacedVersionDoNotLeakCoverage() throws {
        try add("changed", "a.jpg")
        try add("missing", "b.jpg")
        try add("disabled", "c.jpg", source: "B")
        for id in ["changed", "missing", "disabled"] { try describe(id) }
        try db.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest) VALUES('new','changed',2,2,'new')")
        try db.execute("UPDATE items SET version_id='new' WHERE id='changed'")
        try db.execute("UPDATE items SET present=0 WHERE id='missing'")
        try db.removeSource(id: "B")
        XCTAssertEqual(try db.photoCoverage(in: .init()), .init(total: 1, described: 0))
        XCTAssertEqual(try db.photoCoverage(in: .init(sourceID: "B")), .init(total: 0, described: 0))
        XCTAssertEqual(try db.pendingPhotos(in: .init(), limit: 10).map(\.versionID), ["new"])
        for id in ["v-changed", "v-missing", "v-disabled", "new"] {
            XCTAssertFalse(try db.hasPhotoDescription(versionID: id))
        }
    }

    func testFirstBatchIsStableReadOnlyAndAdvancesAfterImport() throws {
        try db.transaction {
            for i in (0..<510).reversed() { try add(String(i), String(format: "%04d.jpg", i)) }
        }
        let changes = try db.query("SELECT total_changes()") { $0.integer(0) }
        XCTAssertEqual(try db.photoCoverage(in: .init()).pending, 510)
        XCTAssertEqual(try db.pendingPhotos(in: .init(), limit: 505).count, 505)
        XCTAssertTrue(try db.pendingPhotos(in: .init(), limit: -1).isEmpty)
        let first = try db.pendingPhotos(in: .init(), limit: 2)
        XCTAssertEqual(first.map(\.id), ["0", "1"])
        XCTAssertEqual(try db.pendingPhotos(in: .init(), limit: 2), first)
        XCTAssertEqual(try db.query("SELECT total_changes()") { $0.integer(0) }, changes)
        try describe("0")
        XCTAssertEqual(try db.pendingPhotos(in: .init(), limit: 2).map(\.id), ["1", "2"])
        XCTAssertEqual(try db.photoCoverage(in: .init()).pending, 509)
    }
}
