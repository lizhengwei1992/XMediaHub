import CryptoKit
import Foundation
import NaturalLanguage

/// A virtual interval over the source version. A visual window is one segment even
/// when its description, scene, actions and OCR are separate observations.
struct LibraryTimelineSegment: Identifiable, Equatable {
    let id: String
    let target: LibraryTarget
    let observations: [LibraryObservation]
    let channel: String
    let text: String
    var matched: Bool = false
    var score: Double = 0
    var startMS: Int64 { target.startMS ?? 0 }
    var endMS: Int64 { target.endMS ?? startMS }
}

struct LibraryAssetSearchResult: Identifiable, Equatable {
    var id: String { asset.id }
    let asset: LibraryAsset
    var segments: [LibraryTimelineSegment]
    var score: Double
    var wholeAssetMatch: Bool
    var matchedSegments: [LibraryTimelineSegment] { segments.filter(\.matched) }
    var matchingCount: Int { matchedSegments.count }
}

/// Contains text already stored in the library, never reads original media.
/// It includes only the chosen result set for each current-version dimension.
struct LibrarySearchIndex {
    struct Entry {
        let asset: LibraryAsset
        let wholeTexts: [String]
        let segments: [LibraryTimelineSegment]
        let wholeSearchTexts: [String]
        let segmentSearchTexts: [String: String]
    }
    let entries: [Entry]
    let digest: String
    let vocabulary: [String]

