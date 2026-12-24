import AppKit
import Combine
import CryptoKit
import Foundation
import UniformTypeIdentifiers

private struct CatalogResponse: Decodable { let assets: [MediaAsset] }
private struct EvidenceResponse: Decodable {
    struct Issue: Decodable { let job_id: String; let error: String }
    let items: [Evidence]
    let jobs: [AnalysisJob]
    let issues: [Issue]?
}
private struct HealthResponse: Decodable { let ok: Bool; let model: String? }
private struct MatchResponse: Decodable {
    struct Match: Decodable { let evidence_id: String; let reason: String }
    let matches: [Match]
    let method: String
    let searched_count: Int?
    let total_count: Int?
    let truncated: Bool?
}
private struct LocalSnapshot: Codable {
    var schemaVersion = 1
    var assets: [MediaAsset]
    var evidence: [Evidence]
    var jobs: [AnalysisJob]
    var favorites: Set<String>
    var notes: [String: String]
    var savedSelections: [SavedSelection]
    var sourceMountSource: String?
    var outputMountSource: String?
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class HubStore: ObservableObject {
    @Published var assets: [MediaAsset] = []
    @Published var evidence: [Evidence] = []
    @Published var jobs: [AnalysisJob] = []
    @Published var selectedID: String?
    @Published var query = ""
    @Published var searchResults: [SearchHit] = []
    @Published var isLoading = false
    @Published var isSearching = false
    @Published var statusMessage = "连接素材库"
    @Published var errorMessage: String?
    @Published var isOnline = false
    @Published private(set) var modelAvailable = false
    @Published var favorites: Set<String> = []
    @Published var notes: [String: String] = [:]
    @Published var savedSelections: [SavedSelection] = []
    @Published private(set) var config: HubConfig = .empty

    private let supportDirectory: URL
    private var snapshotURL: URL {
        let scope = config.sourceRoot + "\n" + config.outputRoot
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        return supportDirectory.appendingPathComponent("library-\(digest).json")
    }
    private let session: URLSession
    private var pollingTask: Task<Void, Never>?
    private var searchGeneration = UUID()
    private var configGeneration = UUID()
    private var sourceMountSource: String?
    private var outputMountSource: String?
    private struct VerifiedMedia { let url: URL; let version: String; let signature: MediaVersion.Signature }
    private var verifiedMedia: [String: VerifiedMedia] = [:]
    private var verifiedThumbnails: [String: URL] = [:]
    @Published private(set) var mediaValidationRevision = 0
    @Published private(set) var mediaAccessMessage: String?
    private var filesystemOperationID: UUID?
    private var filesystemGeneration: UUID?
    private var filesystemTask: Task<Void, Never>?
    private var filesystemTimeoutTask: Task<Void, Never>?
    private var pendingMediaPreparation = false
    private var pendingPlaybackRetry = false
    private var playbackContinuation: CheckedContinuation<URL?, Never>?
    private struct PreparationResult {
        var media: [String: VerifiedMedia] = [:]
        var thumbnails: [String: URL] = [:]
        var sourceIdentity: String?
        var outputIdentity: String?
        var error: String?
    }

    var selectedAsset: MediaAsset? { assets.first { $0.id == selectedID } }
    var selectedEvidence: [Evidence] { selectedAsset.map(evidenceFor) ?? [] }
    var activeJobs: [AnalysisJob] { jobs.filter(\.isActive) }
    var hasConfiguration: Bool { (try? config.validate()) != nil }

    init(supportDirectory: URL? = nil, sessionConfiguration: URLSessionConfiguration? = nil) {
        self.supportDirectory = supportDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XmediaHub", isDirectory: true)
        let setup = sessionConfiguration ?? URLSessionConfiguration.ephemeral
        setup.timeoutIntervalForRequest = 20
        setup.timeoutIntervalForResource = 180
        setup.requestCachePolicy = .reloadIgnoringLocalCacheData
        setup.httpCookieStorage = nil
        self.session = URLSession(configuration: setup, delegate: NoRedirects(), delegateQueue: nil)
        do {
            try FileManager.default.createDirectory(at: self.supportDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let environmentPath = ProcessInfo.processInfo.environment["XMEDIAHUB_CONFIG"]
            let candidates = [
                environmentPath.map { URL(fileURLWithPath: $0) },
                self.supportDirectory.appendingPathComponent("config.json"),
                URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".local/config.json"),
                Bundle.main.url(forResource: "private-config", withExtension: "json")
            ].compactMap { $0 }
            if let file = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                config = try JSONDecoder().decode(HubConfig.self, from: Data(contentsOf: file))
                try config.validate()
            }
            loadSnapshot()
            statusMessage = hasConfiguration ? (assets.isEmpty ? "准备读取 NAS 素材" : "已恢复本地记录 · 正在等待连接") : "请选择连接配置，开始使用 NAS 素材库"
        } catch {
            errorMessage = safeError(error)
            statusMessage = "连接配置需要检查"
        }
    }

