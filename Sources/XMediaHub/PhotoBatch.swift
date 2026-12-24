import Foundation

/// Only identifiers, change detectors and approved text context cross the SSH boundary.
struct PhotoBatchItem: Codable, Equatable, Sendable {
    struct Context: Codable, Equatable, Sendable {
        struct Person: Codable, Equatable, Sendable {
            let personID: String
            let name: String
            let bbox: [Double]
        }
        struct Place: Codable, Equatable, Sendable {
            let displayName: String
            let precision: String
        }
        let people: [Person]?
        let place: Place?
    }
    let assetID, versionID, sourceID, relativePath, kind: String
    let byteSize, modifiedAtMS: Int64
    let sampleDigest: String
    let context: Context?
}

struct PhotoBatch: Codable, Equatable, Sendable {
    let libraryID, jobID: String
    let sourceID, folder, title: String
    let items: [PhotoBatchItem]
    var model: String = ""
    var recipeVersion: String = ""

    var scope: PhotoAnalysisScope { .init(sourceID: sourceID, folder: folder) }

    func request(_ action: PhotoAction) throws -> Data {
        struct Request<T: Encodable>: Encodable {
            let libraryID, jobID: String
            let items: [T]?
        }
        switch action {
        case .check:
            return try JSONEncoder().encode(Request(libraryID: libraryID, jobID: jobID, items: [["sourceID": sourceID]]))
        case .start:
            return try JSONEncoder().encode(Request(libraryID: libraryID, jobID: jobID, items: items))
        case .status, .stop:
            return try JSONEncoder().encode(Request<PhotoBatchItem>(libraryID: libraryID, jobID: jobID, items: nil))
        }
    }
}

enum PhotoAction: String { case check, start, status, stop }

struct PhotoBatchResponse: Codable, Sendable {
    enum State: String, Codable { case ready, blocked, running, complete, stopped, failed }
    struct Result: Codable, Equatable, Sendable {
        let assetID, versionID: String
        let description, error: String?
    }
    let libraryID, jobID, model, recipeVersion: String
    let state: State
    let issues: [String]
    let results: [Result]

    func validate(for batch: PhotoBatch, action: PhotoAction) throws {
        let invalid = LibraryDataError(message: "算力节点返回的批次或结果与请求不符，未导入。")
        guard libraryID == batch.libraryID, jobID == batch.jobID, !model.isEmpty, !recipeVersion.isEmpty,
              model.utf8.count <= 128, recipeVersion.utf8.count <= 128,
              results.count <= batch.items.count, Set(results.map(\.versionID)).count == results.count,
              state != .complete || results.count == batch.items.count,
              issues.count <= 32, issues.allSatisfy({ $0.utf8.count <= 1024 }) else { throw invalid }
        if action == .check {
            guard [.ready, .blocked, .failed].contains(state), results.isEmpty else { throw invalid }
        } else {
            guard state != .ready, model == batch.model, recipeVersion == batch.recipeVersion else { throw invalid }
        }
        for row in results {
            guard batch.items.contains(where: { $0.versionID == row.versionID && $0.assetID == row.assetID }),
                  (row.description == nil) != (row.error == nil),
                  let text = row.description ?? row.error, !text.contains("\0"), text.utf8.count <= 2048,
                  !["", "尚未运行该提取器", "尚未生成内容摘要"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw invalid }
        }
    }
}

/// The mapping to a verified read-only NAS mount belongs to the worker, never to the request.
struct PhotoWorkerConnection: Decodable {
    let libraryID, sshTarget, knownHosts, expectedHostname, python, runner, config: String
    static let url = EnrichmentSettings.configURL.deletingLastPathComponent().appendingPathComponent("photo-analysis.json")

    static func send(_ action: PhotoAction, batch: PhotoBatch) async throws -> PhotoBatchResponse {
        guard let node = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)), node.libraryID == batch.libraryID else {
            throw LibraryDataError(message: "当前资料库未连接照片分析节点，请先配置本机的照片分析连接。")
        }
        let worker = WorkerSSH(sshTarget: node.sshTarget, knownHosts: node.knownHosts, expectedHostname: node.expectedHostname,
                               python: node.python, runner: node.runner, config: node.config)
        let data = try await worker.run(action: action.rawValue, input: batch.request(action))
        guard let response = try? JSONDecoder().decode(PhotoBatchResponse.self, from: data) else {
            throw LibraryDataError(message: "无法读取照片分析节点的响应，请检查节点版本。")
        }
        return response
    }
}

