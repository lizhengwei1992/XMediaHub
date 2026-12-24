import Foundation
import AppKit

@MainActor
final class CreationStore: ObservableObject {
    @Published private(set) var job: CreationJob?
    @Published private(set) var connection: CreationConnection?
    @Published private(set) var error: String?
    @Published private(set) var submitting = false
    @Published private(set) var refreshing = false
    @Published private(set) var lastChecked: Date?
    @Published private(set) var finalVideoURL: URL?
    @Published private(set) var sourceVideoURL: URL?
    @Published private(set) var images: [String: NSImage] = [:]
    @Published private(set) var directedHistory: [DirectedCreationRecord]
    @Published private(set) var previousWorks: [CreationJob] = []
    @Published var directedOutputFolder: String {
        didSet { UserDefaults.standard.set(directedOutputFolder, forKey: "creation.outputFolder") }
    }
    @Published private(set) var selectedDirectedID: String? {
        didSet {
            guard oldValue != selectedDirectedID else { return }
            // Don't leave the previous job's video playing while looking up another task.
            job = nil; finalVideoURL = nil; sourceVideoURL = nil; images = [:]
            loadedJobID = nil; loadedOutputRoot = nil; loadedSourcePath = nil; loadedFinalPath = nil
            lastChecked = nil; error = nil
        }
    }
    private var showingLegacy = false
    private let archive: DirectedCreationArchive
    private var inFlight = Set<String>()
    private var loadedJobID: String?
    private var loadedOutputRoot: String?
    private var loadedSourcePath: String?
    private var loadedFinalPath: String?
    private let connectionLoader: () throws -> CreationConnection?
    private let request: (CreationConnection, String, Data?) async throws -> Data
    private let readMedia: (CreationConnection, [String], [String]) async -> ([String: Data], [String: URL])

    init(archive: DirectedCreationArchive = .standard,
         connectionLoader: @escaping () throws -> CreationConnection? = CreationConnection.load,
         request: @escaping (CreationConnection, String, Data?) async throws -> Data = { connection, action, input in
             try await CreationSSH(connection: connection, action: action, input: input).run()
         },
         mediaLoader: ((CreationConnection, [String], [String]) async -> ([String: Data], [String: URL]))? = nil) {
        self.archive = archive
        self.directedHistory = archive.load()
        self.directedOutputFolder = UserDefaults.standard.string(forKey: "creation.outputFolder") ?? ""
        self.connectionLoader = connectionLoader
        self.request = request
        let reader = CreationMediaReader()
        self.readMedia = mediaLoader ?? { connection, images, videos in
            await reader.load(connection: connection, images: images, videos: videos)
        }
    }

    var canSubmit: Bool {
        connection != nil && !submitting && !refreshing && job?.isActive != true
    }