    init(snapshot: LibrarySnapshot) {
        let targets = Dictionary(uniqueKeysWithValues: snapshot.targets.map { ($0.id, $0) })
        let results = Dictionary(uniqueKeysWithValues: snapshot.resultSets.map { ($0.id, $0) })
        let observations = Dictionary(grouping: snapshot.observations, by: \.resultSetID)
        let preferences = Dictionary(grouping: snapshot.preferences, by: \.versionID)
        let durations = Dictionary(uniqueKeysWithValues: snapshot.versions.map { ($0.id, $0.durationMS ?? 0) })
        let notes = Dictionary(grouping: snapshot.annotations, by: \.assetID)
        var entries: [Entry] = []
        var vocabulary = Set<String>()
        for asset in snapshot.assets {
            let selected = (preferences[asset.currentVersionID] ?? []).flatMap { observations[$0.resultSetID] ?? [] }
            var whole = [asset.name]
            if let note = notes[asset.id]?.max(by: { $0.createdAt < $1.createdAt })?.text, !note.isEmpty { whole.append(note) }
            var grouped: [String: [LibraryObservation]] = [:]
            var groupTargets: [String: LibraryTarget] = [:]
            for observation in selected {
                guard let target = targets[observation.targetID], target.versionID == asset.currentVersionID,
                      let dimension = results[observation.resultSetID]?.dimensionID else { continue }
                // Technical metadata isn't semantic content and doesn't create a timeline interval.
                guard dimension != "media.technical" else { continue }
                if dimension == "scene.environment" || dimension == "event.action" || dimension == "text.ocr" {
                    vocabulary.formUnion(Self.labels(in: observation))
                }
                if target.kind == "whole" || asset.kind == "image" {
                    whole.append(observation.text)
                } else if target.kind == "interval", let start = target.startMS, let end = target.endMS,
                          start >= 0, end > start, end <= (durations[asset.currentVersionID] ?? 0) {
                    let channel = dimension.hasPrefix("speech.") || dimension.hasPrefix("audio.") ? "audio" : "visual"
                    let key = "\(asset.currentVersionID):\(channel):\(start):\(end)"
                    grouped[key, default: []].append(observation)
                    if groupTargets[key] == nil { groupTargets[key] = target }
                }
            }
            let segments = grouped.keys.sorted().compactMap { key -> LibraryTimelineSegment? in
                guard let target = groupTargets[key], let raw = grouped[key] else { return nil }
                let sorted = raw.sorted {
                    let l = Self.order(results[$0.resultSetID]?.dimensionID ?? "")
                    let r = Self.order(results[$1.resultSetID]?.dimensionID ?? "")
                    return l != r ? l < r : $0.id < $1.id
                }
                let channel = key.contains(":audio:") ? "audio" : "visual"
                return .init(id: key, target: target, observations: sorted, channel: channel,
                             text: sorted.map(\.text).joined(separator: "\n"))
            }.sorted { a, b in a.startMS != b.startMS ? a.startMS < b.startMS : (a.channel != b.channel ? a.channel < b.channel : a.id < b.id) }
            entries.append(.init(asset: asset, wholeTexts: whole, segments: segments,
                                 wholeSearchTexts: whole.map(LibraryTextMatcher.normalize),
                                 segmentSearchTexts: Dictionary(uniqueKeysWithValues: segments.map { ($0.id, LibraryTextMatcher.normalize($0.text)) })))
        }
        self.entries = entries
        self.vocabulary = vocabulary.sorted()
        // Includes evidence text and current source version. Changing a note or selected
        // analysis invalidates query caches; merely selecting a range does not.
        let material = entries.map { entry in
            ([entry.asset.id, entry.asset.currentVersionID, entry.asset.name, entry.asset.kind] + entry.wholeTexts
             + entry.segments.flatMap { [$0.id, $0.text] }).joined(separator: "\u{1e}")
        }.joined(separator: "\u{1f}")
        digest = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func search(_ query: String, conceptGroups: [[String]] = [], channel: String? = nil) -> [LibraryAssetSearchResult] {
        let matcher = LibraryTextMatcher(query: query, conceptGroups: conceptGroups)
        var found: [LibraryAssetSearchResult] = []
        for entry in entries {
            let wholeScore = entry.wholeSearchTexts.map { matcher.scoreNormalized($0, channel: nil) }.max() ?? 0
            let segments = entry.segments.map { segment -> LibraryTimelineSegment in
                var next = segment
                // Scores must be grounded in this exact interval's observations. A summary
                // match can retain an asset, but cannot highlight unrelated intervals.
                next.score = channel == nil || channel == segment.channel ? matcher.scoreNormalized(entry.segmentSearchTexts[segment.id] ?? "", channel: segment.channel) : 0
                next.matched = !matcher.isEmpty && next.score > 0
                return next
            }
            let best = max(wholeScore, segments.map(\.score).max() ?? 0)
            if matcher.isEmpty || best > 0 {
                found.append(.init(asset: entry.asset, segments: segments,
                                   score: best, wholeAssetMatch: !matcher.isEmpty && wholeScore > 0))
            }
        }
        if !matcher.isEmpty {
            found.sort {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.matchingCount != $1.matchingCount { return $0.matchingCount > $1.matchingCount }
                return $0.asset.name.localizedStandardCompare($1.asset.name) == .orderedAscending
            }
        }
        return found
    }

    private static func order(_ dimension: String) -> Int {
        ["description.visual", "speech.transcript", "scene.environment", "event.action", "text.ocr", "quality.visual_hints"].firstIndex(of: dimension) ?? 100
    }
    private static func labels(in observation: LibraryObservation) -> [String] {
        guard let value = try? JSONSerialization.jsonObject(with: Data(observation.valueJSON.utf8), options: .fragmentsAllowed) else { return [] }
        if let strings = value as? [String] { return strings }
        if let dictionary = value as? [String: Any] {
            return dictionary.values.flatMap { value -> [String] in
                if let a = value as? [String] { return a }
                return []
            }
        }
        return []
    }
}

/// Token and synonym retrieval is deliberately evidence-bound. Model expansion can
/// supply additional alternatives for a concept, but cannot invent a matching time.
struct LibraryTextMatcher {
    let original: String
    let groups: [[String]]
    let speechPresence: Bool
    let allConceptsRequired: Bool
    var isEmpty: Bool { original.isEmpty }