    deinit { pollingTask?.cancel(); session.invalidateAndCancel() }

    func evidenceFor(_ asset: MediaAsset) -> [Evidence] {
        evidence.filter { $0.isValid(for: asset) }.sorted { $0.start == $1.start ? $0.channel < $1.channel : $0.start < $1.start }
    }

    func refresh() async {
        guard !isLoading, hasConfiguration else { return }
        isLoading = true
        let generation = configGeneration
        defer { if generation == configGeneration { isLoading = false } }
        do {
            async let health: HealthResponse? = try? await request("/health", timeout: 8)
            async let catalog: CatalogResponse = request("/catalog", timeout: 120)
            async let facts: EvidenceResponse = request("/evidence", timeout: 30)
            let (healthValue, catalogValue, evidenceValue) = try await (health, catalog, facts)
            guard generation == configGeneration else { return }
            assets = Self.uniqueAssets(catalogValue.assets)
            let currentAssets = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
            applyEvidence(evidenceValue)
            prepareMedia()
            guard generation == configGeneration else { return }
            isOnline = true
            modelAvailable = healthValue?.ok == true
            if selectedID == nil || selectedAsset == nil { selectedID = assets.first?.id }
            statusMessage = modelAvailable ? "\(assets.count) 个素材 · \(evidence.count) 条观察记录" : "素材服务在线，模型暂不可用 · 可浏览已有内容"
            errorMessage = evidenceValue.issues?.isEmpty == false ? "部分观察暂不可读取，保留本地已保存记录；请恢复 NAS 后刷新。" : nil
            persist()
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isSearching {
                // Refresh positions and versions without another model call.
                let old = searchResults
                searchResults = old.compactMap { hit in
                    guard let asset = currentAssets[hit.asset.id], hit.evidence.isValid(for: asset) else { return nil }
                    return SearchHit(id: hit.id, evidence: hit.evidence, asset: asset, reason: hit.reason)
                }
            }
            startPollingIfNeeded()
        } catch {
            guard generation == configGeneration else { return }
            isOnline = false
            modelAvailable = false
            statusMessage = assets.isEmpty ? "计算服务暂不可用" : "离线浏览 · 保留已保存的索引、观察和集合"
            errorMessage = safeError(error)
            prepareMedia()
        }
    }

    func analyzeSelected() async {
        guard let asset = selectedAsset else { return }
        let generation = configGeneration
        if jobs.contains(where: { $0.asset_id == asset.id && $0.isActive }) {
            statusMessage = "这个素材已有分析任务，可在任务列表查看进度。"
            return
        }
        do {
            let job: AnalysisJob = try await request("/jobs", body: ["asset_id": asset.id, "version": asset.version, "limit_seconds": 60], timeout: 30)
            guard generation == configGeneration else { return }
            jobs.removeAll { $0.id == job.id }
            jobs.insert(job, at: 0)
            statusMessage = asset.kind == "image" ? "已提交图片分析" : "已提交前 \(Int(min(60, asset.duration))) 秒分析 · 原件保持只读"
            errorMessage = nil
            persist()
            startPollingIfNeeded()
            await refreshEvidence()
        } catch { if generation == configGeneration { errorMessage = safeError(error) } }
    }

