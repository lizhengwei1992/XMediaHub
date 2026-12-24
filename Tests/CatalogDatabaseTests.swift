import XCTest
import CryptoKit
import ImageIO
@testable import XMediaHub

final class CatalogDatabaseTests: XCTestCase {
    private var sandbox: URL!
    private var source: URL!
    private var catalog: CatalogDatabase!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        sandbox = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        source = sandbox.appendingPathComponent("照片", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        catalog = try CatalogDatabase(url: sandbox.appendingPathComponent("catalog.sqlite"), cacheRoot: sandbox.appendingPathComponent("cache"))
    }

    override func tearDownWithError() throws {
        catalog = nil
        try fm.removeItem(at: sandbox)
    }

    func testScopedIndexIdentityMissingAndSourceLifecycle() throws {
        let first = try catalog.addSource(root: source)
        let otherURL = sandbox.appendingPathComponent("相机", isDirectory: true)
        try fm.createDirectory(at: otherURL, withIntermediateDirectories: true)
        let second = try catalog.addSource(root: otherURL)
        for root in [source!, otherURL] {
            for folder in ["秋天/公园","未选","秋天/公园边"] {
                let dir = root.appendingPathComponent(folder)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try Self.writeImage(to: dir.appendingPathComponent("IMG_0001.png"))
            }
        }
        let input = source.appendingPathComponent("秋天/公园/IMG_0001.png")
        XCTAssertEqual(try catalog.scan(sourceID: first.id, relativeFolder: "秋天/公园").inserted, 1)
        XCTAssertEqual(try catalog.scan(sourceID: second.id, relativeFolder: "秋天/公园").inserted, 1)
        XCTAssertEqual(try catalog.scanScopes(sourceID: first.id), ["秋天/公园"])
        XCTAssertEqual(try catalog.folders(sourceID: first.id), ["秋天"])
        XCTAssertEqual(try catalog.folders(sourceID: first.id,parent: "秋天"), ["秋天/公园"])
        let indexed = try XCTUnwrap(catalog.assets(sourceID: first.id, folder: "秋天/公园").first)
        XCTAssertTrue(indexed.matchesCurrentFile())
        XCTAssertEqual(indexed.width, 1)
        XCTAssertNotNil(indexed.thumbnailURL)
        XCTAssertNil(indexed.capturedAt)
        XCTAssertNotEqual(indexed.id, try catalog.assets(sourceID: second.id, folder: "秋天/公园").first?.id)
        XCTAssertEqual(try catalog.search("IMG 公园",kind: "image").count, 2)
        XCTAssertEqual(try catalog.search("IMG",kind: "video").count, 0)
        XCTAssertEqual(try catalog.scan(sourceID: first.id, relativeFolder: "秋天/公园").unchanged, 1)
        XCTAssertEqual(try catalog.asset(id: indexed.id)?.versionID, indexed.versionID)
        var changed = try Data(contentsOf: input)
        changed.append(1)
        try changed.write(to: input)
        XCTAssertFalse(indexed.matchesCurrentFile())
        XCTAssertEqual(try catalog.scan(sourceID: first.id, relativeFolder: "秋天/公园").updated, 1)
        XCTAssertNotEqual(try catalog.asset(id: indexed.id)?.versionID, indexed.versionID)
        XCTAssertEqual(try catalog.scan(sourceID: first.id, relativeFolder: "秋天/公园边").inserted, 1)
        try fm.removeItem(at: input)
        XCTAssertEqual(try catalog.scan(sourceID: first.id, relativeFolder: "秋天/公园").missing, 1)
        XCTAssertNil(try catalog.asset(id: indexed.id))
        XCTAssertEqual(try catalog.counts().images, 2)
        let sample = try catalog.sample()
        XCTAssertEqual(sample.count, 2)
        XCTAssertNil(try catalog.replacement(excluding: Set(sample.map(\.id))))
        XCTAssertEqual(try catalog.replacement(excluding: [sample[0].id])?.id, sample[1].id)
        try catalog.removeSource(id: first.id)
        XCTAssertEqual(try catalog.counts().images, 1)
        XCTAssertEqual(try catalog.addSource(root: source).id, first.id)
        XCTAssertEqual(try catalog.counts().images, 2)
        let backup = sandbox.appendingPathComponent("snapshot.sqlite")
        try catalog.backup(to: backup)
        let reopened = try CatalogDatabase(url: backup)
        XCTAssertEqual(reopened.libraryID, catalog.libraryID)
        XCTAssertEqual(try reopened.counts().images, 2)
        XCTAssertThrowsError(try catalog.backup(to: backup))
    }

