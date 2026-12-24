import Foundation
import CoreLocation
import Darwin

/// Reverse-geocoded regional context, kept separately from the immutable embedded GPS.
/// It deliberately has no street, building, POI or inferred activity fields.
struct CatalogPlace: Codable, Hashable, Sendable {
    let cellID: String
    let country: String?
    let administrativeArea: String?
    let locality: String?
    let subAdministrativeArea: String?
    let provider: String
    let resolvedAt: Date
    let precision: String
    let approximationMeters: Double
    var displayName: String {
        var seen = Set<String>()
        return [country, administrativeArea, locality, subAdministrativeArea]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " · ")
    }
}

struct CatalogPlaceStats: Codable, Sendable {
    let imagesWithGPS: Int
    let imagesWithPlace: Int
    let cachedRegions: Int
    let pendingRegions: Int
}

struct CatalogPlaceCell: Sendable {
    let id: String
    let latitude: Double
    let longitude: Double
    let versions: [String]
}

extension CatalogDatabase {
    /// Feature-owned additive tables preserve compatibility with a running v2 indexer.
    func createPlaceTables() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS catalog_place_cache (
                cell_id TEXT PRIMARY KEY, payload TEXT, status TEXT NOT NULL,
                attempted_at REAL NOT NULL, retry_after REAL, error TEXT,
                schema_version INTEGER NOT NULL DEFAULT 1
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS catalog_place_bindings (
                version_id TEXT PRIMARY KEY REFERENCES versions(id),
                cell_id TEXT NOT NULL REFERENCES catalog_place_cache(cell_id),
                latitude REAL NOT NULL, longitude REAL NOT NULL
            )
            """)
        try execute("CREATE INDEX IF NOT EXISTS catalog_places_cell ON catalog_place_bindings(cell_id)")
    }

    static func placeCellID(latitude: Double, longitude: Double) -> String? {
        guard latitude.isFinite, longitude.isFinite, (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        // Stable integer cells, including negative coordinates. At the equator the
        // corner-to-corner distance is approximately 3.15 km. Labels are regional.
        return "region-v1-\(Int(floor((latitude + 90) * 50)))-\(Int(floor((longitude + 180) * 50)))"
    }

    func placeCells() throws -> [CatalogPlaceCell] {
        let rows = try query("""
            SELECT v.id,v.latitude,v.longitude FROM versions v JOIN items i ON i.version_id=v.id
            JOIN sources s ON s.id=i.source_id WHERE i.kind='image' AND i.present=1 AND s.enabled=1
              AND v.latitude IS NOT NULL AND v.longitude IS NOT NULL ORDER BY v.id
            """) { ($0.string(0), $0.double(1)!, $0.double(2)!) }
        var groups = [String: [(String, Double, Double)]]()
        for row in rows {
            guard let id = Self.placeCellID(latitude: row.1, longitude: row.2) else { continue }
            groups[id, default: []].append(row)
        }
        return groups.map { id, rows in
            // Query an actual observed point, not a synthetic centre that may lie
            // across a border. All reused results explicitly remain approximate.
            CatalogPlaceCell(id: id, latitude: rows[0].1, longitude: rows[0].2, versions: rows.map(\.0))
        }.sorted { $0.versions.count == $1.versions.count ? $0.id < $1.id : $0.versions.count > $1.versions.count }
    }

    func pendingPlaceCells(now: Date = Date()) throws -> [CatalogPlaceCell] {
        try createPlaceTables()
        let done = Set(try query("SELECT cell_id FROM catalog_place_cache WHERE status='resolved' OR retry_after>?", [.real(now.timeIntervalSince1970)]) { $0.string(0) })
        return try placeCells().filter { !done.contains($0.id) }
    }

    func cachePlace(_ place: CatalogPlace, cell: CatalogPlaceCell) throws {
        guard place.cellID == cell.id, !place.displayName.isEmpty,
              place.provider == "Apple CLGeocoder", place.precision == "regional_approximate_grid_0.02deg",
              place.approximationMeters.isFinite, place.approximationMeters >= 3150 else {
            throw LibraryDataError(message: "地点结果缺少来源或精度声明。")
        }
        try createPlaceTables()
        let encoded = String(decoding: try JSONEncoder().encode(place), as: UTF8.self)
        try execute("""
            INSERT INTO catalog_place_cache(cell_id,payload,status,attempted_at,retry_after,error)
            VALUES(?,?,'resolved',?,NULL,NULL) ON CONFLICT(cell_id) DO UPDATE SET
            payload=excluded.payload,status='resolved',attempted_at=excluded.attempted_at,retry_after=NULL,error=NULL
            """, [.text(cell.id), .text(encoded), .real(place.resolvedAt.timeIntervalSince1970)])
        try bindCachedPlaces()
    }

    func recordPlaceFailure(cellID: String, message: String, now: Date = Date()) throws {
        try createPlaceTables()
        try execute("""
            INSERT INTO catalog_place_cache(cell_id,status,attempted_at,retry_after,error)
            VALUES(?,'unavailable',?,?,?) ON CONFLICT(cell_id) DO UPDATE SET
            attempted_at=excluded.attempted_at,retry_after=excluded.retry_after,error=excluded.error
            WHERE catalog_place_cache.status!='resolved'
            """, [.text(cellID),.real(now.timeIntervalSince1970),.real(now.addingTimeInterval(3600).timeIntervalSince1970),.text(String(message.prefix(400)))])
    }

    /// Newly indexed files reuse already resolved cells without another network request.
    @discardableResult
    func bindCachedPlaces() throws -> Int {
        try createPlaceTables()
        let cells = Set(try query("SELECT cell_id FROM catalog_place_cache WHERE status='resolved'") { $0.string(0) })
        let rows = try query("""
            SELECT v.id,v.latitude,v.longitude FROM versions v JOIN items i ON i.version_id=v.id
            JOIN sources s ON s.id=i.source_id WHERE i.kind='image' AND i.present=1 AND s.enabled=1
              AND v.latitude IS NOT NULL AND v.longitude IS NOT NULL
            """) { ($0.string(0),$0.double(1)!,$0.double(2)!) }
        return try transaction {
            var bound = 0
            for (version, latitude, longitude) in rows {
                guard let cell = Self.placeCellID(latitude: latitude, longitude: longitude), cells.contains(cell) else { continue }
                try execute("""
                    INSERT INTO catalog_place_bindings(version_id,cell_id,latitude,longitude) VALUES(?,?,?,?)
                    ON CONFLICT(version_id) DO UPDATE SET cell_id=excluded.cell_id,latitude=excluded.latitude,longitude=excluded.longitude
                    WHERE cell_id!=excluded.cell_id OR latitude!=excluded.latitude OR longitude!=excluded.longitude
                    """, [.text(version),.text(cell),.real(latitude),.real(longitude)])
                bound += 1
            }
            return bound
        }
    }

    func place(forVersionID versionID: String) throws -> CatalogPlace? {
        try createPlaceTables()
        // The coordinates must still match the version. This is never a substitute
        // for missing GPS or a location copied from another asset by similarity.
        return try query("""
            SELECT c.payload FROM catalog_place_bindings b JOIN catalog_place_cache c ON c.cell_id=b.cell_id
            JOIN versions v ON v.id=b.version_id JOIN items i ON i.version_id=v.id JOIN sources s ON s.id=i.source_id
            WHERE b.version_id=? AND i.present=1 AND s.enabled=1 AND c.status='resolved'
              AND v.latitude=b.latitude AND v.longitude=b.longitude
            """, [.text(versionID)]) { try JSONDecoder().decode(CatalogPlace.self, from: Data($0.string(0).utf8)) }.first
    }

    func placeStats() throws -> CatalogPlaceStats {
        try createPlaceTables()
        let cells = try placeCells()
        let resolved = Set(try query("SELECT cell_id FROM catalog_place_cache WHERE status='resolved'") { $0.string(0) })
        let linked = try query("""
            SELECT count(*) FROM catalog_place_bindings b JOIN catalog_place_cache c ON c.cell_id=b.cell_id
            JOIN versions v ON v.id=b.version_id JOIN items i ON i.version_id=v.id JOIN sources s ON s.id=i.source_id
            WHERE i.kind='image' AND i.present=1 AND s.enabled=1 AND c.status='resolved'
              AND v.latitude=b.latitude AND v.longitude=b.longitude
            """) { Int($0.integer(0)) }.first ?? 0
        return CatalogPlaceStats(imagesWithGPS: cells.reduce(0) { $0 + $1.versions.count },
            imagesWithPlace: linked,
            cachedRegions: resolved.count, pendingRegions: cells.filter { !resolved.contains($0.id) }.count)
    }
}

@MainActor
enum CatalogPlaceResolver {
    static func resolve(_ cell: CatalogPlaceCell) async throws -> CatalogPlace {
        let geocoder = CLGeocoder()
        let places = try await geocoder.reverseGeocodeLocation(CLLocation(latitude: cell.latitude, longitude: cell.longitude), preferredLocale: Locale(identifier: "zh_CN"))
        guard let p = places.first else { throw LibraryDataError(message: "地图服务未返回地名。") }
        let result = CatalogPlace(cellID: cell.id, country: p.country, administrativeArea: p.administrativeArea,
            locality: p.locality, subAdministrativeArea: p.subAdministrativeArea,
            provider: "Apple CLGeocoder", resolvedAt: Date(), precision: "regional_approximate_grid_0.02deg", approximationMeters: 3150)
        guard !result.displayName.isEmpty else { throw LibraryDataError(message: "地图服务未返回可用的区域名称。") }
        return result
    }

    static func run(database: CatalogDatabase, limit: Int) async throws -> CatalogPlaceStats {
        try database.bindCachedPlaces()
        let pending = Array(try database.pendingPlaceCells().prefix(limit))
        // Respect the provider's per-app rate limit across retries and invocations.
        for cell in pending {
            let last = try database.query("SELECT max(attempted_at) FROM catalog_place_cache") { $0.double(0) }.first ?? nil
            if let last {
                let wait = max(0, 61 - Date().timeIntervalSince1970 + last)
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            }
            do { try database.cachePlace(try await resolve(cell), cell: cell) }
            catch {
                try database.recordPlaceFailure(cellID: cell.id, message: error.localizedDescription)
                // A network/rate-limit failure should stop this requested batch,
                // retain partial results and back off instead of retrying every cell.
                break
            }
            let stats = try database.placeStats()
            print("PLACE_PROGRESS resolved_regions=\(stats.cachedRegions) images_with_place=\(stats.imagesWithPlace)")
            fflush(stdout)
        }
        return try database.placeStats()
    }
}

enum CatalogPlacesCommand {
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.first == "--resolve-places" else { return }
        do {
            var catalog = UserDefaults.standard.string(forKey: "workbench.catalogFile").map { URL(fileURLWithPath: $0) } ?? CatalogDatabase.defaultURL
            var limit = 12
            var index = 1
            while index < args.count {
                guard index+1 < args.count else { throw LibraryDataError(message: "地点采集参数不完整。") }
                switch args[index] {
                case "--catalog": catalog = URL(fileURLWithPath: args[index+1])
                case "--limit":
                    guard let count = Int(args[index+1]), (0...100).contains(count) else { throw LibraryDataError(message: "地点请求次数须为 0–100。") }
                    limit = count
                default: throw LibraryDataError(message: "用法：--resolve-places [--limit 12] [--catalog 本机索引]")
                }
                index += 2
            }
            guard FileManager.default.fileExists(atPath: catalog.path) else {
                throw LibraryDataError(message: "请先登记素材并指定已有资料库。")
            }
            let database = try CatalogDatabase(url: catalog)
            let lease: Int32
            if limit > 0 {
                lease = Darwin.open(database.url.path + ".places.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
                guard lease >= 0 else { throw LibraryDataError(message: "无法创建地点查询任务锁。") }
                guard flock(lease, LOCK_EX | LOCK_NB) == 0 else {
                    close(lease)
                    throw LibraryDataError(message: "此资料库已有地点查询任务在运行。")
                }
            } else { lease = -1 }
            Task { @MainActor in
                do {
                    let report = try await CatalogPlaceResolver.run(database: database, limit: limit)
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
                    FileHandle.standardOutput.write(try encoder.encode(report)+Data([10]))
                    if lease >= 0 { flock(lease, LOCK_UN); close(lease) }
                    exit(EXIT_SUCCESS)
                } catch {
                    if lease >= 0 { flock(lease, LOCK_UN); close(lease) }
                    FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8)); exit(EXIT_FAILURE)
                }
            }
            RunLoop.main.run()
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8)); exit(EXIT_FAILURE)
        }
    }
}