    func cancel(job: AnalysisJob) async {
        guard job.isActive else { return }
        let generation = configGeneration
        do {
            let updated: AnalysisJob = try await request("/jobs/\(try identifier(job.id))/cancel", body: [:], timeout: 15)
            guard generation == configGeneration else { return }
            if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = updated }
            persist()
            statusMessage = "已请求取消；任务停止后会显示最终状态。"
            await refreshEvidence()
        } catch { if generation == configGeneration { errorMessage = safeError(error) } }
    }

    func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let generation = UUID()
        searchGeneration = generation
        guard !text.isEmpty else { searchResults = []; isSearching = false; return }
        guard text.count <= 1000 else { errorMessage = "搜索内容请控制在 1000 字以内。"; return }
        let local = localSearch(text)
        searchResults = local
        guard isOnline, !evidence.isEmpty else {
            statusMessage = "本地关键词检索 · \(local.count) 个结果"
            isSearching = false
            return
        }
        isSearching = true
        statusMessage = "正在从已保存的观察中寻找相关内容…"
        defer { if searchGeneration == generation { isSearching = false } }
        do {
            let result: MatchResponse = try await request("/search", body: ["query": text], timeout: 150)
            guard searchGeneration == generation, query.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return }
            let byID = Dictionary(evidence.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let byAsset = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
            var seen = Set<String>()
            let semantic = result.matches.compactMap { item -> SearchHit? in
                guard seen.insert(item.evidence_id).inserted, let fact = byID[item.evidence_id],
                      let asset = byAsset[fact.asset_id], fact.isValid(for: asset) else { return nil }
                return SearchHit(id: fact.id, evidence: fact, asset: asset, reason: item.reason)
            }
            searchResults = semantic + currentHits(local).filter { seen.insert($0.id).inserted }
            let method = result.method == "keyword" ? "关键词检索" : "AI 语义匹配 · 基于已保存的描述与转录"
            statusMessage = result.truncated == true ? "范围：\(result.searched_count ?? 0)/\(result.total_count ?? 0) 条观察 · \(searchResults.count) 个结果 · \(method)" : "\(method) · \(searchResults.count) 个结果"
            errorMessage = nil
        } catch {
            guard searchGeneration == generation else { return }
            searchResults = currentHits(local)
            statusMessage = "AI 检索暂不可用，已显示本地关键词结果"
            errorMessage = safeError(error)
        }
    }

    private func currentHits(_ hits: [SearchHit]) -> [SearchHit] {
        let current = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        return hits.compactMap { hit in
            guard let asset = current[hit.asset.id], hit.evidence.isValid(for: asset) else { return nil }
            return SearchHit(id: hit.id, evidence: hit.evidence, asset: asset, reason: hit.reason)
        }
    }

    func localSearch(_ text: String) -> [SearchHit] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        let tokens = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        func matches(_ text: String) -> Bool { let normalized = text.lowercased(); return tokens.allSatisfy { normalized.contains($0) } }
        var results: [SearchHit] = []
        for asset in assets {
            for item in evidenceFor(asset) where matches(item.text + " " + item.tags.joined(separator: " ")) {
                results.append(SearchHit(id: item.id, evidence: item, asset: asset, reason: "描述或转录包含搜索文字"))
            }
            if matches(asset.name + " " + (notes[asset.id] ?? "")) {
                let item = Evidence(id: "metadata-" + asset.id, asset_id: asset.id, asset_version: asset.version, start: 0, end: asset.kind == "image" ? 0 : asset.duration, text: notes[asset.id].flatMap { $0.isEmpty ? nil : $0 } ?? asset.name, tags: [], channel: "metadata", model: "local")
                results.append(SearchHit(id: item.id, evidence: item, asset: asset, reason: "文件名或人工备注匹配"))
            }
        }
        return Array(results.prefix(100))
    }

    func toggleFavorite(_ asset: MediaAsset) {
        if favorites.contains(asset.id) { favorites.remove(asset.id) } else { favorites.insert(asset.id) }
        persist()
    }

    func saveNote(_ asset: MediaAsset, text: String) { notes[asset.id] = String(text.prefix(10_000)); persist() }

    func isSelectionSaved(_ hit: SearchHit) -> Bool {
        savedSelections.contains { $0.assetID == hit.asset.id && $0.assetVersion == hit.asset.version && $0.evidenceID == hit.evidence.id }
    }

    func saveSelection(_ hit: SearchHit) {
        guard !isSelectionSaved(hit), let asset = assets.first(where: { $0.id == hit.asset.id }), hit.evidence.isValid(for: asset) else { return }
        savedSelections.append(SavedSelection(id: UUID().uuidString, assetID: asset.id, assetVersion: asset.version, start: hit.evidence.start, end: hit.evidence.end, evidenceID: hit.evidence.id, text: hit.evidence.text))
        persist()
        statusMessage = "已保存片段及原始时间位置"
    }

    func removeSelection(_ selection: SavedSelection) { savedSelections.removeAll { $0.id == selection.id }; persist() }

    func configure() {
        let panel = NSOpenPanel()
        panel.title = "选择 XmediaHub 连接配置"
        panel.message = "配置只在本机保存。素材会由 Mac 与计算节点分别从 NAS 读取。"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let next = try JSONDecoder().decode(HubConfig.self, from: Data(contentsOf: file))
            try next.validate()
            let bytes = try JSONEncoder().encode(next)
            let destination = supportDirectory.appendingPathComponent("config.json")
            try bytes.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            pollingTask?.cancel(); pollingTask = nil
            configGeneration = UUID(); searchGeneration = UUID()
            config = next
            assets = []; evidence = []; jobs = []; favorites = []; notes = [:]; savedSelections = []
            selectedID = nil; searchResults = []; query = ""; isSearching = false; isLoading = false; isOnline = false; modelAvailable = false
            sourceMountSource = nil; outputMountSource = nil
            verifiedMedia = [:]; verifiedThumbnails = [:]; mediaValidationRevision += 1
            mediaAccessMessage = nil
            playbackContinuation?.resume(returning: nil); playbackContinuation = nil
            loadSnapshot()
            Task { await refresh() }
        } catch { errorMessage = safeError(error) }
    }

    func exportCollection() {
        let panel = NSSavePanel()
        panel.title = "导出集合引用"
        panel.nameFieldStringValue = "XmediaHub-collection.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let destination = url.standardizedFileURL.resolvingSymlinksInPath().path
        let source = URL(fileURLWithPath: config.sourceRoot).standardizedFileURL.resolvingSymlinksInPath().path
        guard config.sourceRoot.isEmpty || (!destination.hasPrefix(source + "/") && destination != source) else {
            errorMessage = "素材来源保持只读，请把集合导出到独立目录。"
            return
        }
        struct Export: Encodable {
            let schemaVersion: Int
            let exportedAt: Date
            let assets: [MediaAsset]
            let selections: [SavedSelection]
            let notes: [String: String]
            let originalMediaIncluded: Bool
        }
        do {
            let selectedIDs = favorites.union(savedSelections.map(\.assetID))
            let value = Export(schemaVersion: 1, exportedAt: Date(), assets: assets.filter { selectedIDs.contains($0.id) }, selections: savedSelections, notes: notes.filter { selectedIDs.contains($0.key) }, originalMediaIncluded: false)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(value).write(to: url, options: .atomic)
            statusMessage = "已导出集合引用；没有复制或修改原件。"
        } catch { errorMessage = safeError(error) }
    }

    /// Cached metadata only. Never use this method to authorize a new playback:
    /// validatedPlaybackURL performs a fresh, bounded asynchronous source check.
    func mediaURL(_ asset: MediaAsset) -> URL? {
        _ = mediaValidationRevision
        guard let verified = verifiedMedia[asset.id], verified.version == asset.version else { return nil }
        return verified.url
    }

    func thumbnailURL(_ asset: MediaAsset) -> URL? {
        _ = mediaValidationRevision
        return verifiedThumbnails[asset.id]
    }

    /// Exactly one filesystem operation may be in flight, including an OS call
    /// which cannot be cancelled. Timeout only releases the UI; it never launches
    /// a replacement operation while the original open/read is still pending.
    private func prepareMedia() {
        let source = config.sourceRoot, output = config.outputRoot
        guard !source.isEmpty, !output.isEmpty, !assets.isEmpty else { return }
        guard filesystemOperationID == nil else {
            if filesystemGeneration != configGeneration { pendingMediaPreparation = true }
            return
        }
        let operation = UUID(), generation = configGeneration, sources = assets
        let expectedSource = config.sourceMountSource ?? sourceMountSource
        let expectedOutput = config.outputMountSource ?? outputMountSource
        filesystemOperationID = operation; filesystemGeneration = generation
        verifiedMedia = [:]
        mediaAccessMessage = "正在核验 NAS 访问；素材记录与 AI 任务可继续使用。"
        let work = Task.detached(priority: .utility) { () -> PreparationResult in
            var result = PreparationResult()
            do {
                let sourceURL = URL(fileURLWithPath: source), outputURL = URL(fileURLWithPath: output)
                let sourceIdentity = try MediaPath.mountSource(of: sourceURL)
                if let expectedSource, expectedSource != sourceIdentity { throw HubError.message("NAS 素材挂载身份已改变。") }
                result.sourceIdentity = sourceIdentity
                let outputIdentity = try MediaPath.mountSource(of: outputURL)
                if let expectedOutput, expectedOutput != outputIdentity { throw HubError.message("NAS 产物挂载身份已改变。") }
                result.outputIdentity = outputIdentity
                for asset in sources {
                    if let url = try? MediaPath.validate(relativePath: asset.relative_path, root: sourceURL, expectedMountSource: sourceIdentity),
                       let inspected = try? MediaVersion.inspect(url), inspected.version == asset.version {
                        result.media[asset.id] = VerifiedMedia(url: url, version: asset.version, signature: inspected.signature)
                    }
                    if let path = asset.thumbnail_path,
                       let url = try? MediaPath.validate(relativePath: path, root: outputURL, expectedMountSource: outputIdentity) {
                        result.thumbnails[asset.id] = url
                    }
                }
                if result.media.isEmpty { result.error = "NAS 原件暂不可读或版本已改变，请检查挂载后刷新。" }
            } catch { result.error = error.localizedDescription }
            return result
        }
        filesystemTask = Task { [weak self] in
            let result = await work.value
            guard let self, self.filesystemOperationID == operation else { return }
            self.releaseFilesystemOperation()
            if self.configGeneration == generation {
                self.verifiedMedia = result.media.filter { id, value in self.assets.contains { $0.id == id && $0.version == value.version } }
                self.verifiedThumbnails = result.thumbnails
                self.sourceMountSource = self.sourceMountSource ?? result.sourceIdentity
                self.outputMountSource = self.outputMountSource ?? result.outputIdentity
                self.mediaAccessMessage = result.error
                self.mediaValidationRevision += 1
                self.persist()
            }
            self.pendingPlaybackRetry = false
            self.preparePendingConfigurationIfNeeded()
        }
        armFilesystemTimeout(operation: operation, generation: generation, isPlayback: false)
    }

    func validatedPlaybackURL(for asset: MediaAsset) async -> URL? {
        guard assets.contains(where: { $0.id == asset.id && $0.version == asset.version }), !config.sourceRoot.isEmpty else { return nil }
        guard filesystemOperationID == nil else {
            pendingPlaybackRetry = true
            mediaAccessMessage = "NAS 访问仍在等待，暂不播放；已有观察与集合仍可查看。"
            return nil
        }
        let operation = UUID(), generation = configGeneration
        let source = config.sourceRoot, expectedSource = config.sourceMountSource ?? sourceMountSource
        filesystemOperationID = operation; filesystemGeneration = generation
        // A previously checked URL is not proof that its current file is safe.
        verifiedMedia.removeValue(forKey: asset.id)
        mediaAccessMessage = "正在核验原件版本…"
        return await withCheckedContinuation { continuation in
            playbackContinuation = continuation
            let work = Task.detached(priority: .userInitiated) { () -> (VerifiedMedia?, String?) in
                do {
                    let url = try MediaPath.validate(relativePath: asset.relative_path, root: URL(fileURLWithPath: source), expectedMountSource: expectedSource)
                    let checked = try MediaVersion.inspect(url)
                    guard checked.version == asset.version else { throw HubError.message("原件内容已变化，请刷新索引后重新分析；旧时码不会应用到新版本。") }
                    return (VerifiedMedia(url: url, version: checked.version, signature: checked.signature), nil)
                } catch { return (nil, error.localizedDescription) }
            }
            filesystemTask = Task { [weak self] in
                let (verified, error) = await work.value
                guard let self, self.filesystemOperationID == operation else { return }
                let waiter = self.playbackContinuation
                self.playbackContinuation = nil
                self.releaseFilesystemOperation()
                let isCurrent = self.configGeneration == generation && self.assets.contains { $0.id == asset.id && $0.version == asset.version }
                if isCurrent, let verified {
                    self.verifiedMedia[asset.id] = verified
                    self.mediaAccessMessage = waiter == nil ? "NAS 已恢复响应，请重试播放。" : nil
                    waiter?.resume(returning: verified.url)
                } else {
                    if self.configGeneration == generation { self.mediaAccessMessage = error ?? "素材来源或版本已改变，请刷新。" }
                    waiter?.resume(returning: nil)
                }
                // Revalidate a different user selection which arrived while the
                // serial operation was pending. A timed-out attempt on its own
                // does not automatically retry forever.
                if self.pendingPlaybackRetry, isCurrent {
                    self.pendingPlaybackRetry = false
                    self.mediaValidationRevision += 1
                }
                self.preparePendingConfigurationIfNeeded()
            }
            armFilesystemTimeout(operation: operation, generation: generation, isPlayback: true)
        }
    }

    private func armFilesystemTimeout(operation: UUID, generation: UUID, isPlayback: Bool) {
        filesystemTimeoutTask?.cancel()
        filesystemTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard let self, self.filesystemOperationID == operation else { return }
            if self.configGeneration == generation {
                self.mediaAccessMessage = "NAS 读取超过 5 秒，暂不播放。可继续查找和查看集合；请检查挂载后重试。"
            }
            if isPlayback {
                self.playbackContinuation?.resume(returning: nil)
                self.playbackContinuation = nil
            }
            // Keep filesystemOperationID occupied until the OS operation really
            // completes. Cancellation cannot safely interrupt a blocked open.
        }
    }

    private func releaseFilesystemOperation() {
        filesystemOperationID = nil
        filesystemGeneration = nil
        filesystemTask = nil
        filesystemTimeoutTask?.cancel(); filesystemTimeoutTask = nil
    }

    private func preparePendingConfigurationIfNeeded() {
        guard pendingMediaPreparation else { return }
        pendingMediaPreparation = false
        prepareMedia()
    }

    private func applyEvidence(_ value: EvidenceResponse) {
        let byAsset = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        func valid(_ item: Evidence) -> Bool { byAsset[item.asset_id].map { item.isValid(for: $0) } ?? false }
        // An unreadable NAS result is not a deletion. Keep cached facts for the
        // same asset version, while immediately hiding changed-source evidence.
        let incoming = value.items.filter(valid)
        if value.issues?.isEmpty == false {
            var byID = Dictionary(evidence.filter(valid).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            incoming.forEach { byID[$0.id] = $0 }
            evidence = Array(byID.values).sorted { $0.id < $1.id }
        } else { evidence = incoming }
        jobs = value.jobs
    }

    private func refreshEvidence() async {
        let generation = configGeneration
        do {
            let value: EvidenceResponse = try await request("/evidence", timeout: 30)
            guard generation == configGeneration else { return }
            applyEvidence(value)
            isOnline = true
            if value.issues?.isEmpty == false {
                statusMessage = "部分观察暂不可读取，显示本地已保存记录"
            } else {
                statusMessage = activeJobs.isEmpty ? "\(assets.count) 个素材 · \(evidence.count) 条观察记录" : "后台分析中 · \(activeJobs.count) 个任务"
            }
            persist()
        } catch {
            guard generation == configGeneration else { return }
            isOnline = false
            errorMessage = safeError(error)
            statusMessage = "连接中断 · 任务仍由计算节点管理，请稍后刷新"
        }
    }

    private func request<T: Decodable>(_ route: String, body: [String: Any]? = nil, timeout: Double = 20) async throws -> T {
        try config.validate()
        guard let url = URL(string: config.apiURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + route) else { throw HubError.message("计算服务地址无效。") }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard data.count <= 16 * 1024 * 1024 else { throw HubError.message("服务返回的数据过大。") }
        guard let response = response as? HTTPURLResponse else { throw HubError.message("计算服务没有返回有效响应。") }
        guard (200..<300).contains(response.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = object?["error"] as? String ?? "计算服务返回 HTTP \(response.statusCode)"
            throw HubError.message(String(message.prefix(600)))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func identifier(_ text: String) throws -> String {
        guard !text.isEmpty, text.count < 150, text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }) else { throw HubError.message("任务标识无效。") }
        return text
    }

    private func startPollingIfNeeded() {
        guard pollingTask == nil, jobs.contains(where: \.isActive) else { return }
        pollingTask = Task { [weak self] in
            var failures = 0
            for _ in 0..<120 {
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { break }
                guard let self, !Task.isCancelled else { break }
                await self.refreshEvidence()
                failures = self.isOnline ? 0 : failures + 1
                if !self.jobs.contains(where: \.isActive) || failures >= 3 { break }
            }
            self?.pollingTask = nil
        }
    }

    private func loadSnapshot() {
        guard let data = try? Data(contentsOf: snapshotURL) else { return }
        do {
            let snapshot = try JSONDecoder().decode(LocalSnapshot.self, from: data)
            guard snapshot.schemaVersion == 1 else { throw HubError.message("本地记录版本尚不支持，请保留文件并升级应用。") }
            assets = Self.uniqueAssets(snapshot.assets)
            evidence = snapshot.evidence.filter { item in assets.first(where: { $0.id == item.asset_id }).map { item.isValid(for: $0) } ?? false }
            jobs = snapshot.jobs; favorites = snapshot.favorites; notes = snapshot.notes; savedSelections = snapshot.savedSelections
            sourceMountSource = snapshot.sourceMountSource; outputMountSource = snapshot.outputMountSource
            selectedID = assets.first?.id
        } catch { errorMessage = "无法恢复本地记录：\(safeError(error))" }
    }

    private func persist() {
        let snapshot = LocalSnapshot(assets: assets, evidence: evidence, jobs: jobs, favorites: favorites, notes: notes, savedSelections: savedSelections, sourceMountSource: sourceMountSource, outputMountSource: outputMountSource)
        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: snapshotURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotURL.path)
        } catch { errorMessage = "本地保存失败：\(safeError(error))" }
    }

    private static func uniqueAssets(_ assets: [MediaAsset]) -> [MediaAsset] {
        var seen = Set<String>()
        return assets.filter { asset in
            seen.insert(asset.id).inserted && !asset.id.isEmpty && !asset.version.isEmpty && asset.duration.isFinite && asset.duration >= 0 && ["video", "image", "audio"].contains(asset.kind)
        }
    }

    private func safeError(_ error: Error) -> String {
        let message = error.localizedDescription
        return config.token.isEmpty ? message : message.replacingOccurrences(of: config.token, with: "[已隐藏]")
    }
}