    func testImageOnlyScanPreservesPreviouslyIndexedVideosAndScopes() throws {
        let binding = try catalog.addSource(root: source)
        let photo = source.appendingPathComponent("one.png")
        try Self.writeImage(to: photo)
        _ = try catalog.scan(sourceID: binding.id, relativeFolder: "")
        // A previously indexed video is deliberately missing from this image-only enumeration.
        let id = UUID().uuidString, version = UUID().uuidString
        try catalog.execute("INSERT INTO items(id,source_id,path,folder,filename,kind,version_id,signature,generation,present,sample_key) VALUES(?,?,?,?,?,?,?,?,?,1,1)",
            [.text(id),.text(binding.id),.text("old.mp4"),.text(""),.text("old.mp4"),.text("video"),.text(version),.text("fixture"),.text("prior")])
        try catalog.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest) VALUES(?,?,0,0,'fixture')", [.text(version),.text(id)])
        try fm.removeItem(at: photo)
        let report = try catalog.scan(sourceID: binding.id, relativeFolder: "", mediaKind: "image")
        XCTAssertEqual(report.missing,1)
        XCTAssertEqual(try catalog.counts().videos,1)
        XCTAssertEqual(try catalog.scanScopes(sourceID: binding.id),[""])
    }

    func testEscapesAndExcludedOutputs() throws {
        // Cover derived-output exclusions for the legacy camera media layout.
        let camera = sandbox.appendingPathComponent("DJ_Action6")
        let output = camera.appendingPathComponent("videocut/export")
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        try Self.writeImage(to: output.appendingPathComponent("preview.png"))
        try Self.writeImage(to: source.appendingPathComponent("private.png"))
        try fm.createSymbolicLink(at: camera.appendingPathComponent("alias"), withDestinationURL: source)
        let binding = try catalog.addSource(root: camera)
        XCTAssertThrowsError(try catalog.scan(sourceID: binding.id, relativeFolder: "../照片"))
        XCTAssertThrowsError(try catalog.scan(sourceID: binding.id, relativeFolder: "alias"))
        XCTAssertThrowsError(try catalog.scan(sourceID: binding.id, relativeFolder: "videocut/export"))
        XCTAssertEqual(try catalog.scan(sourceID: binding.id, relativeFolder: "").scanned, 0)
        XCTAssertEqual(try catalog.scanScopes(sourceID: binding.id), [""])
        XCTAssertEqual(try catalog.folders(sourceID: binding.id), [])
    }

    func testHeadTailDigestContract() throws {
        for size in [0,42,65536,65537,131072,155632] {
            let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 / 37) })
            let file = source.appendingPathComponent("sample")
            try data.write(to: file)
            let fingerprint = try CatalogFileIdentity.read(file)
            let sample = size > 131072 ? data.prefix(65536) + data.suffix(65536) : data
            XCTAssertEqual(fingerprint.digest, SHA256.hash(data: sample).map { String(format: "%02x", $0) }.joined())
        }
    }

    func testEvidenceIntervalsTypeValidationReplayAndRevision() async throws {
        _ = try await DemoMediaFactory.prepare(at: source)
        let binding = try catalog.addSource(root: source)
        _ = try catalog.scan(sourceID: binding.id, relativeFolder: "")
        let clip = try XCTUnwrap(catalog.search("", kind: "video").first)
        func evidence(_ id: String, _ start: Int, _ end: Int, _ text: String, previous: String? = nil, value: LibraryJSONValue? = nil) -> CatalogEvidence {
            CatalogEvidence(versionID: clip.versionID, startMs: start, endMs: end, producer: "test-fixture/1",
                            recipeVersion: "test-1", property: LibraryProperty(id: id, runID: "test-run", scopeID: "ms-\(start)-\(end)",
                            field: "visual.description", fieldVersion: 1, status: "present", evidenceKind: "inferred",
                            value: value ?? .string(text), text: text, supersedesID: previous))
        }
        let first = evidence("a", 10, 910, "小朋友在公园骑车")
        let overlap = evidence("b", 100, 600, "同伴也在骑车")
        let batch = [first,overlap]
        XCTAssertThrowsError(try catalog.ingestEvidence(batch, libraryID: "foreign-library"))
        let envelope = CatalogEvidenceEnvelope(format: CatalogEvidenceEnvelope.formatID, libraryID: catalog.libraryID, evidence: batch)
        let json = sandbox.appendingPathComponent("test-envelope.json")
        try JSONEncoder().encode(envelope).write(to: json)
        let result = try CatalogEvidenceCommand.run(["--import-evidence", json.path, "--catalog", catalog.url.path])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: result) as? [String: Any])?["accepted"] as? Int, 2)
        try catalog.ingestEvidence(batch, libraryID: catalog.libraryID)
        let policy = catalog.url.appendingPathExtension("policy.json")
        try Data(#"{"automatic":false,"disabled":["person.face_detection"]}"#.utf8).write(to: policy)
        let plan = try catalog.evidencePlan()
        let visual = try XCTUnwrap(plan.fields.first { $0.field == "visual.description" })
        XCTAssertEqual(visual.versionsWithIntervalRecordsOnly,1)
        XCTAssertEqual(visual.versionsWithoutRecord,1)
        XCTAssertEqual(plan.fields.first { $0.field == "person.face_detection" }?.enabled,false)
        XCTAssertFalse(plan.automatic)
        XCTAssertNoThrow(try CatalogEvidenceCommand.run(["--plan-evidence","--catalog",catalog.url.path]))
        XCTAssertEqual(try catalog.evidence(asset: clip).count, 2)
        XCTAssertEqual(try catalog.evidenceHits(text: "骑车",kind: "video").map(\.startMs), [10,100])
        XCTAssertEqual(try catalog.evidenceHits(text: "小朋友").map(\.asset.id), [clip.id])
        XCTAssertTrue(try catalog.evidenceHits(text: "骑车",kind: "image").isEmpty)
        XCTAssertThrowsError(try catalog.ingestEvidence([evidence("a",10,910,"不同内容")], libraryID: catalog.libraryID))
        XCTAssertThrowsError(try catalog.ingestEvidence([evidence("good",100,300,"应回滚"),evidence("bad",500,400,"非法")], libraryID: catalog.libraryID))
        XCTAssertThrowsError(try catalog.ingestEvidence([evidence("wrong",100,300,"非法类型",value: .integer(9))], libraryID: catalog.libraryID))
        let revision = evidence("correction",10,910,"小朋友在公园推车",previous:"a")
        try catalog.ingestEvidence([revision],libraryID: catalog.libraryID)
        XCTAssertEqual(try catalog.evidence(asset: clip).map(\.id), ["correction","b"])
        XCTAssertEqual(try catalog.evidenceHits(text:"骑车").map(\.id), ["b"])
    }

    func testV1MigrationKeepsLibraryAndOneBackup() throws {
        let originalID = catalog.libraryID
        let file = catalog.url
        try catalog.execute("DROP TABLE evidence_terms")
        try catalog.execute("DROP TABLE catalog_evidence")
        try catalog.execute("PRAGMA user_version=1")
        catalog = nil
        let migrated = try CatalogDatabase(url: file)
        XCTAssertEqual(migrated.libraryID, originalID)
        XCTAssertEqual(try migrated.query("PRAGMA user_version") { $0.integer(0) }, [2])
        _ = try CatalogDatabase(url: file)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: sandbox.path).filter { $0.hasPrefix("catalog.sqlite.v1-") }.count, 1)
    }

    func testIndexedDirectoryCursorAndBoundedSphereWithLargeCatalog() throws {
        let binding = try catalog.addSource(root: source)
        try catalog.transaction {
            try catalog.execute("""
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<100000)
                INSERT INTO items(id,source_id,path,folder,filename,kind,version_id,signature,generation,present,sample_key)
                SELECT printf('%08d',i),?,printf('A/%08d.jpg',i),'A',printf('%08d.jpg',i),'image',
                       printf('v%d',i),'synthetic','fixture',1,i FROM n
                """, [.text(binding.id)])
            try catalog.execute("""
                INSERT INTO versions(id,asset_id,bytes,modified_ms,digest)
                SELECT version_id,id,1,1,'fixture' FROM items
                """)
        }
        XCTAssertEqual(try catalog.counts().images,100000)
        let first = try catalog.assets(sourceID: binding.id,folder: "A",after:nil,limit:80)
        let second = try catalog.assets(sourceID: binding.id,folder:"A",after:first.last,limit:80)
        XCTAssertEqual(first.last?.filename,"00000080.jpg")
        XCTAssertEqual(second.first?.filename,"00000081.jpg")
        let visible = try catalog.sample(limit: 99999)
        XCTAssertEqual(visible.count, 1000)
        let replacement = try catalog.replacements(excluding:Set(visible.map(\.id)),limit:10)
        XCTAssertEqual(replacement.count,10)
        XCTAssertEqual(Set(replacement.map(\.id)).count,10)
        XCTAssertTrue(Set(replacement.map(\.id)).isDisjoint(with:visible.map(\.id)))
        let plan = try catalog.query("EXPLAIN QUERY PLAN " + CatalogDatabase.selectItems +
            " WHERE i.source_id=? AND i.folder=? AND i.present=1 AND s.enabled=1 AND (i.filename COLLATE NOCASE,i.id)>(?,?) ORDER BY i.filename COLLATE NOCASE,i.id LIMIT ?",
            [.text(binding.id),.text("A"),.text("00060000.jpg"),.text("00060000"),.integer(80)]) { $0.string(3) }
        XCTAssertTrue(plan.contains { $0.contains("listing") })
        XCTAssertFalse(plan.contains { $0.contains("TEMP B-TREE") })
    }

    private static func writeImage(to file: URL) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
