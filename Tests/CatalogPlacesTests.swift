import XCTest
@testable import XMediaHub

final class CatalogPlacesTests: XCTestCase {
    private func fixture() throws -> (URL, CatalogDatabase, String) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let db = try CatalogDatabase(url: root.appendingPathComponent("catalog.sqlite"))
        let source = try db.addSource(root: root)
        return (root, db, source.id)
    }
    private func add(_ db: CatalogDatabase, source: String, latitude: Double?, longitude: Double?) throws -> (String, String) {
        let asset = UUID().uuidString, version = UUID().uuidString
        try db.execute("""
            INSERT INTO items(id,source_id,path,folder,filename,kind,version_id,signature,generation,present,sample_key)
            VALUES(?,?,?,'',?,'image',?,'test','test',1,1)
            """, [.text(asset),.text(source),.text(asset+".jpg"),.text(asset+".jpg"),.text(version)])
        try db.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest,latitude,longitude) VALUES(?,?,1,0,'test',?,?)",
                       [.text(version),.text(asset),latitude.map(CatalogValue.real) ?? .null,longitude.map(CatalogValue.real) ?? .null])
        return (asset,version)
    }

    func testRegionalCacheReusesGPSWithoutOverwritingCoordinatesOrInventingMissingLocations() throws {
        let (root, db, source) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_,a) = try add(db, source: source, latitude: 30.181, longitude: 120.241)
        let (_,b) = try add(db, source: source, latitude: 30.185, longitude: 120.246)
        let (_,missing) = try add(db, source: source, latitude: nil, longitude: nil)
        let (_,far) = try add(db, source: source, latitude: 40.11, longitude: 115.22)
        let cells = try db.pendingPlaceCells()
        XCTAssertEqual(cells.count, 2)
        let nearby = try XCTUnwrap(cells.first { $0.versions.contains(a) })
        XCTAssertEqual(Set(nearby.versions), Set([a,b]))
        let place = CatalogPlace(cellID: nearby.id, country: "测试国家", administrativeArea: "测试省",
            locality: "测试城市", subAdministrativeArea: "测试区", provider: "Apple CLGeocoder", resolvedAt: Date(timeIntervalSince1970: 1),
            precision: "regional_approximate_grid_0.02deg", approximationMeters: 3150)
        try db.cachePlace(place, cell: nearby)
        XCTAssertEqual(try db.place(forVersionID: a), place)
        XCTAssertEqual(try db.place(forVersionID: b), place)
        XCTAssertNil(try db.place(forVersionID: missing))
        XCTAssertNil(try db.place(forVersionID: far))
        XCTAssertEqual(try db.placeStats().imagesWithPlace, 2)
        XCTAssertEqual(try db.query("SELECT latitude FROM versions WHERE id=?", [.text(a)]) { $0.double(0) }.first!, 30.181)
        XCTAssertEqual(try db.query("PRAGMA user_version") { $0.integer(0) }.first, 2)
        let (_,newcomer) = try add(db, source: source, latitude: 30.186, longitude: 120.245)
        XCTAssertEqual(try db.placeStats().imagesWithPlace, 2, "Coverage counts actual version bindings, not potential cache reuse")
        _ = try db.bindCachedPlaces()
        XCTAssertEqual(try db.place(forVersionID: newcomer)?.displayName, "测试国家 · 测试省 · 测试城市 · 测试区")
        XCTAssertEqual(try db.placeStats().cachedRegions, 1)
        XCTAssertEqual(try db.placeStats().imagesWithPlace, 3)
        try db.removeSource(id: source)
        XCTAssertNil(try db.place(forVersionID: a))
    }

    func testFailureBackoffAndInvalidCoordinates() throws {
        let (root, db, source) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try add(db, source: source, latitude: -12.123, longitude: -70.723)
        let cell = try XCTUnwrap(db.pendingPlaceCells().first)
        let now = Date()
        try db.recordPlaceFailure(cellID: cell.id, message: "Offline", now: now)
        XCTAssertTrue(try db.pendingPlaceCells(now: now).isEmpty)
        XCTAssertEqual(try db.pendingPlaceCells(now: now.addingTimeInterval(3601)).count, 1)
        XCTAssertNil(CatalogDatabase.placeCellID(latitude: .nan, longitude: 10))
        XCTAssertNil(CatalogDatabase.placeCellID(latitude: 95, longitude: 10))
        XCTAssertNil(CatalogDatabase.placeCellID(latitude: 5, longitude: 181))
        XCTAssertNotEqual(CatalogDatabase.placeCellID(latitude: -0.001, longitude: 1), CatalogDatabase.placeCellID(latitude: 0.001, longitude: 1))
    }
}
