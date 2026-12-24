import Foundation
import Combine

@MainActor
final class PhotoAnalysisStore: ObservableObject {
    typealias Send = (PhotoAction, PhotoBatch) async throws -> PhotoBatchResponse
    private let send: Send
    private var monitor: Task<Void, Never>?
    private var database: CatalogDatabase?
    private var token = UUID()
    private var checkpoint: URL?
    private var published: [String: PhotoBatchResponse.Result] = [:]
    private var refresh: () async -> Void = {}
    @Published private(set) var batch: PhotoBatch?
    @Published private(set) var busy = false
    @Published private(set) var active = false
    @Published private(set) var stopping = false
    @Published private(set) var ready = false
    @Published private(set) var saved = 0
    @Published private(set) var skipped = 0
    @Published private(set) var failures: [String] = []
    @Published private(set) var issues: [String] = []
    @Published private(set) var message = ""
    @Published var showing = false
    @Published private(set) var selected: PhotoAnalysisScope?
    var canCheck: Bool { checkpoint != nil }
    var processed: Int { saved + skipped + failures.count }

    init(send: @escaping Send = PhotoWorkerConnection.send) { self.send = send }
    deinit { monitor?.cancel() }

    func bind(to db: CatalogDatabase?, refresh: @escaping () async -> Void = {}) {
        guard db !== database else { return }
        monitor?.cancel()
        token = UUID()
        showing = false
        busy = false
        active = false
        selected = nil
        database = nil
        checkpoint = nil
        clear()
        database = db
        self.refresh = refresh
        guard let db else { return }
        let file = db.url.appendingPathExtension("photo-job.json")
        checkpoint = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let pending = try JSONDecoder().decode(PhotoBatch.self, from: Data(contentsOf: file))
            guard pending.libraryID == db.libraryID, UUID(uuidString: pending.jobID) != nil,
                  (1...20).contains(pending.items.count), !pending.model.isEmpty, !pending.recipeVersion.isEmpty else {
                throw LibraryDataError(message: "批次记录不属于当前资料库。")
            }
            selected = pending.scope
            batch = pending
            active = true
            message = "正在恢复批次进度…"
            poll(immediately: true)
        } catch {
            checkpoint = nil
            issues = ["无法读取上次的照片任务。已保留任务文件，请先核对后再提交。"]
        }
    }

    func open(_ scope: PhotoAnalysisScope) {
        if !active && !busy && checkpoint != nil {
            clear()
            selected = scope
        }
        if selected == nil { selected = scope }
        showing = true
    }

    func clear() {
        guard !active && !busy, database == nil || checkpoint != nil else { return }
        ready = false
        stopping = false
        batch = nil
        issues = []
        message = ""
        saved = 0
        skipped = 0
        failures = []
        published = [:]
    }

    func check(limit: Int) async {
        guard let db = database, let scope = selected, !active, !busy, checkpoint != nil else { return }
        clear()
        let id = token
        busy = true
        message = "正在检查来源、视觉模型和任务状态…"
        defer { if token == id { busy = false } }
        do {
            var plan = try await Task.detached { try db.planPhotos(in: scope, limit: limit) }.value
            guard token == id else { return }
            batch = plan
            let response = try await send(.check, plan)
            guard token == id else { return }
            try response.validate(for: plan, action: .check)
            plan.model = response.model
            plan.recipeVersion = response.recipeVersion
            batch = plan
            issues = response.issues
            ready = response.state == .ready && issues.isEmpty
            message = ready ? "检查通过，尚未开始分析。" : "暂时无法开始分析"
        } catch {
            if token == id { issues = [error.localizedDescription]; message = "检查未完成" }
        }
    }

    func start() async {
        guard ready, !busy, !active, let db = database, let plan = batch, let checkpoint else { return }
        let id = token
        busy = true
        ready = false
        message = "正在核对所选原片…"
        do {
            try await Task.detached {
                try db.requirePhotoField()
                for item in plan.items {
                    try db.verifyPhoto(item)
                    if try db.hasPhotoDescription(versionID: item.versionID) {
                        throw LibraryDataError(message: "部分照片已有新描述，请重新检查待分析范围。")
                    }
                }
                try db.requirePhotoField()
            }.value
            guard token == id else { return }
            // Persist before sending. A lost acknowledgement must never launch another job.
            let staged = checkpoint.deletingLastPathComponent().appendingPathComponent(".photo-" + plan.jobID)
            defer { try? FileManager.default.removeItem(at: staged) }
            try JSONEncoder().encode(plan).write(to: staged, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
            try FileManager.default.moveItem(at: staged, to: checkpoint)
            active = true
            busy = false
            await request(.start)
        } catch {
            if token == id { busy = false; message = "未提交照片任务"; issues = [error.localizedDescription] }
        }
    }

    private func poll(immediately: Bool = false) {
        monitor?.cancel()
        monitor = Task { [weak self] in
            if !immediately { try? await Task.sleep(for: .seconds(4)) }
            guard !Task.isCancelled else { return }
            await self?.update(.status)
        }
    }

    func update(_ action: PhotoAction = .status) async {
        guard action == .status || action == .stop else { return }
        await request(action)
    }

    private func request(_ action: PhotoAction) async {
        guard active, !busy, let plan = batch, let db = database, let file = checkpoint else { return }
        let id = token
        busy = true
        issues = []
        defer { if token == id { busy = false } }
        do {
            let response = try await send(action, plan)
            guard token == id else { return }
            try response.validate(for: plan, action: action)
            guard published.allSatisfy({ response.results.contains($0.value) }) else {
                throw LibraryDataError(message: "任务进度出现冲突，已保留上次记录。")
            }
            if action == .stop { stopping = true }
            let previouslySaved = saved
            for result in response.results where published[result.versionID] == nil {
                let item = plan.items.first { $0.versionID == result.versionID }!
                let name = (item.relativePath as NSString).lastPathComponent
                do {
                    let outcome = try await Task.detached { try db.publishPhoto(result, batch: plan) }.value
                    guard token == id else { return }
                    switch outcome {
                    case .saved: saved += 1
                    case .alreadyDescribed: skipped += 1
                    case .failed: failures.append(name + " · " + (result.error ?? "未生成描述"))
                    }
                } catch {
                    guard token == id else { return }
                    failures.append(name + " · " + error.localizedDescription)
                }
                published[result.versionID] = result
            }
            if saved > previouslySaved { await refresh() }
            guard token == id else { return }
            issues = response.issues
            if response.state == .running {
                message = stopping ? "当前照片处理完后停止" : "正在补充画面描述"
                poll()
            } else {
                try FileManager.default.removeItem(at: file)
                active = false
                stopping = false
                switch response.state {
                case .complete: message = failures.isEmpty ? "本批已完成" : "本批有照片未完成"
                case .stopped: message = "本批已停止，已保存的描述可以搜索。"
                default: message = "任务未完成，已保留成功的描述。"
                }
            }
        } catch {
            guard token == id else { return }
            issues = [error.localizedDescription]
            message = "暂时无法确认进度，请重试查询。不会重复提交。"
        }
    }
}