    static func submissionData() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "template_id": "source-cartoon-english-v1", "selection_mode": "random"
        ])
    }

    func monitor() async {
        await refresh()
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            await refresh()
        }
    }

    func refresh() async {
        guard !refreshing, !submitting else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            connection = nil
            connection = try connectionLoader()
            guard let connection else { error = nil; return }
            mergeArchivedHistory()
            if connection.supportsDirectedCreation {
                if !showingLegacy && selectedDirectedID == nil { selectedDirectedID = directedHistory.first?.id }
            } else { selectedDirectedID = nil }
            let selected = selectedDirectedID
            if let selected {
                guard var record = directedHistory.first(where: { $0.id == selected }) else {
                    throw CreationError.message("未找到所选制作任务，请刷新历史列表。")
                }
                if record.state == "rejected" || record.state == "ready" {
                    error = record.message
                    return
                }
                guard inFlight.insert(selected).inserted else { return }
                defer { inFlight.remove(selected) }
                guard let bytes = try await directedLookup(record, connection) else {
                    throw CreationError.message("节点暂未登记此任务，可从历史列表核对并重试。")
                }
                try update(&record, bytes)
                try persist(record)
                guard selectedDirectedID == selected else { return }
                let previewConnection = connection.forPlayback(root: record.localOutputRoot ?? connection.localOutputRoot)
                await accept(try CreationJob.decode(bytes), connection: previewConnection)
            } else {
                let data = try await request(connection, "status", nil)
                guard selectedDirectedID == selected else { return }
                await accept(try CreationJob.decode(data), connection: connection)
            }
            error = nil; lastChecked = Date()
        } catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }

    func submit() async {
        guard canSubmit else { return }
        showingLegacy = true; selectedDirectedID = nil
        submitting = true; error = nil
        defer { submitting = false }
        do {
            // A deployment may update App Support between status polls.
            connection = nil
            connection = try connectionLoader()
            guard let connection else { throw CreationError.message("制作连接配置暂不可用，请刷新后重试。") }
            let input = try Self.submissionData()
            let data = try await request(connection, "submit", input)
            await accept(try CreationJob.decode(data), connection: connection)
            lastChecked = Date()
        } catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }

    private func mergeArchivedHistory() {
        for record in archive.load() where !inFlight.contains(record.id) {
            directedHistory.removeAll { $0.id == record.id }
            directedHistory.append(record)
        }
        directedHistory.sort { $0.createdAt > $1.createdAt }
    }

    func showDirected(_ record: DirectedCreationRecord) async {
        showingLegacy = false; selectedDirectedID = record.id
        await refresh()
    }

    private func persist(_ value: DirectedCreationRecord) throws {
        try archive.write(value)
        directedHistory.removeAll { $0.id == value.id }
        directedHistory.append(value)
        directedHistory.sort { $0.createdAt > $1.createdAt }
    }

    /// Record the intent before opening SSH. All retries use this same request and digest.
    func submitDirected(_ draft: DirectedCreationRequest) async throws -> DirectedCreationRecord {
        var intent = draft
        let prior = directedHistory.first { $0.id == draft.requestID }
        intent.outputFolder = prior?.request.outputFolder ?? directedOutputFolder.trimmingCharacters(in: .whitespaces)
        if let prior, prior.request != intent { throw CreationError.message("此制作请求已绑定另一份草稿。") }
        if let prior, prior.terminal || inFlight.contains(prior.id) { return prior }
        guard DirectedCreationRequest.validOutputFolder(intent.outputFolder) else {
            throw CreationError.message(DirectedCreationRequest.folderError)
        }
        guard UUID(uuidString: intent.requestID) != nil, !intent.libraryID.isEmpty, (1...4).contains(intent.inputs.count),
              intent.inputs.allSatisfy({ $0.startMS >= 0 && $0.endMS > $0.startMS && (500...15000).contains($0.endMS - $0.startMS) }) else {
            throw CreationError.message("请选择一至四个视频，每个选段为 0.5 至 15 秒。")
        }
        guard let node = try connectionLoader() else { throw CreationError.message("请先配置制作节点。") }
        guard node.supportsDirectedCreation else { throw CreationError.message("此制作节点尚未配置按素材制作功能。") }
        var record = prior ?? DirectedCreationRecord(request: intent, state: "reconciling", message: "正在确认制作节点。",
                                                       localOutputRoot: node.localOutputRoot, createdAt: Date())
        try persist(record)
        showingLegacy = false; selectedDirectedID = record.id
        inFlight.insert(record.id)
        defer { inFlight.remove(record.id) }
        do {
            let status = try await directedLookup(record, node)
            if let status {
                try update(&record, status)
            } else {
                let bytes = try await request(node, "submit_directed", JSONEncoder().encode(intent))
                try update(&record, bytes)
            }
        } catch {
            record.state = "reconciling"
            record.message = "制作节点暂未确认。可用同一草稿重试并核对原请求。"
            try persist(record)
            throw error
        }
        try persist(record)
        return record
    }

    private func directedLookup(_ record: DirectedCreationRecord, _ node: CreationConnection) async throws -> Data? {
        let payload = try JSONEncoder().encode(["requestID":record.id])
        let data = try await request(node, "lookup_request", payload)
        let response = try JSONSerialization.jsonObject(with: data) as? [String:Any]
        // A failed lookup must never rewrite a previously confirmed job as rejected.
        if let message = response?["error"] as? String { throw CreationError.message(message) }
        if response?["found"] as? Bool == false { return nil }
        return data
    }

    private func update(_ record: inout DirectedCreationRecord, _ bytes: Data) throws {
        let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        if let message = raw?["error"] as? String {
            record.state = raw?["code"] as? String == "busy" ? "ready" : "rejected"
            record.message = message
            return
        }
        let job = try CreationJob.decode(bytes)
        guard let id = job.id, raw?["request_id"] as? String == record.id,
              id.lowercased() == record.id.replacingOccurrences(of: "-", with: "").lowercased() else {
            throw CreationError.message("任务回执与制作请求不一致。")
        }
        record.jobID = id; record.state = job.state
        record.message = job.message ?? record.displayState
        record.finalVideoRelativePath = job.finalVideoRelativePath
    }

    func refreshDirectedHistory() async {
        mergeArchivedHistory()
        guard let node = try? connectionLoader(), node.supportsDirectedCreation else { return }
        for id in directedHistory.map(\.id) {
            guard !Task.isCancelled else { return }
            // A previous iteration may have suspended while a submission completed.
            guard var record = directedHistory.first(where: { $0.id == id }),
                  !record.terminal, record.state != "ready" else { continue }
            guard inFlight.insert(record.id).inserted else { continue }
            defer { inFlight.remove(record.id) }
            do {
                if let bytes = try await directedLookup(record, node) { try update(&record, bytes) }
                else {
                    record.state = "ready"
                    record.message = "节点目前未登记该请求，可从当前草稿重试。"
                }
                try persist(record)
            } catch { /* Keep the last confirmed state while the node is offline. */ }
        }
    }

    func monitorDirected() async {
        while !Task.isCancelled {
            await refreshDirectedHistory()
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
        }
    }

    func loadPreviousWorks() async {
        guard let node = try? connectionLoader(), node.directedRunner != nil else { return }
        do {
            let response = try await request(node, "history", nil)
            let raw = try JSONSerialization.jsonObject(with: response) as? [[String: Any]] ?? []
            previousWorks = try raw.map { try CreationJob.decode(JSONSerialization.data(withJSONObject: $0)) }
        } catch { /* Preserve locally listed works if remote history is temporarily offline. */ }
    }

    private func accept(_ next: CreationJob, connection: CreationConnection) async {
        if loadedJobID != next.id || loadedOutputRoot != connection.localOutputRoot {
            images = [:]; finalVideoURL = nil; sourceVideoURL = nil; loadedJobID = next.id
            loadedOutputRoot = connection.localOutputRoot
        }
        // Candidate previews become published source previews within the same job.
        // Never retain an older file when the status replaces/removes its path.
        if loadedSourcePath != next.source?.previewRelativePath { sourceVideoURL = nil }
        if loadedFinalPath != next.finalVideoRelativePath { finalVideoURL = nil }
        loadedSourcePath = next.source?.previewRelativePath
        loadedFinalPath = next.finalVideoRelativePath
        job = next
        let imagePaths = (next.shots ?? []).compactMap(\.imageRelativePath) + [next.source?.posterRelativePath].compactMap { $0 }
        images = images.filter { imagePaths.contains($0.key) }
        let wanted = Array(Set(imagePaths)).filter { images[$0] == nil }
        let videoPaths = [finalVideoURL == nil ? next.finalVideoRelativePath : nil,
                          sourceVideoURL == nil ? next.source?.previewRelativePath : nil].compactMap { $0 }
        let media = await readMedia(connection, wanted, Array(Set(videoPaths)))
        // A later job must never receive an earlier job's media.
        guard job?.id == next.id, loadedOutputRoot == connection.localOutputRoot else { return }
        for (relative, bytes) in media.0 { if let image = NSImage(data: bytes) { images[relative] = image } }
        if let path = next.finalVideoRelativePath, let video = media.1[path] { finalVideoURL = video }
        if let path = next.source?.previewRelativePath, let video = media.1[path] { sourceVideoURL = video }
    }
}