    init(query: String, conceptGroups: [[String]] = []) {
        let original = Self.normalize(query).trimmingCharacters(in: .whitespacesAndNewlines)
        self.original = original
        speechPresence = ["有人说话", "有人讲话", "说话的声音", "有对话", "有语音", "人声", "对话片段", "有人聊天"].contains { original.contains($0) }
        var stripped = original
        for phrase in ["帮我找一下", "帮我找", "我想找", "找一下", "给我找", "有没有", "相关的", "包含", "的视频", "的片段", "的素材", "的图片", "画面中", "画面里", "正在", "片段", "素材"] {
            stripped = stripped.replacingOccurrences(of: phrase, with: " ")
        }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = stripped
        var terms: [String] = []
        tokenizer.enumerateTokens(in: stripped.startIndex..<stripped.endIndex) { range, _ in
            let term = String(stripped[range])
            if !Self.stopWords.contains(term), term.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { terms.append(term) }
            return true
        }
        // Prefer known compound concepts over fragments produced by the tokenizer.
        for synonyms in Self.synonyms where synonyms.contains(where: { original.contains($0) }) {
            let longest = synonyms.filter { original.contains($0) }.max { $0.count < $1.count }!
            terms.removeAll { longest.contains($0) }
            terms.append(longest)
        }
        if terms.isEmpty && !stripped.trimmingCharacters(in: .whitespaces).isEmpty { terms = [stripped.trimmingCharacters(in: .whitespaces)] }
        var result: [[String]] = []
        for term in Array(Set(terms)).sorted() {
            let alternatives = Self.synonyms.first { $0.contains(term) } ?? [term]
            if !result.contains(alternatives) { result.append(alternatives) }
        }
        // Model concept groups represent the user's constraints, replacing tokenization
        // once interpretation succeeds. Strings are bounded and normalized locally.
        let expanded = conceptGroups.prefix(8).map { group in
            Array(Set(group.prefix(12).map(Self.normalize).filter { !$0.isEmpty && $0.count <= 80 })).sorted()
        }.filter { !$0.isEmpty }
        groups = expanded.isEmpty ? result : expanded
        allConceptsRequired = !expanded.isEmpty
    }
    func score(_ text: String, channel: String?) -> Double {
        scoreNormalized(Self.normalize(text), channel: channel)
    }
    func scoreNormalized(_ haystack: String, channel: String?) -> Double {
        guard !isEmpty else { return 0 }
        if haystack.contains(original) { return 1 }
        if speechPresence && channel == "audio" { return 0.98 }
        guard !groups.isEmpty else { return 0 }
        let matched = groups.filter { $0.contains { haystack.contains($0) } }.count
        // Multiple concepts require a majority; broad one-word overlap isn't evidence
        // for a specific phrase such as "飞船在太空战斗".
        let required = allConceptsRequired ? groups.count : (groups.count == 1 ? 1 : max(2, Int(ceil(Double(groups.count) * 0.6))))
        guard matched >= required else { return 0 }
        return 0.55 + 0.4 * Double(matched) / Double(groups.count)
    }
    static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
            .applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text.lowercased()
    }
    private static let stopWords: Set<String> = ["的", "在", "有", "一个", "一些", "一段", "个", "着", "了", "和", "与", "或", "或者", "是", "里", "中", "正在", "我", "要", "找", "看", "看到", "能", "可以", "一下", "这个", "那个", "视频", "照片", "图片", "相关", "显示", "请", "帮", "a", "an", "the", "in", "on", "with", "find", "show", "me", "video", "of", "and"]
    private static let synonyms: [[String]] = [
        ["小朋友", "孩子", "儿童", "小孩", "男孩", "女孩", "孩童", "child", "children", "kid", "kids"],
        ["自行车", "单车", "脚踏车", "骑车", "骑行", "骑自行车", "bicycle", "bike", "cycling"],
        ["户外", "室外", "露天", "outdoor", "outdoors"],
        ["玩耍", "嬉戏", "游玩", "玩乐", "玩玩具", "playing"],
        ["滑梯", "滑滑梯", "滑道", "slide"],
        ["用餐", "吃饭", "进食", "就餐", "吃东西", "dining", "eating"],
        ["奔跑", "跑步", "跑动", "奔跑着", "running"],
        ["散步", "步行", "走路", "行走", "walking"],
        ["说话", "讲话", "交谈", "对话", "聊天", "talking", "speaking", "conversation"],
        ["狗", "小狗", "犬", "dog", "puppy"],
        ["猫", "小猫", "cat", "kitten"],
        ["海边", "海岸", "海滩", "沙滩", "beach", "seaside"],
        ["树林", "森林", "林间", "forest", "woods"],
        ["模糊", "虚焦", "失焦", "不清晰", "blurred", "blurry"],
        ["逆光", "背光", "backlit"],
        ["夜晚", "夜间", "晚上", "night"],
        ["夕阳", "日落", "落日", "sunset"],
        ["下雨", "雨天", "降雨", "rain", "raining"]
    ]
}
