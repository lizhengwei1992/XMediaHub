import Foundation
import Combine
import UniformTypeIdentifiers

struct WorkbenchClip: Identifiable, Codable, Hashable {
    var id = UUID()
    let asset: CatalogAsset
    let startMs: Int?
    let endMs: Int?
}
struct WorkbenchMatch: Codable, Identifiable {
    let id: String
    let assetID: String
    let versionID: String
    let text: String
    let field: String
    let startMs: Int?
    let endMs: Int?
}
struct WorkbenchMessage: Codable, Identifiable {
    let id: UUID
    let isUser: Bool
    let text: String
    var assets: [CatalogAsset]?
    var requestID: String?
    var matches: [WorkbenchMatch]?
    init(_ text: String, user: Bool = false, assets: [CatalogAsset]? = nil, requestID: String? = nil) {
        id = UUID(); self.text = text; isUser = user; self.assets = assets; self.requestID = requestID
    }
}
struct WorkbenchSession: Codable, Identifiable {
    var id = UUID()
    var title = "新对话"
    var updated = Date()
    var messages = [WorkbenchMessage]()
    var clips = [WorkbenchClip]()
    var creationDraft = false
    var requestID = UUID().uuidString

    mutating func addClip(_ asset: CatalogAsset, startMs: Int?, endMs: Int?) {
        guard !clips.contains(where: {
            $0.asset.versionID == asset.versionID && $0.startMs == startMs && $0.endMs == endMs
        }) else { return }
        clips.append(.init(asset: asset, startMs: startMs, endMs: endMs))
        requestID = UUID().uuidString
    }
}

@MainActor
final class WorkbenchChatStore: ObservableObject {
    @Published private(set) var sessions = [WorkbenchSession]()
    @Published private(set) var activeID: UUID?
    @Published var error: String?
    @Published private var inputs = [String:String]()
    private var draftSave: Task<Void,Never>?
    var input: String {
        get { inputs[activeID?.uuidString ?? "landing"] ?? "" }
        set {
            let key = activeID?.uuidString ?? "landing"
            inputs[key] = newValue.isEmpty ? nil : String(newValue.prefix(2000))
            draftSave?.cancel()
            if let folder, let data = try? JSONEncoder().encode(inputs) {
                draftSave = Task {
                    do {
                        try await Task.sleep(for:.milliseconds(200))
                        try data.write(to:folder.appendingPathComponent("composer.drafts"),options:.atomic)
                    } catch is CancellationError {} catch { self.error = "未能保存输入草稿。" }
                }
            }
        }
    }
    @Published private(set) var busyIDs = Set<UUID>()
    private let modelConfig: () -> WorkbenchModelConfig?
    init(modelConfig: @escaping () -> WorkbenchModelConfig? = WorkbenchModelConfig.load) {
        self.modelConfig = modelConfig
    }
    private var folder: URL?
    private var epoch = UUID()
    var active: WorkbenchSession? { sessions.first { $0.id == activeID } }
    var hasMessages: Bool { active.map { !$0.messages.isEmpty || $0.creationDraft || !$0.clips.isEmpty } ?? false }
    var busy: Bool { activeID.map(busyIDs.contains) == true }

    private static func conversationFolder(for database: URL) -> URL {
        database.deletingLastPathComponent().appendingPathComponent(database.lastPathComponent + ".conversations", isDirectory: true)
    }

