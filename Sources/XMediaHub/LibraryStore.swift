import AppKit
import AVFoundation
import Combine
import Foundation

@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var snapshot: LibrarySnapshot {
        didSet {
            // Selecting/removing a range and source availability do not change search
            // content. Avoid rebuilding the text index for these frequent UI actions.
            if oldValue.assets != snapshot.assets || oldValue.versions != snapshot.versions
                || oldValue.observations != snapshot.observations || oldValue.preferences != snapshot.preferences
                || oldValue.resultSets != snapshot.resultSets || oldValue.annotations != snapshot.annotations {
                refreshSearchIndex()
            }
        }
    }
    @Published var selectedAssetID: String?
    @Published var query = "" { didSet { scheduleSearch() } }
    @Published var searchSourceID: String?
    @Published var errorMessage: String?
    @Published var statusMessage = "正在打开资料库"
    @Published private(set) var isImporting = false
    @Published private(set) var searchResults: [LibraryAssetSearchResult] = []
    @Published private(set) var searchStatus = "本地内容检索"
    @Published private(set) var isSearching = false
    let libraryURL: URL
    private var searchIndex: LibrarySearchIndex?
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var database: LibraryDatabase?

    init(libraryURL: URL? = nil, seed: Bool = true) {
        self.libraryURL = libraryURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XmediaHub/Media Library.xmhlibrary", isDirectory: true)
        snapshot = LibrarySnapshot(id: "unavailable", name: "资料库未打开")
        do {
            let database = try LibraryDatabase(url: self.libraryURL.appendingPathComponent("catalog.sqlite"))
            if let existing = try database.load() { snapshot = existing }
            else {
                let initial = seed ? LibrarySeed.make(at: self.libraryURL) : LibrarySeed.empty()
                try database.save(initial)
                snapshot = initial
            }
            self.database = database
            selectedAssetID = snapshot.assets.first?.id
            statusMessage = "资料库已保存于本机 · 原件保持只读"
        } catch { errorMessage = error.localizedDescription; statusMessage = "打开失败 · 原资料库未被重置" }
        refreshSearchIndex()
    }
    deinit { searchTask?.cancel() }
    var selectedAsset: LibraryAsset? { snapshot.assets.first { $0.id == selectedAssetID } }
    var filteredAssets: [LibraryAsset] { searchResults.map(\.asset) }
    var scopedSearchResults: [LibraryAssetSearchResult] {
        guard let sourceID = searchSourceID else { return searchResults }
        let versionIDs = Set(snapshot.locations.filter { $0.sourceID == sourceID }.map(\.versionID))
        return searchResults.filter { versionIDs.contains($0.asset.currentVersionID) }
    }
    func timelineSegments(for asset: LibraryAsset) -> [LibraryTimelineSegment] {
        if let result = searchResults.first(where: { $0.asset.id == asset.id }) { return result.segments }
        return searchIndex?.entries.first(where: { $0.asset.id == asset.id })?.segments ?? []
    }
    func selectedSummary(for asset: LibraryAsset) -> String {
        let selected = observations(for: asset)
        for dimension in ["summary.short", "summary.detailed"] {
            let ids = Set(snapshot.resultSets.filter { $0.dimensionID == dimension }.map(\.id))
            if let summary = selected.first(where: { ids.contains($0.resultSetID) }) { return summary.text }
        }
        return "尚无内容摘要。"
    }
    func dimensionName(for observation: LibraryObservation) -> String {
        guard let result = snapshot.resultSets.first(where: { $0.id == observation.resultSetID }) else { return "观察记录" }
        return snapshot.dimensions.first(where: { $0.id == result.dimensionID })?.name ?? result.dimensionID
    }
    func isSelected(_ target: LibraryTarget) -> Bool {
        snapshot.selections.contains { selection in
            guard let old = snapshot.targets.first(where: { $0.id == selection.targetID }) else { return false }
            return old.versionID == target.versionID && old.kind == target.kind && old.startMS == target.startMS && old.endMS == target.endMS
        }
    }
    func removeSelection(_ id: String) {
        guard let selection = snapshot.selections.first(where: { $0.id == id }),
              let collectionIndex = snapshot.collections.firstIndex(where: { $0.id == selection.collectionID }) else { return }
        var next = snapshot
        next.selections.removeAll { $0.id == id }
        next.collections[collectionIndex].revision += 1
        commit(next, message: "已从选集中移除 · 原片和分析保持不变")
    }
    /// Deterministic acceptance hook: waits for the current query, including model
    /// interpretation or its bounded offline fallback. Never relies on UI timers.
    func prepareSearch() async {
        while let task = searchTask {
            let generation = searchGeneration
            await task.value
            if generation == searchGeneration { return }
        }
    }
    private func refreshSearchIndex() {
        let next = LibrarySearchIndex(snapshot: snapshot)
        guard searchIndex?.digest != next.digest else { return }
        searchIndex = next
        scheduleSearch()
    }
    private func scheduleSearch() {
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        guard let index = searchIndex else { return }
        let currentQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchResults = index.search(currentQuery)
        searchStatus = currentQuery.isEmpty ? "画面与语音 · 本地资料库" : "本地内容匹配"
        isSearching = false
        searchTask = nil
        guard !currentQuery.isEmpty else { return }
        isSearching = true
        searchStatus = "正在理解搜索意图… · 已显示本地匹配"
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
                guard let self, !Task.isCancelled else { return }
                let expansion = try await LibrarySemanticQuery.expand(query: currentQuery, vocabulary: index.vocabulary, libraryURL: self.libraryURL)
                guard !Task.isCancelled, generation == self.searchGeneration else { return }
                self.searchResults = index.search(currentQuery, conceptGroups: expansion.concepts, channel: expansion.channel)
                self.searchStatus = "DeepSeek 语义 · 本地证据匹配"
                self.isSearching = false
            } catch {
                guard let self, !Task.isCancelled, generation == self.searchGeneration else { return }
                // Already-published local matches remain useful when compute is offline.
                self.searchStatus = "本地内容匹配 · 语义服务暂不可用"
                self.isSearching = false
            }
        }
    }
    func version(for asset: LibraryAsset) -> LibraryVersion? { snapshot.versions.first { $0.id == asset.currentVersionID && $0.assetID == asset.id } }
    func resultSets(for asset: LibraryAsset, dimensionID: String) -> [LibraryResultSet] {
        let runIDs = Set(snapshot.runs.filter { $0.versionID == asset.currentVersionID }.map(\.id))
        return snapshot.resultSets.filter { runIDs.contains($0.runID) && $0.dimensionID == dimensionID }.sorted { $0.createdAt < $1.createdAt }
    }
    func observations(for asset: LibraryAsset) -> [LibraryObservation] {
        let selected = Set(snapshot.preferences.filter { $0.versionID == asset.currentVersionID }.map(\.resultSetID))
        return snapshot.observations.filter { selected.contains($0.resultSetID) }
    }
    func target(for observation: LibraryObservation) -> LibraryTarget? { snapshot.targets.first { $0.id == observation.targetID } }
    func coverage(for resultSet: LibraryResultSet) -> [LibraryCoverage] { snapshot.coverage.filter { $0.resultSetID == resultSet.id } }
    func note(for asset: LibraryAsset) -> String {
        snapshot.annotations.filter { $0.assetID == asset.id }.max { $0.createdAt < $1.createdAt }?.text ?? ""
    }
    func chooseResult(_ result: LibraryResultSet) {
        guard snapshot.resultSets.contains(result), let run = snapshot.runs.first(where: { $0.id == result.runID }) else { fail("找不到这个分析版本。"); return }
        var next = snapshot
        next.preferences.removeAll { $0.versionID == run.versionID && $0.dimensionID == result.dimensionID }
        next.preferences.append(.init(versionID: run.versionID, dimensionID: result.dimensionID, resultSetID: result.id))
        commit(next, message: "已采用该分析版本 · 历史结果完整保留")
    }
    func saveNote(_ text: String, for asset: LibraryAsset) {
        guard snapshot.assets.contains(where: { $0.id == asset.id }) else { fail("素材不在资料库中。"); return }
        guard text != note(for: asset) else { return }
        let previous = snapshot.annotations.filter { $0.assetID == asset.id }.max { $0.createdAt < $1.createdAt }
        var next = snapshot
        next.annotations.append(.init(id: UUID().uuidString, assetID: asset.id, text: text, createdAt: Date(), supersedesID: previous?.id))
        commit(next, message: "人工备注已保存 · 分析不会覆盖它")
    }
    func saveSelection(_ observation: LibraryObservation) {
        guard snapshot.observations.contains(observation), let target = target(for: observation) else { fail("选段证据不存在。"); return }
        appendSelection(target: target, observationID: observation.id, reason: observation.text)
    }
    func saveRange(asset: LibraryAsset, startMS: Int64, endMS: Int64, reason: String) {
        guard let existing = snapshot.assets.first(where: { $0.id == asset.id }), existing.currentVersionID == asset.currentVersionID else { fail("素材版本已改变，请重新选段。"); return }
        let target = LibraryTarget(id: UUID().uuidString, versionID: asset.currentVersionID, kind: "interval", startMS: startMS, endMS: endMS)
        appendSelection(target: target, observationID: nil, reason: reason)
    }
    func saveWhole(asset: LibraryAsset, reason: String = "人工选择整个素材") {
        guard snapshot.assets.contains(where: { $0.id == asset.id && $0.currentVersionID == asset.currentVersionID }) else { fail("素材版本已改变。"); return }
        let target = snapshot.targets.first { $0.versionID == asset.currentVersionID && $0.kind == "whole" }
            ?? LibraryTarget(id: UUID().uuidString, versionID: asset.currentVersionID, kind: "whole", startMS: nil, endMS: nil)
        appendSelection(target: target, observationID: nil, reason: reason)
    }
    private func appendSelection(target: LibraryTarget, observationID: String?, reason: String) {
        guard var collection = snapshot.collections.first else { fail("资料库没有候选集合。"); return }
        if snapshot.selections.contains(where: { selection in
            guard selection.collectionID == collection.id, let old = snapshot.targets.first(where: { $0.id == selection.targetID }) else { return false }
            return old.versionID == target.versionID && old.kind == target.kind && old.startMS == target.startMS && old.endMS == target.endMS
        }) { statusMessage = "该源区间已经在集合中"; return }
        var next = snapshot
        if !next.targets.contains(where: { $0.id == target.id }) { next.targets.append(target) }
        next.selections.append(.init(id: UUID().uuidString, collectionID: collection.id, targetID: target.id, observationID: observationID, reason: reason, addedAt: Date()))
        collection.revision += 1
        next.collections[0] = collection
        commit(next, message: "已保存源区间引用 · 未创建或切割媒体文件")
    }
    func exportCollection(to url: URL) throws {
        guard let database, let collection = snapshot.collections.first else { throw LibraryDataError(message: "资料库未打开。") }
        let archive = try database.collectionArchive(id: collection.id, revision: collection.revision)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let destination = url.standardizedFileURL.resolvingSymlinksInPath()
        // Export is never allowed to replace registered media or internal library files.
        let libraryRoot = libraryURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard !destination.path.hasPrefix(libraryRoot + "/"), destination.path != libraryRoot else { throw LibraryDataError(message: "请将集合导出到资料库之外的独立 JSON 文件。") }
        for source in snapshot.sources {
            let root = URL(fileURLWithPath: source.rootPath).standardizedFileURL.resolvingSymlinksInPath().path
            guard destination.path != root && !destination.path.hasPrefix(root + "/") else { throw LibraryDataError(message: "集合导出不能写入登记的原件来源目录。") }
        }
        guard destination.pathExtension.lowercased() == "json" else { throw LibraryDataError(message: "集合清单请使用 .json 后缀。") }
        try encoder.encode(archive).write(to: destination, options: .atomic)
        statusMessage = "集合版本 \(collection.revision) 已导出 · 仅含引用与证据"
    }
    func toggleSource(_ source: LibrarySource) {
        guard source.kind == "example", snapshot.sources.contains(where: { $0.id == source.id }) else { fail("断开模拟仅适用于演示素材来源。"); return }
        var next = snapshot
        let enabled = next.locations.filter { $0.sourceID == source.id }.contains { $0.available }
        for i in next.locations.indices where next.locations[i].sourceID == source.id { next.locations[i].available = !enabled }
        commit(next, message: enabled ? "已模拟素材离线 · 已有理解和人工记录仍可查看" : "已恢复示例素材访问")
    }
    func mediaURL(for asset: LibraryAsset) -> URL? {
        guard let version = version(for: asset) else { return nil }
        for location in snapshot.locations where location.versionID == version.id && location.available {
            guard let source = snapshot.sources.first(where: { $0.id == location.sourceID }),
                  let url = try? MediaPath.validate(relativePath: location.relativePath, root: URL(fileURLWithPath: source.rootPath), requireSMB: false) else { continue }
            if let fingerprint = version.fingerprint {
                guard (try? MediaVersion.fingerprint(url)) == fingerprint else { continue }
            } else if !asset.isExample { continue }
            return url
        }
        return nil
    }
    func importFiles(_ urls: [URL]) async {
        guard database != nil, !isImporting else { return }
        isImporting = true; defer { isImporting = false }
        var added = 0, failures: [String] = []
        for input in urls {
            let access = input.startAccessingSecurityScopedResource()
            defer { if access { input.stopAccessingSecurityScopedResource() } }
            do {
                let assetData = try await Self.inspect(input)
                let root = assetData.url.deletingLastPathComponent().path
                let name = assetData.url.lastPathComponent
                let existingLocation = snapshot.locations.first { location in
                    snapshot.sources.contains(where: { $0.id == location.sourceID && $0.rootPath == root }) && location.relativePath == name
                }
                let existingAssetID = existingLocation.flatMap { location in snapshot.versions.first { $0.id == location.versionID }?.assetID }
                let existingAsset = existingAssetID.flatMap { id in snapshot.assets.first { $0.id == id } }
                if let existingAsset, version(for: existingAsset)?.fingerprint == assetData.fingerprint { continue }
                var next = snapshot
                let sourceID: String
                if let source = next.sources.first(where: { $0.rootPath == root }) { sourceID = source.id }
                else { sourceID = UUID().uuidString; next.sources.append(.init(id: sourceID, name: assetData.url.deletingLastPathComponent().lastPathComponent, kind: "folder", rootPath: root)) }
                let aid = existingAsset?.id ?? UUID().uuidString, vid = UUID().uuidString
                let revision = (next.versions.filter { $0.assetID == aid }.map(\.revision).max() ?? 0) + 1
                if let index = next.assets.firstIndex(where: { $0.id == aid }) {
                    next.assets[index] = .init(id: aid, name: name, kind: assetData.kind, currentVersionID: vid, isExample: false)
                } else {
                    next.assets.append(.init(id: aid, name: name, kind: assetData.kind, currentVersionID: vid, isExample: false))
                }
                next.versions.append(.init(id: vid, assetID: aid, revision: revision, durationMS: assetData.duration, width: assetData.width, height: assetData.height, byteSize: assetData.signature.size, fingerprint: assetData.fingerprint, fingerprintMethod: "size+mtime_ns+first_last_64KiB/SHA256; change detector, not full hash"))
                next.locations.append(.init(id: UUID().uuidString, versionID: vid, sourceID: sourceID, relativePath: name, available: true))
                next.targets.append(.init(id: UUID().uuidString, versionID: vid, kind: "whole", startMS: nil, endMS: nil))
                if commit(next, message: "已登记 \(name) · 尚无 AI 分析") { selectedAssetID = aid; added += 1 }
            } catch { failures.append(input.lastPathComponent + ": " + error.localizedDescription) }
        }
        statusMessage = "已登记 \(added) 个素材 · 未复制原件、未调用 AI"
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }
    @discardableResult
    func importAnalysisBatch(at url: URL, sourceRoot: URL) throws -> LibraryAnalysisImportReport {
        guard let database else { throw LibraryDataError(message: "资料库未打开，无法导入。") }
        let next: LibrarySnapshot, report: LibraryAnalysisImportReport
        do { (next, report) = try LibraryAnalysisImport.apply(data: Data(contentsOf: url), to: snapshot, sourceRoot: sourceRoot) }
        catch { throw LibraryAnalysisImport.diagnostic(error, stage: "解析分析清单") }
        if next != snapshot {
            do { try database.save(next) }
            catch { throw LibraryAnalysisImport.diagnostic(error, stage: "保存分析资料库") }
            snapshot = next
        }
        if selectedAssetID == nil { selectedAssetID = snapshot.assets.first?.id }
        errorMessage = nil
        statusMessage = "真实素材 \(snapshot.assets.count) 个 · 本次新增分析 \(report.newRuns) 个 · 待完成 \(report.skippedAssets) 个"
        return report
    }
    @discardableResult
    func importLegacySnapshot(at url: URL, sourceRoot: URL) throws -> LibraryAnalysisImportReport {
        guard let database else { throw LibraryDataError(message: "资料库未打开，无法迁移。") }
        let (next, report) = try LibraryAnalysisImport.applyLegacy(data: Data(contentsOf: url), to: snapshot, sourceRoot: sourceRoot)
        if next != snapshot { try database.save(next); snapshot = next }
        if selectedAssetID == nil { selectedAssetID = snapshot.assets.first?.id }
        errorMessage = nil
        statusMessage = "旧版人工记录与历史证据已迁移 · 原件未修改"
        return report
    }
    private struct Imported {
        let url: URL; let kind: String; let duration: Int64?; let width: Int; let height: Int
        let signature: MediaVersion.Signature; let fingerprint: String
    }
    private static func inspect(_ input: URL) async throws -> Imported {
        guard input.isFileURL else { throw LibraryDataError(message: "仅接受本机可访问的媒体文件。") }
        let url = input.standardizedFileURL
        let before = try MediaVersion.inspect(url)
        let ext = url.pathExtension.lowercased()
        if ["jpg","jpeg","png","heic","tif","tiff","webp"].contains(ext) {
            guard let image = NSImage(contentsOf: url), let rep = image.representations.first else { throw LibraryDataError(message: "无法读取图片。") }
            guard try MediaVersion.signature(of: url) == before.signature else { throw LibraryDataError(message: "登记期间原件发生变化。") }
            return Imported(url: url, kind: "image", duration: nil, width: rep.pixelsWide, height: rep.pixelsHigh, signature: before.signature, fingerprint: before.version)
        }
        let media = AVURLAsset(url: url)
        let duration = try await media.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration < Double(Int64.max / 1000) else { throw LibraryDataError(message: "媒体时长无效。") }
        let video = try await media.loadTracks(withMediaType: .video)
        let audio = try await media.loadTracks(withMediaType: .audio)
        guard !video.isEmpty || !audio.isEmpty else { throw LibraryDataError(message: "没有可读取的音视频流。") }
        var width = 0, height = 0
        if let track = video.first {
            let size = try await track.load(.naturalSize)
            width = Int(abs(size.width)); height = Int(abs(size.height))
        }
        guard try MediaVersion.signature(of: url) == before.signature else { throw LibraryDataError(message: "登记期间原件发生变化。") }
        return Imported(url: url, kind: video.isEmpty ? "audio" : "video", duration: Int64((duration * 1000).rounded()), width: width, height: height, signature: before.signature, fingerprint: before.version)
    }
    @discardableResult
    private func commit(_ next: LibrarySnapshot, message: String) -> Bool {
        do {
            guard let database else { throw LibraryDataError(message: "资料库未打开，无法保存。") }
            try database.save(next)
            snapshot = next; statusMessage = message
            return true
        } catch { fail(error.localizedDescription); return false }
    }
    private func fail(_ message: String) { errorMessage = message; statusMessage = "操作未完成 · 已有记录保持不变" }
}