/// SMB reads can block inside the kernel. Return to the UI after a deadline,
/// retain at most one outstanding media read, and ignore its late result.
private final class CreationMediaReader: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    typealias Media = ([String: Data], [String: URL])
    func load(connection: CreationConnection, images: [String], videos: [String]) async -> Media {
        guard !images.isEmpty || !videos.isEmpty else { return ([:], [:]) }
        return await withCheckedContinuation { continuation in
            lock.lock()
            guard !busy else { lock.unlock(); continuation.resume(returning: ([:], [:])); return }
            busy = true; lock.unlock()
            let completion = Completion(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8) { completion.finish(([:], [:])) }
            DispatchQueue.global(qos: .utility).async {
                var imageData: [String: Data] = [:]
                for relative in images {
                    guard let url = try? connection.mediaURL(relative),
                          let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          size <= 32 * 1024 * 1024,
                          let data = try? Data(contentsOf: url) else { continue }
                    imageData[relative] = data
                }
                var videoURLs: [String: URL] = [:]
                for relative in videos {
                    guard let url = try? connection.mediaURL(relative),
                          let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { continue }
                    videoURLs[relative] = url
                }
                self.lock.lock(); self.busy = false; self.lock.unlock()
                completion.finish((imageData, videoURLs))
            }
        }
    }
    private final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Media, Never>?
        init(_ continuation: CheckedContinuation<Media, Never>) { self.continuation = continuation }
        func finish(_ value: Media) {
            lock.lock(); let target = continuation; continuation = nil; lock.unlock()
            target?.resume(returning: value)
        }
    }
}

private struct CreationSSH {
    let connection: CreationConnection
    let action: String
    let input: Data?

    func run() async throws -> Data {
        let runner: String, config: String
        if action == "submit" || action == "status" {
            runner = connection.remoteRunner
            config = connection.remoteConfig
        } else {
            guard let directedRunner = connection.directedRunner, let directedConfig = connection.directedConfig else {
                throw CreationError.message("制作节点尚未配置定向选段协议，请先绑定来源与制作节点。")
            }
            runner = directedRunner
            config = directedConfig
        }
        let worker = WorkerSSH(sshTarget: connection.sshTarget, knownHosts: connection.knownHosts,
                               expectedHostname: connection.expectedHostname, python: "python3",
                               runner: runner, config: config)
        return try await worker.run(action: action, input: input ?? Data())
    }
}
