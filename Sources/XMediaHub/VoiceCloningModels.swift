import Foundation
import CryptoKit

struct VoiceCloningManifest: Codable, Equatable, Sendable {
    struct Coverage: Codable, Equatable, Sendable {
        let videoCount: Int
        let analyzedSeconds: Double
        let description: String
    }
    struct Source: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let relativePath: String
        let fileSize: Int64
        let durationMs: Int
    }
    struct Group: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let sampleIDs: [String]
    }
    struct Quality: Codable, Equatable, Sendable {
        let tier: String
        let reasons: [String]
        let metrics: [String: Double]
        let overlap: String
        let method: String
        var singleSpeaker: String? = nil
        var isCleanSingleSpeakerCandidate: Bool {
            tier == "good" && overlap == "not_detected" && singleSpeaker == "supported"
        }
        var singleSpeakerLabel: String {
            switch singleSpeaker {
            case "supported": return "模型支持单人说话，仍需试听"
            case "multiple": return "可能有多位说话人"
            default: return "单人说话尚未确认"
            }
        }
        var label: String {
            switch tier {
            case "good": return "自动评估较好"
            case "poor": return "质量较低"
            default: return "建议复听"
            }
        }
        var overlapLabel: String {
            switch overlap {
            case "detected": return "检测到重叠人声"
            case "not_detected": return "未检出重叠，仍需试听"
            default: return "重叠人声尚未确认"
            }
        }
    }
    struct Recognition: Codable, Equatable, Sendable {
        let status: String
        let personID: String?
        let personName: String?
        let score: Double
        let margin: Double
        let referenceCount: Int
        let referenceSetID: String
        let method: String
        let reasons: [String]

        func validate() throws {
            guard ["matched", "suggested", "unknown"].contains(status),
                  score.isFinite, (-1...1).contains(score), margin.isFinite, (-2...2).contains(margin),
                  referenceCount >= 0, !referenceSetID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !method.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw VoiceCloningError.invalidManifest }
            if status == "unknown" {
                guard personID == nil, personName == nil else { throw VoiceCloningError.invalidManifest }
            } else {
                guard let personID, !personID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      referenceCount > 0 else { throw VoiceCloningError.invalidManifest }
                if let personName, personName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw VoiceCloningError.invalidManifest
                }
            }
        }
    }
    struct Sample: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let sourceID: String
        let startMs: Int
        let endMs: Int
        let audioRelativePath: String
        let transcript: String?
        var quality: Quality
        var audioSHA256: String? = nil
        var recognition: Recognition? = nil
        var seconds: Double { Double(endMs - startMs) / 1000 }

        /// Older clients omitted the single-speaker assessment when saving a batch.
        /// Only fill this missing field for the identical, hash-bound recording.
        func canRefresh(with incoming: Self) -> Bool {
            if self == incoming { return true }
            guard audioSHA256 != nil, quality.singleSpeaker == nil,
                  let assessment = incoming.quality.singleSpeaker else { return false }
            var upgraded = self
            upgraded.quality.singleSpeaker = assessment
            return upgraded == incoming
        }
    }
    let format: String
    let batchID: String
    let createdAt: String
    let title: String
    let sourceLabel: String
    let method: String
    let coverage: Coverage
    let sources: [Source]
    let groups: [Group]
    let samples: [Sample]
    var cloneDemoManifestRelativePath: String? = nil

    func validate() throws {
        guard format == "xmediahub.voice-seeds.v1", !batchID.isEmpty, !method.isEmpty,
              coverage.videoCount >= 0, coverage.analyzedSeconds.isFinite, coverage.analyzedSeconds >= 0,
              Int(exactly: (coverage.analyzedSeconds / 60).rounded(.down)) != nil,
              Set(sources.map(\.id)).count == sources.count,
              Set(samples.map(\.id)).count == samples.count,
              Set(groups.map(\.id)).count == groups.count else { throw VoiceCloningError.invalidManifest }
        if let path = cloneDemoManifestRelativePath { try VoiceCloningPaths.validateRelative(path) }
        let sourceMap = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        for source in sources {
            guard !source.id.isEmpty, source.fileSize > 0, source.durationMs > 0 else { throw VoiceCloningError.invalidManifest }
            try VoiceCloningPaths.validateRelative(source.relativePath)
        }
        for sample in samples {
            guard !sample.id.isEmpty, let source = sourceMap[sample.sourceID], sample.startMs >= 0,
                  sample.endMs > sample.startMs, sample.endMs <= source.durationMs,
                  ["good", "review", "poor"].contains(sample.quality.tier),
                  ["unknown", "detected", "not_detected"].contains(sample.quality.overlap),
                  sample.quality.singleSpeaker.map({ ["supported", "multiple", "unknown"].contains($0) }) ?? true,
                  !sample.quality.method.isEmpty, sample.quality.metrics.values.allSatisfy(\.isFinite) else {
                throw VoiceCloningError.invalidManifest
            }
            try VoiceCloningPaths.validateRelative(sample.audioRelativePath)
            try sample.recognition?.validate()
            if let hash = sample.audioSHA256 {
                guard hash.count == 64, hash.unicodeScalars.allSatisfy({ "0123456789abcdefABCDEF".unicodeScalars.contains($0) }) else {
                    throw VoiceCloningError.invalidManifest
                }
            }
        }
        let members = groups.flatMap(\.sampleIDs)
        guard groups.allSatisfy({ !$0.id.isEmpty && !$0.sampleIDs.isEmpty }),
              members.count == Set(members).count,
              Set(members) == Set(samples.map(\.id)) else { throw VoiceCloningError.invalidManifest }
    }
}

