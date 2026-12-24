import Foundation

struct DirectedCreationInput: Codable, Equatable {
    let sourceID: String
    let assetID: String
    let versionID: String
    let relativePath: String
    let byteSize: Int64
    let modifiedAtMS: Int64
    let sampleDigest: String
    let startMS: Int64
    let endMS: Int64
}

struct DirectedCreationRequest: Codable, Equatable {
    let requestID: String
    let libraryID: String
    let inputs: [DirectedCreationInput]
    var protocolVersion = 2
    var workflowID = "children.scene-english"
    var outputFolder = ""

    static let folderError = "请在英语工坊的“作品位置”中填写至多 60 个字符，只能使用文字、数字、空格、横线和下划线。"
    static func validOutputFolder(_ folder: String) -> Bool {
        // Match creation_directed.validate_request before binding the immutable request ID.
        folder.unicodeScalars.count <= 60 && folder.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber: return true
            default: return $0 == " " || $0 == "-" || $0 == "_"
            }
        }
    }
}

struct DirectedCreationRecord: Codable, Identifiable, Equatable {
    var id: String { request.requestID }
    let request: DirectedCreationRequest
    var state: String
    var message: String
    var jobID: String?
    var finalVideoRelativePath: String?
    var localOutputRoot: String?
    let createdAt: Date

    var terminal: Bool { ["succeeded", "failed", "rejected"].contains(state) }
    var displayState: String {
        switch state {
        case "reconciling": return "正在核对"
        case "ready": return "等待重试"
        case "queued": return "已排队"
        case "running": return "制作中"
        case "succeeded": return "已完成"
        case "failed", "rejected": return "未完成"
        default: return "已保存"
        }
    }

    func finalURL() throws -> URL? {
        guard let localOutputRoot, let finalVideoRelativePath else { return nil }
        return try MediaPath.validate(relativePath: finalVideoRelativePath,
                                      root: URL(fileURLWithPath: localOutputRoot), requireSMB: true)
    }
}

struct DirectedCreationArchive {
    let directory: URL
    static var standard: Self {
        .init(directory: CreationConnection.configURL.deletingLastPathComponent()
            .appendingPathComponent("Directed Jobs", isDirectory: true))
    }
    func load() -> [DirectedCreationRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil && $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(DirectedCreationRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt > $1.createdAt }
    }
    func write(_ value: DirectedCreationRecord) throws {
        guard let uuid = UUID(uuidString: value.id) else { throw CreationError.message("制作请求编号无效。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(uuid.uuidString + ".json")
        try JSONEncoder().encode(value).write(to: file, options: [.atomic])
    }
}