    func bind(databaseURL: URL?) {
        let path = databaseURL.map(Self.conversationFolder)
        guard folder != path else { return }
        draftSave?.cancel()
        if let old = folder, let data = try? JSONEncoder().encode(inputs) {
            try? data.write(to:old.appendingPathComponent("composer.drafts"),options:.atomic)
        }
        epoch = UUID(); busyIDs.removeAll(); error = nil; sessions = []; activeID = nil
        folder = path
        guard let path else { inputs = [:]; return }
        inputs = (try? JSONDecoder().decode([String:String].self,from:Data(contentsOf:path.appendingPathComponent("composer.drafts")))) ?? [:]
        do {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
            for file in try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
                do { sessions.append(try JSONDecoder().decode(WorkbenchSession.self, from: Data(contentsOf: file))) }
                catch { self.error = "有一份会话记录无法读取，原文件保留在资料库旁。" }
            }
            sessions.sort { $0.updated > $1.updated }
        } catch { self.error = "无法打开本机对话目录。" }
    }
    func newConversation() { activeID = nil; error = nil }
    func open(_ id: UUID) { if sessions.contains(where: { $0.id == id }) { activeID = id; error = nil } }

    private func ensureSession() -> UUID {
        if let activeID { return activeID }
        let session = WorkbenchSession()
        sessions.insert(session, at: 0); activeID = session.id
        if let pending = inputs.removeValue(forKey: "landing") { input = pending }
        return session.id
    }
    @discardableResult
    private func change(_ id: UUID, _ body: (inout WorkbenchSession) -> Void) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.id == id }), let folder else { return false }
        var s = sessions[index]
        body(&s); s.updated = Date()
        do {
            try JSONEncoder().encode(s).write(to: folder.appendingPathComponent(id.uuidString + ".json"), options: .atomic)
            if index == 0 { sessions[0] = s }
            else { sessions.remove(at: index); sessions.insert(s, at: 0) }
            return true
        } catch { self.error = "保存对话失败。请检查资料库磁盘空间与权限。"; return false }
    }
    func attach(_ asset: CatalogAsset, startMs: Int? = nil, endMs: Int? = nil) {
        let id = ensureSession()
        guard !busyIDs.contains(id) else { error = "当前对话正在处理请求，完成后请重新添加片段。"; return }
        error = nil
        change(id) { s in
            s.addClip(asset, startMs: startMs, endMs: endMs)
            if s.title == "新对话" { s.title = asset.filename }
        }
    }
    func editClips(_ body: (inout [WorkbenchClip]) -> Void) {
        guard let id = activeID, !busy else { return }
        change(id) { body(&$0.clips); $0.requestID = UUID().uuidString }
    }
    func draft(_ selected: Bool) {
        guard !busy, selected || activeID != nil else { return }
        let id = ensureSession()
        change(id) { s in
            s.creationDraft = selected
            if s.title == "新对话" && selected { s.title = "儿童场景英语生成" }
        }
    }
    func send(_ raw: String, database: CatalogDatabase) async {
        let q = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        guard !q.isEmpty, folder == Self.conversationFolder(for: database.url) else { return }
        let id = ensureSession(), token = epoch
        guard !busyIDs.contains(id), let s = active else { return }
        error = nil
        guard change(id, { $0.messages.append(.init(q,user:true)); if $0.messages.count == 1 { $0.title = String(q.prefix(28)) } }) else { return }
        if input == raw { input = "" }
        busyIDs.insert(id)
        defer { if epoch == token { busyIDs.remove(id) } }
        let fallback = WorkbenchIntent.local(q)
        var intent = fallback
        var prefix = ""
        if !s.creationDraft, !(fallback.tool == .find_media && fallback.text.isEmpty && fallback.kind != nil), let config = modelConfig() {
            do {
                intent = try await WorkbenchRouter.plan(q, prior:s.messages.filter(\.isUser).map(\.text), config:config)
                if fallback.withinPrevious {
                    if intent.tool == .library_stats { intent = fallback }
                    if intent.tool == .find_media { intent.withinPrevious = true }
                }
            }
            catch { prefix = "文本模型暂不可用，已使用本地检索。\n" }
        }
        guard epoch == token else { return }
        do {
            let reply: WorkbenchMessage
            switch intent.tool {
            case .library_stats:
                let (c, photos, describedVideos) = try await Task.detached {
                    try database.transaction(readOnly: true) {
                        let count = try database.query("""
                            SELECT count(DISTINCT e.version_id) FROM catalog_evidence e
                            JOIN items i ON i.version_id=e.version_id JOIN sources s ON s.id=i.source_id
                            WHERE i.kind='video' AND i.present=1 AND s.enabled=1 AND e.field='visual.description'
                              AND e.status IN ('present','uncertain')
                              AND trim(e.text, char(9,10,11,12,13,32,160,12288)) NOT IN ('','尚未运行该提取器','尚未生成内容摘要')
                              AND NOT EXISTS(SELECT 1 FROM catalog_evidence n WHERE n.supersedes=e.id)
                            """) { Int($0.integer(0)) }.first ?? 0
                        return (try database.counts(), try database.photoCoverage(in: .init()), count)
                    }
                }.value
                var stats = "当前资料库已登记 \(c.total) 份素材，共 \(c.images) 张照片、\(c.videos) 段视频。"
                if photos.total > 0 { stats += "\n\(photos.described) 张照片已有画面描述。" }
                if c.videos > 0 {
                    stats += "\n\(describedVideos) 段视频已有画面描述。"
                    if describedVideos > 0 { stats += "视频描述可能仅覆盖部分区间。" }
                }
                reply = .init(prefix + stats)
            case .list_workflows:
                reply = .init(prefix + "在对话里可选择「儿童场景英语生成」，添加视频片段后核对并提交。声音试听与标注请前往「创空间 → 声音克隆」。")
            case .prepare_creation:
                if let n = intent.ordinal {
                    let last = s.messages.last(where: { $0.assets != nil })
                    guard let rows = last?.assets, (1...500).contains(n), rows.indices.contains(n - 1) else {
                        reply = .init(prefix + "上一次结果中没有这个序号。请从结果中手动选取视频片段。")
                        break
                    }
                    let item = rows[n-1]
                    guard item.kind == "video" else {
                        reply = .init(prefix + "第\(n)项是图片。儿童场景英语需要视频，请重新选择。")
                        break
                    }
                    let hit = last?.matches?.first { $0.versionID == item.versionID && $0.startMs != nil }
                    guard change(id, { session in
                        session.addClip(item, startMs: hit?.startMs, endMs: hit?.endMs)
                        session.creationDraft = true
                    }) else { return }
                } else if !change(id, { $0.creationDraft = true }) { return }
                reply = .init(prefix + "已打开儿童场景英语制作草稿。可继续查找素材，核对片段后点击「开始制作」。")
            case .find_media:
                let previous = s.messages.last { $0.assets != nil }
                if intent.withinPrevious && previous == nil {
                    reply = .init(prefix + "当前对话还没有可筛选的结果。请先查找素材，再用「只看」缩小范围。")
                    break
                }
                let query = intent
                let notice = prefix
                reply = try await Task.detached {
                    try Self.search(query, previous: previous, database: database, prefix: notice)
                }.value
            }
            if token == epoch { change(id) { $0.messages.append(reply) } }
        } catch { if token == epoch { change(id) { $0.messages.append(.init("读取资料库失败，可重新查询。")) } } }
    }

    // The offline router marks any nonempty term as requiring understanding.
    // Dates, explicit file paths and formats can be looked up directly in the index.
    private nonisolated static func isContentQuery(_ intent: WorkbenchIntent, term: String) -> Bool {
        guard intent.needsUnderstanding else { return false }
        return term.split(whereSeparator: \.isWhitespace).contains { token in
            if token.contains("/") { return false }
            if token.contains(where: \.isNumber), token.allSatisfy({ $0.isNumber || "-.:年月日".contains($0) }) { return false }
            let suffix = token.split(separator: ".").last.map(String.init) ?? ""
            if let type = UTType(filenameExtension: suffix), type.conforms(to: .image) || type.conforms(to: .movie) { return false }
            return true
        }
    }

    private nonisolated static func search(_ intent: WorkbenchIntent, previous: WorkbenchMessage?,
                                           database: CatalogDatabase, prefix: String) throws -> WorkbenchMessage {
        let term = intent.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let within = intent.withinPrevious
        let versionIDs = within ? (previous?.assets ?? []).map(\.versionID) : nil
        let content = isContentQuery(intent, term: term)
        let includePhotos = content && !within && intent.kind != "video"
            && !["语音", "台词", "录音", "转录", "音频", "声音"].contains(where: term.contains)
        let (hits, base, related, photos) = try database.transaction(readOnly: true) {
            let exact = try database.evidenceHits(text: term, kind: intent.kind, limit: 500, within: versionIDs)
            let indexed = try database.search(term, kind: intent.kind, limit: 500, within: versionIDs)
            let exactIDs = Set(exact.map(\.id))
            let related = content && (intent.kind == nil || intent.kind == "image")
                ? try database.relatedPhotoHits(text: term, limit: 500, within: versionIDs).filter { !exactIDs.contains($0.id) }
                : []
            return (exact, indexed, related, includePhotos ? try database.photoCoverage(in: .init()) : nil)
        }
        var seen = Set<String>()
        let found = (hits.map(\.asset) + base + related.map(\.asset)).filter { seen.insert($0.versionID).inserted }
        let rows = within ? (previous?.assets ?? []).filter { seen.contains($0.versionID) } : Array(found.prefix(500))
        let scope = within ? "上一次结果中" : "资料库中"
        var detail: String
        if rows.isEmpty {
            detail = "没有匹配的已登记资料。" + (content ? "暂无匹配的画面或声音证据。" : "")
            if content && photos == nil { detail += "尚未分析的内容也可能符合条件。" }
        } else if rows.count == 500 && !within {
            detail = "列出 500 个匹配素材。单次最多展示 500 项，追问只筛选已列出的结果。"
        } else { detail = "找到 \(rows.count) 个匹配素材。" }
        if let photos, photos.total > 0 {
            detail += "\n全库 \(photos.total) 张照片中，\(photos.described) 张已有画面描述。"
            if photos.pending > 0 {
                detail += "未描述的照片也可能符合条件。可前往「素材库 → 选目录 → 补充画面描述」。"
            }
        }
        var result = WorkbenchMessage(prefix + scope + detail, assets: rows)
        let displayed = Set(rows.map(\.versionID))
        var matches = (hits + related).filter { displayed.contains($0.asset.versionID) }.map {
            WorkbenchMatch(id: $0.id, assetID: $0.asset.id, versionID: $0.asset.versionID,
                           text: $0.text, field: $0.field, startMs: $0.startMs, endMs: $0.endMs)
        }
        // A metadata-only refinement should retain the interval in the original hit.
        if within {
            let current = Set(matches.map(\.versionID))
            matches += (previous?.matches ?? []).filter { displayed.contains($0.versionID) && !current.contains($0.versionID) }
        }
        result.matches = matches
        return result
    }

    func submit(database: CatalogDatabase, creation: CreationStore) async {
        guard folder == Self.conversationFolder(for: database.url), let s = active, s.creationDraft, !busy, (1...4).contains(s.clips.count) else { return }
        let token = epoch
        busyIDs.insert(s.id)
        defer { if token == epoch { busyIDs.remove(s.id) } }
        do {
            let inputs = try await Task.detached {
                try s.clips.map { clip -> DirectedCreationInput in
                    let asset = clip.asset
                    guard asset.kind == "video", let current = try database.asset(id:asset.id), current.versionID == asset.versionID,
                          let seconds = current.duration, seconds.isFinite else { throw HubError.message("有输入不是当前可用的视频版本，请重新选择。") }
                    let bounds = try Self.range(clip, duration:seconds)
                    return DirectedCreationInput(sourceID:current.sourceID,assetID:current.id,versionID:current.versionID,
                       relativePath:current.relativePath,byteSize:current.byteSize,modifiedAtMS:current.modifiedAtMS,sampleDigest:current.sampleDigest,
                       startMS:Int64(bounds.0),endMS:Int64(bounds.1))
                }
            }.value
            guard epoch == token, let latest = sessions.first(where:{$0.id == s.id}), latest.requestID == s.requestID else { return }
            guard change(s.id, { session in
                if !session.messages.contains(where:{ $0.requestID == s.requestID }) {
                    session.messages.append(.init("儿童场景英语制作", requestID:s.requestID))
                }
            }) else { return }
            let record = try await creation.submitDirected(.init(requestID:s.requestID,libraryID:database.libraryID,inputs:inputs))
            if epoch == token && !["ready","rejected","reconciling"].contains(record.state) { change(s.id) { $0.creationDraft = false; $0.clips = []; $0.requestID = UUID().uuidString } }
        } catch {
            if epoch == token {
                let tracked = creation.directedHistory.contains { $0.id == s.requestID }
                change(s.id) { session in
                    if !tracked { session.messages.removeAll { $0.requestID == s.requestID } }
                    session.messages.append(.init(error.localizedDescription))
                }
            }
        }
    }
    nonisolated static func range(_ clip: WorkbenchClip, duration: Double) throws -> (Int,Int) {
        let start = clip.startMs ?? 0
        guard let end = Int(exactly: (duration * 1000).rounded(.down)), start >= 0, start < end else {
            throw HubError.message("「" + clip.asset.filename + "」的片段起点或视频时长无效。")
        }
        // Detail selection rounds to the nearest millisecond. Never send a
        // rounded-up endpoint beyond the actual duration to the worker.
        let selected = clip.endMs ?? (start + min(6000, end - start))
        let stop = min(selected, end)
        guard selected <= end || Double(selected) == ceil(duration * 1000) else {
            throw HubError.message("「" + clip.asset.filename + "」的片段终点超出当前视频时长。")
        }
        guard stop > start, (500...15000).contains(stop - start) else {
            throw HubError.message("「" + clip.asset.filename + "」请选择 0.5 至 15 秒的片段。")
        }
        return (start,stop)
    }
}