struct VoiceCloneDemoManifest: Codable, Equatable, Sendable {
    struct Demo: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let personID: String
        let personName: String
        let text: String
        let audioRelativePath: String
        let audioSHA256: String
        let durationSeconds: Double
        let referenceSampleIDs: [String]
    }
    let format: String
    let libraryID: String
    let createdAt: String
    let model: String
    let referenceSetID: String
    let demos: [Demo]

    func validate() throws {
        guard format == "xmediahub.voice-clone-demos.v1", !libraryID.isEmpty, !model.isEmpty,
              !referenceSetID.isEmpty, !createdAt.isEmpty, !demos.isEmpty, demos.count <= 24,
              Set(demos.map(\.id)).count == demos.count else { throw VoiceCloningError.invalidManifest }
        for demo in demos {
            guard [demo.id, demo.personID, demo.personName, demo.text].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  demo.durationSeconds.isFinite, demo.durationSeconds > 0, demo.durationSeconds <= 300,
                  !demo.referenceSampleIDs.isEmpty, demo.referenceSampleIDs.allSatisfy({ !$0.isEmpty }),
                  Set(demo.referenceSampleIDs).count == demo.referenceSampleIDs.count,
                  VoiceCloningPaths.isSHA256(demo.audioSHA256) else { throw VoiceCloningError.invalidManifest }
            try VoiceCloningPaths.validateRelative(demo.audioRelativePath)
        }
    }
}

struct VoiceCloningConfiguration: Codable, Equatable, Sendable {
    let manifestPath: String
    let sourceRoot: String
    var libraryID: String? = nil
    func validate() throws {
        guard NSString(string: manifestPath).isAbsolutePath, NSString(string: sourceRoot).isAbsolutePath,
              !manifestPath.contains("\0"), !sourceRoot.contains("\0") else { throw VoiceCloningError.unsafePath }
    }
}

enum VoiceCloningError: LocalizedError {
    case invalidManifest, unsafePath, changedSample, missingLibrary, staleSource, missingSample, wrongLibrary
    var errorDescription: String? {
        switch self {
        case .invalidManifest: return "声音批次的格式、区间或质量记录无效。"
        case .unsafePath: return "声音文件路径不在所选来源目录内。"
        case .changedSample: return "相同样本 ID 对应的内容已变化，未覆盖已有标注。请导入新的样本版本。"
        case .missingLibrary: return "素材库尚未打开，请稍后重试。"
        case .staleSource: return "原视频大小与分析记录不一致，请重新核对素材版本。"
        case .missingSample: return "找不到声音样本，请检查 NAS 是否已挂载。"
        case .wrongLibrary: return "声音标注不属于当前素材库。"
        }
    }
}

