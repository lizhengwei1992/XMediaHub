import Foundation
import MapKit
import XCTest
@testable import XMediaHub

final class WorkbenchLibraryRegressionTests: XCTestCase {
    private func fixture(count: Int = 0) throws -> (CatalogDatabase, CatalogSource) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = dir.appendingPathComponent("media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let db = try CatalogDatabase(url: dir.appendingPathComponent("library.sqlite"), cacheRoot: dir.appendingPathComponent("cache"))
        let source = try db.addSource(root: media)
        try db.transaction {
            try db.execute("INSERT INTO folders VALUES(?,'2026','','scan')", [.text(source.id)])
            for i in 0..<count {
                let file = String(format: "%04d.jpg", i)
                try db.execute("""
                    INSERT INTO items VALUES(?,?,?,'2026',?,'image',?,'sig','scan',1,?)
                    """, [.text(file),.text(source.id),.text("2026/" + file),.text(file),.text("v" + file),.integer(Int64(i))])
                try db.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest) VALUES(?,?,1,1,'test')",
                               [.text("v" + file), .text(file)])
            }
        }
        return (db, source)
    }

    func testBrowseFolderOnlyRootAndKeepLoadedPagesAcrossRefresh() throws {
        let (db, source) = try fixture(count: 530)
        let root = WorkbenchDirectory(sourceID: source.id, folder: "")
        let empty = try root.page(in: db, after: nil, count: 72)
        XCTAssertTrue(empty.rows.isEmpty)
        XCTAssertEqual(empty.folders, ["2026"])
        let folder = WorkbenchDirectory(sourceID: source.id, folder: "2026")
        let refresh = try folder.page(in: db, after: nil, count: 504)
        XCTAssertEqual(refresh.rows.count, 504)
        XCTAssertTrue(refresh.more)
        let rest = try folder.page(in: db, after: refresh.rows.last, count: 72)
        XCTAssertFalse(rest.more)
        XCTAssertEqual(Set((refresh.rows + rest.rows).map(\.id)).count, 530)
    }

    func testOpeningAnIndexDoesNotCreateOrInitializeUnrelatedFiles() throws {
        let (db, source) = try fixture()
        XCTAssertNoThrow(try WorkbenchCatalog.validateExistingIndex(db.url))
        let file = source.root.appendingPathComponent("empty.sqlite")
        XCTAssertThrowsError(try WorkbenchCatalog.validateExistingIndex(file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try Data().write(to: file)
        XCTAssertThrowsError(try WorkbenchCatalog.validateExistingIndex(file))
        XCTAssertEqual(try Data(contentsOf: file), Data())
    }

    func testOverlappingExportPathCannotRetireOriginalsOrCancelActiveScan() throws {
        let (db, source) = try fixture(count: 1)
        let overlap = source.root.appendingPathComponent("2026")
        XCTAssertThrowsError(try db.validateExportExclusion(overlap.path, source: source, target: source.root))
        XCTAssertNoThrow(try db.validateExportExclusion(overlap.path, source: source, target: source.root.appendingPathComponent("2025")))
        XCTAssertNoThrow(try db.validateExportExclusion(overlap.path + "-exports", source: source, target: source.root))
        try FileManager.default.createDirectory(at: source.root.appendingPathComponent("#recycle"), withIntermediateDirectories: true)
        try db.execute("UPDATE sources SET scan_token='existing'")
        XCTAssertThrowsError(try db.scan(sourceID: source.id, relativeFolder: "#recycle"))
        XCTAssertEqual(try db.query("SELECT scan_token FROM sources", [], { $0.string(0) }), ["existing"])
        XCTAssertEqual(try db.counts().total, 1)
    }

    @MainActor
    func testCorruptSelectionFileIsPreservedAndDuplicatesReturnFalse() async throws {
        let (db, source) = try fixture(count: 1)
        let asset = try XCTUnwrap(db.assets(sourceID: source.id, folder: "2026").first)
        let queue = WorkbenchExportQueue()
        XCTAssertFalse(queue.append(asset, from: nil, to: nil))
        XCTAssertNotNil(queue.error)
        queue.bind(to: db)
        XCTAssertTrue(queue.append(asset, from: nil, to: nil))
        XCTAssertFalse(queue.append(asset, from: nil, to: nil))
        XCTAssertNil(queue.error)
        XCTAssertEqual(queue.clips.count, 1)
        let file = db.url.deletingLastPathComponent().appendingPathComponent("exports-\(db.libraryID).json")
        let raw = Data("truncated export list".utf8)
        try raw.write(to: file)
        queue.bind(to: nil)
        queue.bind(to: db)
        XCTAssertFalse(queue.append(asset, from: nil, to: nil))
        XCTAssertTrue(queue.clips.isEmpty)
        XCTAssertNotNil(queue.error)
        XCTAssertEqual(try Data(contentsOf: file), raw)
    }

    @MainActor
    func testMapClusterAccessibilityPressReturnsMembersAndReuseClearsActivation() async throws {
        let (db, source) = try fixture(count: 2)
        let assets = try db.assets(sourceID: source.id, folder: "2026")
        let items = assets.map { asset in
            var item = asset.projection
            item.location = .init(latitude: 30, longitude: 100, sourceTag: "fixture")
            return item
        }
        let selected = expectation(description: "cluster opens the member list")
        let coordinator = MediaSpaceMapView(items: items, selectedID: nil, fitRequest: 0, satellite: false,
            onSelect: { _ in XCTFail("Expected a cluster") }, onCluster: { ids in
                XCTAssertEqual(ids, assets.map(\.id))
                selected.fulfill()
            }).makeCoordinator()
        let cluster = MKClusterAnnotation(memberAnnotations: items.reversed().map(MediaSpaceAnnotation.init))
        let view = MediaSpaceAnnotationView(annotation: cluster, reuseIdentifier: "cluster")
        coordinator.configure(view, annotation: cluster)
        XCTAssertTrue(view.accessibilityPerformPress())
        await fulfillment(of: [selected], timeout: 1)
        view.prepareForReuse()
        XCTAssertFalse(view.accessibilityPerformPress())
        withExtendedLifetime(coordinator) {}
    }
}