extension CatalogDatabase {
    func requirePhotoField() throws {
        struct Policy: Decodable { let disabled: Set<String> }
        let file = url.appendingPathExtension("policy.json")
        if FileManager.default.fileExists(atPath: file.path) {
            guard let policy = try? JSONDecoder().decode(Policy.self, from: Data(contentsOf: file)) else {
                throw LibraryDataError(message: "无法读取采集偏好，请在设置中检查素材理解配置。")
            }
            guard !policy.disabled.contains("visual.description") else {
                throw LibraryDataError(message: "已关闭画面描述，请在「设置 → 素材理解 → 画面」中启用。")
            }
        }
    }

    func photoBatchItem(_ asset: CatalogAsset) throws -> PhotoBatchItem {
        // Manual face reviews only. Do not infer an identity from a cluster or a match.
        let people = try query("""
            SELECT p.id,p.name,f.bbox FROM people_faces f
            JOIN people_reviews r ON r.face_id=f.id JOIN people_entities p ON p.id=r.person_id
            WHERE f.version_id=? AND f.active=1 AND p.merged_into IS NULL
            AND NOT EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=f.id) ORDER BY f.id
            """, [.text(asset.versionID)]) { row in
                PhotoBatchItem.Context.Person(personID: row.string(0), name: row.string(1),
                    bbox: try JSONDecoder().decode([Double].self, from: Data(row.string(2).utf8)))
            }
        let region = try place(forVersionID: asset.versionID)
        let place = region.flatMap { $0.displayName.isEmpty ? nil :
            PhotoBatchItem.Context.Place(displayName: $0.displayName, precision: $0.precision) }
        return PhotoBatchItem(assetID: asset.id, versionID: asset.versionID, sourceID: asset.sourceID,
            relativePath: asset.relativePath, kind: asset.kind, byteSize: asset.byteSize, modifiedAtMS: asset.modifiedAtMS,
            sampleDigest: asset.sampleDigest, context: people.isEmpty && place == nil ? nil : .init(people: people.isEmpty ? nil : people, place: place))
    }

    func planPhotos(in scope: PhotoAnalysisScope, limit: Int) throws -> PhotoBatch {
        try requirePhotoField()
        return try transaction(readOnly: true) {
            guard let sourceID = scope.sourceID, let source = try sources().first(where: { $0.id == sourceID }),
                  (1...20).contains(limit) else { throw LibraryDataError(message: "请选择一个已登记目录及 1 至 20 张照片。") }
            let pending = try pendingPhotos(in: scope, limit: limit)
            guard !pending.isEmpty else { throw LibraryDataError(message: "当前目录没有需要补充描述的照片。") }
            return PhotoBatch(libraryID: libraryID, jobID: UUID().uuidString.lowercased(), sourceID: sourceID,
                folder: scope.folder, title: source.name + (scope.folder.isEmpty ? "" : "/" + scope.folder),
                items: try pending.map(photoBatchItem))
        }
    }

    /// Revalidate before submission and publication. Network I/O never holds a SQLite write transaction.
    func verifyPhoto(_ item: PhotoBatchItem) throws {
        guard let live = try asset(id: item.assetID), live.versionID == item.versionID,
              live.matchesCurrentFile(), try photoBatchItem(live) == item else {
            throw LibraryDataError(message: "原图、人物或地点已变化，或来源离线，请重新检查。")
        }
    }

    enum PhotoPublication { case saved, alreadyDescribed, failed }

    func publishPhoto(_ result: PhotoBatchResponse.Result, batch: PhotoBatch) throws -> PhotoPublication {
        guard batch.libraryID == libraryID, let text = result.description,
              let item = batch.items.first(where: { $0.assetID == result.assetID && $0.versionID == result.versionID }) else { return .failed }
        let evidenceID = "photo-description-" + batch.jobID + "-" + item.versionID
        if try !query("SELECT 1 FROM catalog_evidence WHERE id=? AND version_id=?", [.text(evidenceID), .text(item.versionID)], { _ in true }).isEmpty {
            return .saved
        }
        try requirePhotoField()
        try verifyPhoto(item)
        return try transaction {
            guard let live = try asset(id: item.assetID), try photoBatchItem(live) == item else {
                throw LibraryDataError(message: "资料库已更新，已放弃过时的照片描述。")
            }
            if try hasPhotoDescription(versionID: item.versionID) { return .alreadyDescribed }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let property = LibraryProperty(id: evidenceID, runID: batch.jobID, scopeID: item.versionID + ":whole",
                field: "visual.description", fieldVersion: 1, status: "present", evidenceKind: "inferred",
                value: .string(value), text: value)
            let evidence = CatalogEvidence(versionID: item.versionID, startMs: nil, endMs: nil,
                producer: batch.model, recipeVersion: batch.recipeVersion, property: property)
            try ingestEvidence([evidence], libraryID: libraryID)
            return .saved
        }
    }
}