enum VoiceCloningPaths {
    static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { "0123456789abcdefABCDEF".unicodeScalars.contains($0) }
    }
    static func validateRelative(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !NSString(string: path).isAbsolutePath, !path.contains("\\"), !path.contains("\0"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw VoiceCloningError.unsafePath }
    }
    /// Called off the main thread: resolving a mounted share may wait on the network.
    static func resolve(_ relative: String, root: URL) throws -> URL {
        try validateRelative(relative)
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        var result = base
        // Resolve each existing ancestor too: Foundation may leave a symlink in
        // place when the final leaf does not exist yet.
        for component in relative.split(separator: "/") {
            result = result.appendingPathComponent(String(component)).resolvingSymlinksInPath().standardizedFileURL
            guard result.path.hasPrefix(prefix) else { throw VoiceCloningError.unsafePath }
        }
        return result
    }
    static func source(_ sample: VoiceCloningManifest.Sample, batch: VoiceCloningBatch) throws -> URL {
        guard let source = batch.manifest.sources.first(where: { $0.id == sample.sourceID }) else { throw VoiceCloningError.invalidManifest }
        let url = try resolve(source.relativePath, root: URL(fileURLWithPath: batch.configuration.sourceRoot))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attrs[.size] as? NSNumber)?.int64Value == source.fileSize else { throw VoiceCloningError.staleSource }
        return url
    }
    static func audio(_ sample: VoiceCloningManifest.Sample, batch: VoiceCloningBatch) throws -> URL {
        let root = URL(fileURLWithPath: batch.configuration.manifestPath).deletingLastPathComponent()
        return try verifiedAudio(sample.audioRelativePath, hash: sample.audioSHA256, root: root)
    }
    static func demoAudio(_ demo: VoiceCloneDemoManifest.Demo, batch: VoiceCloningBatch) throws -> URL {
        let root = URL(fileURLWithPath: batch.configuration.manifestPath).deletingLastPathComponent()
        return try verifiedAudio(demo.audioRelativePath, hash: demo.audioSHA256, root: root)
    }
    private static func verifiedAudio(_ relative: String, hash: String?, root: URL) throws -> URL {
        let url = try resolve(relative, root: root)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { throw VoiceCloningError.missingSample }
        if let expected = hash {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var digest = SHA256()
            while let data = try input.read(upToCount: 1_048_576), !data.isEmpty { digest.update(data: data) }
            let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == expected.lowercased() else { throw VoiceCloningError.changedSample }
        }
        return url
    }
}

struct VoiceCloningBatch: Codable, Equatable, Identifiable, Sendable {
    var manifest: VoiceCloningManifest
    var configuration: VoiceCloningConfiguration
    var cloneDemos: VoiceCloneDemoManifest? = nil
    var id: String { manifest.batchID }
}

struct VoiceCloningReview: Codable, Equatable, Sendable {
    var personID: String?
    var personName: String?
    var isolated = false
    var ignored = false
    var updatedAt = Date()
}

struct VoiceCloningGroup: Identifiable {
    let id: String
    let personID: String?
    let title: String
    let samples: [VoiceCloningManifest.Sample]
    var identityStatus: VoiceCloningIdentityStatus = .unknown
    var suggestedPersonID: String? = nil
    var suggestedPersonName: String? = nil
}

enum VoiceCloningIdentityStatus: String, CaseIterable {
    case confirmed, matched, suggested, unknown
    var label: String {
        switch self {
        case .confirmed: return "人工确认"
        case .matched: return "机器匹配"
        case .suggested, .unknown: return "待确认"
        }
    }
    var needsReview: Bool { self == .suggested || self == .unknown }
    var reviewOrder: Int {
        switch self {
        case .suggested: return 0
        case .unknown: return 1
        case .matched: return 2
        case .confirmed: return 3
        }
    }
}

enum VoiceCloningFilter: String, CaseIterable, Identifiable {
    case pending, identified, clean, all, ignored
    var id: Self { self }
    var title: String {
        switch self {
        case .pending: return "待确认"
        case .identified: return "已识别"
        case .clean: return "单人优选"
        case .all: return "全部"
        case .ignored: return "已忽略"
        }
    }
}
