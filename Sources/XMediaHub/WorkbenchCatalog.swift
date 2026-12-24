import Foundation
import Combine
import CSQLite

@MainActor
final class WorkbenchCatalog: ObservableObject {
    @Published private(set) var db: CatalogDatabase?
    @Published private(set) var sources = [CatalogSource]()
    @Published private(set) var sample = [CatalogAsset]()
    @Published private(set) var counts: CatalogCounts?
    @Published private(set) var revision = 0
    @Published private(set) var understoodImages = 0
    @Published private(set) var busy = false
    @Published var error: String?
    @Published var status: String?
    private var generation = UUID()
    private weak var observedDatabase: CatalogDatabase?
    private var observedVersion: Int64?

    func reload() async {
        let configured = UserDefaults.standard.string(forKey: "workbench.catalogFile").map { URL(fileURLWithPath: $0) }
        let url = configured ?? CatalogDatabase.defaultURL
        await load(url, create: configured == nil && !FileManager.default.fileExists(atPath: url.path))
    }

    // Opening an existing index must never initialize an empty or missing file.
    nonisolated static func validateExistingIndex(_ url: URL) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
              sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw LibraryDataError(message: "无法打开本机资料库，请检查文件位置及访问权限。")
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, "SELECT library_id FROM workspace_catalog LIMIT 1", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0),
              UUID(uuidString: String(cString: raw)) != nil else {
            throw LibraryDataError(message: "请选择已有的 XMediaHub 素材索引，或使用「新建资料库」。")
        }
    }

    @discardableResult
    private func load(_ url: URL, create: Bool) async -> Bool {
        let token = UUID()
        generation = token
        do {
            let (database, roots, items, totals, understood, version) = try await Task.detached(priority: .userInitiated) {
                if !create { try Self.validateExistingIndex(url) }
                let db = try CatalogDatabase(url: url)
                let version = try Self.version(of: db)
                return try db.transaction(readOnly: true) {
                    (db, try db.sources(), try db.sample(limit: 1000), try db.counts(), try Self.understoodCount(in: db), version)
                }
            }.value
            guard generation == token else { return false }
            observedDatabase = database; observedVersion = version
            understoodImages = understood
            db = database; sources = roots; sample = items; counts = totals; revision += 1
            error = nil; status = nil
            return true
        } catch {
            if generation == token { self.error = error.localizedDescription }
            return false
        }
    }

    private nonisolated static func version(of database: CatalogDatabase) throws -> Int64 {
        try database.query("PRAGMA data_version") { $0.integer(0) }.first ?? 0
    }

    private nonisolated static func understoodCount(in database: CatalogDatabase) throws -> Int {
        try database.photoCoverage(in: .init()).described
    }

    /// Import notifications update catalog queries while the orbit keeps its
    /// current texture membership and admits newcomers through its own cadence.
    func refreshChanges(afterLocalChange: Bool = true) async {
        guard let database = db, !busy else { return }
        let previous = observedDatabase === database ? observedVersion : nil
        do {
            let state = try await Task.detached(priority: .utility) { () -> (Int64, CatalogCounts, [CatalogSource], Int)? in
                let version = try Self.version(of: database)
                guard afterLocalChange || previous != version else { return nil }
                return try database.transaction(readOnly: true) {
                    (version, try database.counts(), try database.sources(), try Self.understoodCount(in: database))
                }
            }.value
            guard let state, !Task.isCancelled, db === database else { return }
            understoodImages = state.3
            if afterLocalChange || observedDatabase !== database || observedVersion != state.0 {
                counts = state.1
                sources = state.2
                revision += 1
                observedDatabase = database
                observedVersion = state.0
            }
        } catch { /* The next pass recovers after a background migration. */ }
    }

    func monitorChanges() async {
        while !Task.isCancelled {
            await refreshChanges(afterLocalChange: false)
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    func switchLibrary(to url: URL, create: Bool = false) async {
        guard !busy else { return }
        busy = true; status = nil
        defer { busy = false }
        if await load(url, create: create) { UserDefaults.standard.set(url.path, forKey: "workbench.catalogFile") }
    }

    func importFolders(_ folders: [URL], registerOnly: Bool = false) async {
        guard !busy, let db else { return }
        busy = true; error = nil; status = nil
        defer { busy = false }
        do {
            let n = try await Task.detached(priority: .utility) {
                var total = 0
                for folder in folders {
                    let path = folder.standardizedFileURL.resolvingSymlinksInPath()
                    let existing = try db.sources().filter {
                        path.path.hasPrefix($0.root.path + "/") || $0.root.path == path.path
                    }.max { $0.root.path.count < $1.root.path.count }
                    let root = try existing ?? db.addSource(root: path)
                    let relative = String(path.path.dropFirst(root.root.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if !registerOnly { total += try db.scan(sourceID: root.id, relativeFolder: relative).scanned }
                }
                return total
            }.value
            await reload()
            status = registerOnly ? "已登记所选来源。" : "已检查所选目录中的 \(n) 个素材。"
        } catch {
            let failure = error.localizedDescription
            await reload(); self.error = failure
        }
    }

    func remove(_ source: CatalogSource) async {
        guard !busy, let db else { return }
        busy = true; status = nil; error = nil
        defer { busy = false }
        do {
            try await Task.detached { try db.removeSource(id: source.id) }.value
            await reload()
        } catch { self.error = error.localizedDescription }
    }

    func backup(to url: URL) async {
        guard !busy, let db else { return }
        busy = true; status = nil; error = nil
        defer { busy = false }
        do {
            try await Task.detached { try db.backup(to: url) }.value
            status = "素材索引已备份至 " + url.lastPathComponent
        } catch { self.error = error.localizedDescription }
    }

    func ensureVoicePerson(name: String) async throws -> CatalogPerson {
        guard let database = db else { throw LibraryDataError(message: "素材库尚未打开。") }
        let person = try await Task.detached(priority: .userInitiated) {
            try database.ensureNamedPerson(name: name)
        }.value
        guard db === database else { throw LibraryDataError(message: "素材库已切换，请在当前资料库重新确认人物。") }
        revision += 1
        return person
    }
}

extension CatalogDatabase {
    func validatedExportDirectory(_ url: URL) throws -> URL {
        var snapshot = LibrarySnapshot(id: libraryID, name: "素材工作台")
        snapshot.sources = try sources().map {
            LibrarySource(id: $0.id, name: $0.name, kind: "local", rootPath: $0.root.path)
        }
        let destination = url.standardizedFileURL.resolvingSymlinksInPath()
        try LibraryExportPlan.validateDestination(destination, snapshot: snapshot,
            libraryURL: self.url.deletingLastPathComponent(), requiresSharedDestination: false)
        return destination
    }
}
