import Foundation
import Combine
import CryptoKit

struct VoiceCloningState: Codable {
    let libraryID: String
    var batches: [VoiceCloningBatch] = []
    var selectedBatchID: String?
    var reviews: [String: VoiceCloningReview] = [:]
}

@MainActor
final class VoiceCloningStore: ObservableObject {
    nonisolated static var supportRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XMediaHub")
    }
    nonisolated static var configurationURL: URL { supportRoot.appendingPathComponent("voice-cloning.json") }
    @Published private(set) var state: VoiceCloningState? { didSet { cachedGroups.removeAll() } }
    @Published private(set) var loading = false
    @Published var error: String?
    @Published var notice: String?
    @Published var people: [CatalogPerson] = [] { didSet { cachedGroups.removeAll() } }
    @Published var canonicalPeople: [String: CatalogPerson] = [:] { didSet { cachedGroups.removeAll() } }
    // Audio progress redraws the view frequently. Regroup only when the batch or identities change.
    private var cachedGroups: [Bool: [VoiceCloningGroup]] = [:]
    private let root: URL
    private let configURL: URL
    private var generation = UUID()
    private var stateURL: URL?
    var batch: VoiceCloningBatch? { state?.batches.first { $0.id == state?.selectedBatchID } }
    var batches: [VoiceCloningBatch] { state?.batches ?? [] }

    init(root: URL = VoiceCloningStore.supportRoot, configurationURL: URL = VoiceCloningStore.configurationURL) {
        self.root = root; configURL = configurationURL
    }

    func bind(libraryID: String?) {
        guard state?.libraryID != libraryID else { return }
        generation = UUID(); loading = false; state = nil; stateURL = nil; people = []; canonicalPeople = [:]; error = nil; notice = nil
        guard let libraryID, !libraryID.isEmpty else { return }
        let key = SHA256.hash(data: Data(libraryID.utf8)).map { String(format: "%02x", $0) }.joined()
        stateURL = root.appendingPathComponent("voice-cloning/\(key)/reviews.json")
        do {
            if let stateURL, FileManager.default.fileExists(atPath: stateURL.path) {
                let saved = try JSONDecoder().decode(VoiceCloningState.self, from: Data(contentsOf: stateURL))
                guard saved.libraryID == libraryID else { throw VoiceCloningError.wrongLibrary }
                for batch in saved.batches {
                    if let id = batch.configuration.libraryID, id != libraryID { throw VoiceCloningError.wrongLibrary }
                    try batch.configuration.validate(); try batch.manifest.validate()
                    try batch.cloneDemos?.validate()
                    if let demos = batch.cloneDemos, demos.libraryID != libraryID { throw VoiceCloningError.wrongLibrary }
                }
                state = saved
            } else { state = VoiceCloningState(libraryID: libraryID) }
        } catch { self.error = "无法读取声音标注：" + error.localizedDescription }
    }

    private func save(_ next: VoiceCloningState) throws {
        guard let stateURL, next.libraryID == state?.libraryID else { throw VoiceCloningError.wrongLibrary }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(next)
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: stateURL, options: .atomic)
        state = next
    }

    func selectBatch(_ id: String) {
        do {
            guard var next = state, next.batches.contains(where: { $0.id == id }) else { return }
            next.selectedBatchID = id; try save(next)
            generation = UUID(); loading = false; error = nil; notice = nil
        } catch { self.error = error.localizedDescription }
    }

    func refresh() async {
        guard let libraryID = state?.libraryID else {
            if error == nil { error = VoiceCloningError.missingLibrary.localizedDescription }
            return
        }
        guard !loading else { return }
        loading = true; error = nil; notice = nil
        let token = generation
        defer { if token == generation { loading = false } }
        do {
            let configURL = configURL, selected = batch?.configuration
            let value = try await Task.detached(priority: .userInitiated) { () -> VoiceCloningBatch? in
                // Existing batches already carry the configuration explicitly imported into this library.
                if let selected { return try Self.read(selected) }
                guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
                let configuration = try JSONDecoder().decode(VoiceCloningConfiguration.self, from: Data(contentsOf: configURL))
                // Older unbound configs need explicit import in an empty library.
                guard configuration.libraryID == libraryID else { return nil }
                return try Self.read(configuration)
            }.value
            guard token == generation else { return }
            guard let value else { notice = "请为当前资料库导入声音批次。"; return }
            try ingest(value)
        } catch {
            if token == generation {
                self.error = "未能读取新批次：" + error.localizedDescription
            }
        }
    }

    func importManifest(_ url: URL, sourceRoot: URL) async {
        guard let libraryID = state?.libraryID, !loading else { return }
        loading = true; error = nil; notice = nil
        let token = generation
        defer { if token == generation { loading = false } }
        do {
            let configuration = VoiceCloningConfiguration(manifestPath: url.path, sourceRoot: sourceRoot.path, libraryID: libraryID)
            let value = try await Task.detached(priority: .userInitiated) { try Self.read(configuration) }.value
            guard token == generation else { return }
            try ingest(value)
            try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(configuration).write(to: configURL, options: .atomic)
        } catch { if token == generation { self.error = error.localizedDescription } }
    }

    nonisolated static func read(_ configuration: VoiceCloningConfiguration) throws -> VoiceCloningBatch {
        try configuration.validate()
        let url = URL(fileURLWithPath: configuration.manifestPath)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 && size <= 20_000_000 else { throw VoiceCloningError.invalidManifest }
        let manifest = try JSONDecoder().decode(VoiceCloningManifest.self, from: Data(contentsOf: url))
        try manifest.validate()
        var batch = VoiceCloningBatch(manifest: manifest, configuration: configuration)
        if let path = manifest.cloneDemoManifestRelativePath {
            let demoURL = try VoiceCloningPaths.resolve(path, root: url.deletingLastPathComponent())
            let bytes = try demoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard bytes > 0 && bytes <= 1_000_000 else { throw VoiceCloningError.invalidManifest }
            let demos = try JSONDecoder().decode(VoiceCloneDemoManifest.self, from: Data(contentsOf: demoURL))
            try demos.validate()
            batch.cloneDemos = demos
        }
        return batch
    }

    /// Machine imports never overwrite a review, even when groups change.
    func ingest(_ incoming: VoiceCloningBatch) throws {
        guard var next = state else { throw VoiceCloningError.missingLibrary }
        try incoming.configuration.validate(); try incoming.manifest.validate()
        if let id = incoming.configuration.libraryID, id != next.libraryID { throw VoiceCloningError.wrongLibrary }
        if incoming == batch { notice = "当前声音批次已是最新。"; return }
        let allSamples = Dictionary(grouping: next.batches.flatMap { $0.manifest.samples }, by: \.id)
        let allSources = Dictionary(next.batches.flatMap { $0.manifest.sources }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for sample in incoming.manifest.samples {
            if let prior = allSamples[sample.id], !prior.allSatisfy({ $0.canRefresh(with: sample) }) {
                throw VoiceCloningError.changedSample
            }
        }
        for source in incoming.manifest.sources {
            if let old = allSources[source.id], old != source { throw VoiceCloningError.changedSample }
        }
        if let demos = incoming.cloneDemos {
            try demos.validate()
            guard demos.libraryID == next.libraryID else { throw VoiceCloningError.wrongLibrary }
            let available = Set(allSamples.keys).union(incoming.manifest.samples.map(\.id))
            guard demos.demos.allSatisfy({ Set($0.referenceSampleIDs).isSubset(of: available) }) else { throw VoiceCloningError.missingSample }
            let oldDemos = next.batches.flatMap { $0.cloneDemos?.demos ?? [] }
            for demo in demos.demos {
                if let old = oldDemos.first(where: { $0.id == demo.id }), old != demo { throw VoiceCloningError.changedSample }
            }
        }
        if let index = next.batches.firstIndex(where: { $0.id == incoming.id }) {
            guard Set(next.batches[index].manifest.samples.map(\.id)).isSubset(of: Set(incoming.manifest.samples.map(\.id))) else {
                throw VoiceCloningError.changedSample
            }
            let priorDemos = Set(next.batches[index].cloneDemos?.demos.map(\.id) ?? [])
            guard priorDemos.isSubset(of: Set(incoming.cloneDemos?.demos.map(\.id) ?? [])) else {
                throw VoiceCloningError.changedSample
            }
            next.batches[index] = incoming
        }
        else { next.batches.append(incoming) }
        next.selectedBatchID = incoming.id
        try save(next)
        notice = "已载入 \(incoming.manifest.samples.count) 段声音。候选分组仍需你确认人物。"
    }

    func review(_ sampleID: String) -> VoiceCloningReview { state?.reviews[sampleID] ?? VoiceCloningReview() }

    /// Only explicit user confirmation is an identity reference; a machine
    /// match never writes a review or becomes a reference implicitly.
    var confirmedReferenceSampleIDs: Set<String> {
        Set(state?.reviews.filter { $0.value.personID != nil && !$0.value.ignored }.map(\.key) ?? [])
    }

    var referencedPersonIDs: Set<String> {
        let manual = state?.reviews.values.compactMap(\.personID) ?? []
        let inferred = state?.batches.flatMap { $0.manifest.samples.compactMap { $0.recognition?.personID } } ?? []
        let demos = state?.batches.flatMap { $0.cloneDemos?.demos.map(\.personID) ?? [] } ?? []
        return Set(manual + inferred + demos)
    }

    func identityStatus(of sample: VoiceCloningManifest.Sample) -> VoiceCloningIdentityStatus {
        let review = review(sample.id)
        if review.personID != nil { return .confirmed }
        if review.isolated { return .unknown }
        switch sample.recognition?.status {
        case "matched": return .matched
        case "suggested": return .suggested
        default: return .unknown
        }
    }

    func personName(id: String?, fallback: String?) -> String? {
        guard let id else { return fallback }
        return canonicalPeople[id]?.name ?? people.first { $0.id == id }?.name ?? fallback
    }

    func identityLabel(for sample: VoiceCloningManifest.Sample) -> String {
        let review = review(sample.id)
        let status = identityStatus(of: sample)
        if status == .confirmed {
            return "人工确认 · " + (personName(id: review.personID, fallback: review.personName) ?? "已登记人物")
        }
        if review.isolated { return "待确认 · 已移出原分组" }
        let name = personName(id: sample.recognition?.personID, fallback: sample.recognition?.personName) ?? "已登记人物"
        switch status {
        case .matched: return "机器匹配 · " + name
        case .suggested: return "待确认 · 可能是" + name
        default: return "待确认 · 尚未认出"
        }
    }

    var identityCounts: [VoiceCloningIdentityStatus: Int] {
        var counts: [VoiceCloningIdentityStatus: Int] = [:]
        for sample in batch?.manifest.samples ?? [] where !review(sample.id).ignored {
            counts[identityStatus(of: sample), default: 0] += 1
        }
        return counts
    }

    func confirm(sampleIDs: [String], person: CatalogPerson) throws {
        guard !person.id.isEmpty else { throw VoiceCloningError.invalidManifest }
        try update(sampleIDs) { value in value.personID = person.id; value.personName = person.name; value.ignored = false }
        notice = "已确认 \(sampleIDs.count) 段为\(person.name)。身份确认不改变样本质量。"
    }
    func separate(_ sampleID: String) throws {
        try update([sampleID]) { value in value.personID = nil; value.personName = nil; value.isolated = true; value.ignored = false }
    }
    func ignore(_ sampleIDs: [String], ignored: Bool) throws {
        try update(sampleIDs) { $0.ignored = ignored }
    }
    private func update(_ ids: [String], change: (inout VoiceCloningReview) -> Void) throws {
        guard var next = state, let batch else { throw VoiceCloningError.missingLibrary }
        let valid = Set(batch.manifest.samples.map(\.id))
        guard !ids.isEmpty, Set(ids).isSubset(of: valid) else { throw VoiceCloningError.missingSample }
        for id in ids {
            var value = next.reviews[id] ?? VoiceCloningReview()
            change(&value); value.updatedAt = Date(); next.reviews[id] = value
        }
        try save(next)
    }

    func groups(ignored: Bool = false) -> [VoiceCloningGroup] {
        if let cached = cachedGroups[ignored] { return cached }
        guard let manifest = batch?.manifest else { return [] }
        let machine = Dictionary(uniqueKeysWithValues: manifest.groups.flatMap { group in group.sampleIDs.map { ($0, group.id) } })
        var members: [String: [VoiceCloningManifest.Sample]] = [:]
        for sample in manifest.samples {
            let review = review(sample.id)
            guard review.ignored == ignored else { continue }
            let status = identityStatus(of: sample)
            let hint = sample.recognition?.personID
            let canonicalHint = hint.map { canonicalPeople[$0]?.id ?? $0 }
            let key: String
            if let person = review.personID { key = "person:" + (canonicalPeople[person]?.id ?? person) }
            else if review.isolated { key = "sample:" + sample.id }
            else if status == .matched, let hint = canonicalHint { key = "matched:" + hint }
            else if status == .suggested, let hint = canonicalHint { key = "suggested:" + hint + ":" + (machine[sample.id] ?? sample.id) }
            else { key = "candidate:" + (machine[sample.id] ?? sample.id) }
            members[key, default: []].append(sample)
        }
        let result = members.keys.sorted().enumerated().map { index, key in
            let samples = members[key]!.sorted {
                let rank = ["good": 0, "review": 1, "poor": 2]
                let a = rank[$0.quality.tier] ?? 1, b = rank[$1.quality.tier] ?? 1
                return a == b ? $0.id < $1.id : a < b
            }
            let review = review(samples[0].id)
            let person = review.personID.flatMap { id in canonicalPeople[id] ?? people.first { $0.id == id } }
            let status = identityStatus(of: samples[0])
            let recognition = samples[0].recognition
            let hintID = status == .matched || status == .suggested ? recognition?.personID : nil
            let hint = hintID.map { canonicalPeople[$0]?.id ?? $0 }
            let hintName = hintID.flatMap { personName(id: $0, fallback: recognition?.personName) } ?? (hint == nil ? nil : "已登记人物")
            let title: String
            switch status {
            case .confirmed: title = person?.name ?? review.personName ?? "已确认人物"
            case .matched: title = hintName ?? "已匹配人物"
            case .suggested: title = "可能是" + (hintName ?? "已登记人物")
            case .unknown: title = "声音候选 \(index + 1)"
            }
            return VoiceCloningGroup(id: key, personID: person?.id ?? review.personID,
                title: title, samples: samples, identityStatus: status,
                suggestedPersonID: hint, suggestedPersonName: hintName)
        }.sorted {
            if $0.identityStatus.reviewOrder != $1.identityStatus.reviewOrder {
                return $0.identityStatus.reviewOrder < $1.identityStatus.reviewOrder
            }
            return $0.id < $1.id
        }
        cachedGroups[ignored] = result
        return result
    }

    var voicePeople: [CatalogPerson] {
        var values: [String: CatalogPerson] = [:]
        for group in groups() + groups(ignored: true) {
            guard let id = group.personID ?? group.suggestedPersonID else { continue }
            values[id] = CatalogPerson(id: id, name: personName(id: id, fallback: group.suggestedPersonName ?? group.title) ?? group.title)
        }
        for demo in batch?.cloneDemos?.demos ?? [] {
            let id = canonicalPeople[demo.personID]?.id ?? demo.personID
            values[id] = CatalogPerson(id: id, name: personName(id: demo.personID, fallback: demo.personName) ?? demo.personName)
        }
        return values.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Reference edits do not rewrite generated audio. A stale reference disables
    /// its preview until a fresh version is generated using confirmed labels.
    func demoReferenceIssue(_ demo: VoiceCloneDemoManifest.Demo) -> String? {
        let target = canonicalPeople[demo.personID]?.id ?? demo.personID
        let valid = demo.referenceSampleIDs.allSatisfy { id in
            guard let review = state?.reviews[id], !review.ignored, let person = review.personID else { return false }
            return (canonicalPeople[person]?.id ?? person) == target
        }
        return valid ? nil : "参考声音的标注已变化，请重新生成试听。"
    }

    func groups(filter: VoiceCloningFilter, personID: String? = nil) -> [VoiceCloningGroup] {
        let all = groups(ignored: filter == .ignored).filter {
            personID == nil || ($0.personID ?? $0.suggestedPersonID) == personID
        }
        switch filter {
        case .pending: return all.filter { $0.identityStatus.needsReview }
        case .identified: return all.filter { !$0.identityStatus.needsReview }
        case .clean:
            return all.filter { !$0.identityStatus.needsReview }.compactMap { group in
                let samples = group.samples.filter { $0.quality.isCleanSingleSpeakerCandidate }
                guard !samples.isEmpty else { return nil }
                return VoiceCloningGroup(id: group.id, personID: group.personID, title: group.title, samples: samples,
                    identityStatus: group.identityStatus, suggestedPersonID: group.suggestedPersonID, suggestedPersonName: group.suggestedPersonName)
            }
        case .all, .ignored: return all
        }
    }
}
