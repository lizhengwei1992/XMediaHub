import Foundation

struct CreationShot: Decodable, Identifiable {
    var shotId: String?
    var title: String = ""
    var english: String = ""
    var chinese: String = ""
    var prompt: String = ""
    var imageRelativePath: String?
    var videoRelativePath: String?
    var audioRelativePath: String?
    var speakerId: String?
    var voiceLabel: String?
    var durationSeconds: Double?
    var id: String { shotId.flatMap { $0.isEmpty ? nil : $0 } ?? (title + "|" + english + "|" + prompt) }
    var speakerLabel: String? {
        switch speakerId {
        case "child": return "孩子"
        case "adult": return "成人"
        default: return nil
        }
    }
    var durationLabel: String? {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0, durationSeconds <= 15 else { return nil }
        return String(format: "%.1f 秒", durationSeconds)
    }
    private enum CodingKeys: String, CodingKey {
        case shotId, title, english, chinese, prompt, imageRelativePath, videoRelativePath
        case audioRelativePath, speakerId, voiceLabel, durationSeconds
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        shotId = try values.decodeIfPresent(String.self, forKey: .shotId)
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? "分镜"
        english = try values.decodeIfPresent(String.self, forKey: .english) ?? ""
        chinese = try values.decodeIfPresent(String.self, forKey: .chinese) ?? ""
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        imageRelativePath = try values.decodeIfPresent(String.self, forKey: .imageRelativePath)
        videoRelativePath = try values.decodeIfPresent(String.self, forKey: .videoRelativePath)
        audioRelativePath = try values.decodeIfPresent(String.self, forKey: .audioRelativePath)
        speakerId = try values.decodeIfPresent(String.self, forKey: .speakerId)
        voiceLabel = try values.decodeIfPresent(String.self, forKey: .voiceLabel)
        durationSeconds = try values.decodeIfPresent(Double.self, forKey: .durationSeconds)
    }
}

struct CreationJob: Decodable {
    var id: String?
    var templateId: String?
    var state: String
    var stage: String?
    var message: String?
    var theme: String?
    var progress: Double?
    var shots: [CreationShot]?
    var finalVideoRelativePath: String?
    var outputRelativePath: String?
    var source: CreationSource?
    var learning: CreationLearning?
    var narrationNote: String?
    var audioNote: String?
    var generationMode: String?

    var isActive: Bool { ["queued", "running"].contains(state) }
    var isComplete: Bool { state == "succeeded" }
    var isLegacyDemo: Bool { templateId == "children-english-v1" && source == nil }
    var isSceneDialogueDemo: Bool { ["scene-dialogue-demo-v1", "scene-dialogue-v2"].contains(templateId ?? "") }
    var phaseIndex: Int {
        switch stage {
        case "queued", "selecting": return 0
        case "planning", "storyboard": return 1
        case "preparing", "stylizing", "images": return 2
        case "animating", "video": return 3
        case "composing", "compose", "restoring": return 4
        case "complete": return 5
        default: return -1
        }
    }
    static func decode(_ data: Data) throws -> CreationJob {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let job = try decoder.decode(CreationJob.self, from: data)
        guard ["idle", "queued", "running", "succeeded", "failed"].contains(job.state) else {
            throw CreationError.message("制作任务返回了无法识别的状态。")
        }
        return job
    }
}

/// Provenance is text only. Preview paths refer to isolated derived files on NAS.
struct CreationSource: Decodable {
    var assetId: String?
    var assetName: String?
    var relativePath: String?
    var startMs: Int64?
    var endMs: Int64?
    var previewRelativePath: String?
    var posterRelativePath: String?
    var reason: String?
    var coverageNote: String?

    var displayName: String {
        if let name = assetName, !name.isEmpty { return name }
        if let path = relativePath, !path.isEmpty { return (path as NSString).lastPathComponent }
        return "已选素材"
    }
    var rangeLabel: String {
        guard let startMs, let endMs, startMs >= 0, endMs > startMs else { return "时间范围待确认" }
        return "\(LibraryTarget.time(startMs)) – \(LibraryTarget.time(endMs))"
    }
    var durationLabel: String? {
        guard let startMs, let endMs, startMs >= 0, endMs > startMs else { return nil }
        return String(format: "%.1f 秒", Double(endMs - startMs) / 1000)
    }
}

struct CreationLearning: Decodable {
    var age: Int?
    var topic: String?
    var goal: String?

    var displayTopic: String? {
        guard let topic, !topic.isEmpty else { return nil }
        let names = ["bubbles": "吹泡泡", "toy_car": "玩具小车", "drawing": "一起画画",
                     "water": "水杯", "snack": "小点心", "ball": "玩球",
                     "greeting": "打招呼", "reading": "看绘本", "walking": "牵手散步"]
        return names[topic] ?? topic.replacingOccurrences(of: "_", with: " ")
    }
}

enum CreationError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

/// Machine-local connection only. No API key is read or transmitted by the App.
struct CreationConnection: Decodable, Sendable {
    let sshTarget: String
    let knownHosts: String
    let expectedHostname: String
    let remoteRunner: String
    let remoteConfig: String
    let remoteStatePath: String
    let localOutputRoot: String
    let remoteOutputRoot: String
    var directedRunner: String? = nil
    var directedConfig: String? = nil

    var supportsDirectedCreation: Bool { directedRunner != nil && directedConfig != nil }

    static var configURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XmediaHub/creation-connection.json")
    }
    static func load() throws -> CreationConnection? {
        guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
        let connection = try JSONDecoder().decode(Self.self, from: Data(contentsOf: configURL))
        let paths = [connection.knownHosts, connection.remoteRunner, connection.remoteConfig,
                     connection.remoteStatePath, connection.localOutputRoot, connection.remoteOutputRoot] +
                    [connection.directedRunner, connection.directedConfig].compactMap { $0 }
        guard paths.allSatisfy({ $0.hasPrefix("/") && $0 != "/" && !$0.contains("\0") && !$0.contains("\n") }),
              !connection.sshTarget.hasPrefix("-"), !connection.sshTarget.isEmpty,
              !connection.expectedHostname.isEmpty,
              [connection.sshTarget, connection.expectedHostname].allSatisfy({ !$0.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) }),
              FileManager.default.isReadableFile(atPath: connection.knownHosts) else {
            throw CreationError.message("制作连接配置无效，或已验证的主机密钥文件不可读。")
        }
        return connection
    }

    func forPlayback(root: String) -> Self {
        Self(sshTarget: sshTarget, knownHosts: knownHosts, expectedHostname: expectedHostname,
             remoteRunner: remoteRunner, remoteConfig: remoteConfig, remoteStatePath: remoteStatePath,
             localOutputRoot: root, remoteOutputRoot: remoteOutputRoot,
             directedRunner: directedRunner, directedConfig: directedConfig)
    }

    func mediaURL(_ relative: String) throws -> URL {
        try MediaPath.validate(relativePath: relative, root: URL(fileURLWithPath: localOutputRoot), requireSMB: true)
    }
}
