import Foundation
import Combine
import Darwin

enum WorkspaceSettingsError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Edits the existing local connection contracts without dropping deployment-owned fields.
struct WorkspaceSettingsDocument {
    enum Kind { case text, analysis, creation }
    let url: URL
    private(set) var values: [String: Any]
    private var original: Data?

    init(url: URL) throws {
        self.url = url
        original = try Self.read(url)
        if let original {
            guard let object = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw WorkspaceSettingsError.message("配置格式无法识别，原文件保持不变。")
            }
            values = object
        } else { values = [:] }
    }

    func string(_ key: String) -> String { values[key] as? String ?? "" }

    mutating func save(_ changes: [String: String], kind: Kind) throws {
        var next = values
        for (key, value) in changes { next[key] = value.trimmingCharacters(in: .whitespacesAndNewlines) }
        try Self.validate(next, kind: kind)
        let parent = url.deletingLastPathComponent()
        try Self.checkNoSymlink(url)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw WorkspaceSettingsError.message("连接配置只能保存在这台 Mac 上。")
        }
        guard try Self.read(url) == original else {
            throw WorkspaceSettingsError.message("配置已被其他任务更新。请重新读取后再保存，避免覆盖新设置。")
        }
        let data = try JSONSerialization.data(withJSONObject: next, options: [.prettyPrinted, .sortedKeys])
        // The secret is never briefly exposed in a default-permission temporary file.
        let temporary = parent.appendingPathComponent(".settings-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WorkspaceSettingsError.message("无法创建私有配置文件。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        // Recheck immediately before the atomic replacement; a deployment may run while editing.
        guard try Self.read(url) == original else {
            throw WorkspaceSettingsError.message("配置刚被其他任务更新，请重新读取后再保存。")
        }
        guard Darwin.rename(temporary.path, url.path) == 0 else {
            throw WorkspaceSettingsError.message("无法保存配置，原文件保持不变。")
        }
        original = data; values = next
    }

    static func validate(_ values: [String: Any], kind: Kind) throws {
        func string(_ key: String) -> String { values[key] as? String ?? "" }
        func path(_ key: String) throws {
            let value = string(key)
            guard value.hasPrefix("/"), value != "/", !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw WorkspaceSettingsError.message("路径必须是完整的绝对路径，且不能是磁盘根目录。")
            }
        }
        func ssh() throws {
            let target = string("sshTarget"), host = string("expectedHostname")
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "@._-:"))
            guard !target.isEmpty, !target.hasPrefix("-"), target.unicodeScalars.allSatisfy(allowed.contains),
                  !host.isEmpty, !host.hasPrefix("-"), host.unicodeScalars.allSatisfy(allowed.contains) else {
                throw WorkspaceSettingsError.message("SSH 目标请填写 user@host，主机名不能包含空格或命令。")
            }
            try path("knownHosts")
            guard FileManager.default.isReadableFile(atPath: string("knownHosts")),
                  (try? FileManager.default.attributesOfItem(atPath: string("knownHosts"))[.type]) as? FileAttributeType == .typeRegular else {
                throw WorkspaceSettingsError.message("请选择可读取的已验证 SSH 主机密钥文件。")
            }
        }
        switch kind {
        case .text:
            let key = string("apiKey"), model = string("model")
            guard string("provider") == "deepseek", !key.isEmpty, key.count <= 2048,
                  !key.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
                  !model.isEmpty, model.count <= 128,
                  !model.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else {
                throw WorkspaceSettingsError.message("请填写 DeepSeek 模型名称和有效的 API Key。")
            }
        case .analysis:
            for key in ["batchPath", "sourceRoot", "libraryPath"] { try path(key) }
            let keys = ["sshTarget", "knownHosts", "expectedHostname", "remoteBatchPath"]
            if keys.contains(where: { values[$0] != nil && !(values[$0] is NSNull) }) {
                guard keys.allSatisfy({ !string($0).isEmpty }) else {
                    throw WorkspaceSettingsError.message("SSH 分析连接的四项信息必须完整填写。")
                }
                try ssh(); try path("remoteBatchPath")
                let inbox = LibraryAnalysisConnection.configURL.deletingLastPathComponent().appendingPathComponent("Analysis Inbox").standardizedFileURL
                guard URL(fileURLWithPath: string("batchPath")).standardizedFileURL.deletingLastPathComponent() == inbox else {
                    throw WorkspaceSettingsError.message("分析结果应写入本机 Analysis Inbox，不能写到共享卷。")
                }
            }
        case .creation:
            try ssh()
            for key in ["remoteRunner", "remoteConfig", "remoteStatePath", "localOutputRoot", "remoteOutputRoot"] { try path(key) }
        }
    }

    private static func read(_ url: URL) throws -> Data? {
        try checkNoSymlink(url)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? Int ?? Int.max) <= 1_048_576 else {
            throw WorkspaceSettingsError.message("配置必须是本机的小型 JSON 文件。")
        }
        return try Data(contentsOf: url)
    }
    private static func checkNoSymlink(_ url: URL) throws {
        var current = url.standardizedFileURL
        while current.path != "/" {
            if let type = try? FileManager.default.attributesOfItem(atPath: current.path)[.type], type as? FileAttributeType == .typeSymbolicLink {
                throw WorkspaceSettingsError.message("配置路径不能经过符号链接。")
            }
            current.deleteLastPathComponent()
        }
    }
}

@MainActor
final class WorkspaceSettingsModel: ObservableObject {
    @Published var textModel = "deepseek-chat"
    @Published var replacementKey = ""
    @Published private(set) var hasTextKey = false
    @Published var analysisFields: [String: String] = [:]
    @Published var creationFields: [String: String] = [:]
    @Published private(set) var hasAnalysis = false
    @Published private(set) var hasCreation = false
    @Published private(set) var message: String?
    @Published private(set) var error: String?
    private var textDocument: WorkspaceSettingsDocument?
    private var analysisDocument: WorkspaceSettingsDocument?
    private var creationDocument: WorkspaceSettingsDocument?
    private static let analysisKeys = ["batchPath", "sourceRoot", "libraryPath", "sshTarget", "knownHosts", "expectedHostname", "remoteBatchPath"]
    private static let creationKeys = ["sshTarget", "knownHosts", "expectedHostname", "remoteRunner", "remoteConfig", "remoteStatePath", "localOutputRoot", "remoteOutputRoot"]

    var textConfigURL: URL { LibraryAnalysisConnection.configURL.deletingLastPathComponent().appendingPathComponent("semantic-provider.json") }

    func load() {
        error = nil; message = nil; replacementKey = ""
        textDocument = nil; analysisDocument = nil; creationDocument = nil
        hasTextKey = false; hasAnalysis = false; hasCreation = false
        analysisFields = [:]; creationFields = [:]
        do {
            textDocument = try WorkspaceSettingsDocument(url: textConfigURL)
            textModel = textDocument?.string("model").isEmpty == false ? textDocument!.string("model") : "deepseek-chat"
            hasTextKey = textDocument?.string("apiKey").isEmpty == false
            analysisDocument = try WorkspaceSettingsDocument(url: LibraryAnalysisConnection.configURL)
            creationDocument = try WorkspaceSettingsDocument(url: CreationConnection.configURL)
            hasAnalysis = analysisDocument?.values.isEmpty == false
            hasCreation = creationDocument?.values.isEmpty == false
            analysisFields = Dictionary(uniqueKeysWithValues: Self.analysisKeys.map { ($0, analysisDocument?.string($0) ?? "") })
            creationFields = Dictionary(uniqueKeysWithValues: Self.creationKeys.map { ($0, creationDocument?.string($0) ?? "") })
        } catch { self.error = safeError(error) }
    }

    func saveText() {
        guard var document = textDocument else { error = "请先重新读取配置。"; return }
        do {
            var changes = ["provider": "deepseek", "model": textModel]
            if !replacementKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { changes["apiKey"] = replacementKey }
            try document.save(changes, kind: .text)
            textDocument = document; hasTextKey = true; replacementKey = ""
            error = nil; message = "文字理解设置已保存，下次新请求生效。已有查询可能使用本地缓存。"
        } catch { self.error = safeError(error) }
    }
    func saveAnalysis() {
        guard var document = analysisDocument, hasAnalysis else { error = "分析连接尚未部署，现有配置不会被覆盖。"; return }
        do {
            let editable = ["sourceRoot", "sshTarget", "knownHosts", "expectedHostname", "remoteBatchPath"]
            var changes = Dictionary(uniqueKeysWithValues: editable.map { ($0, analysisFields[$0] ?? "") })
            // A local-only connection remains local-only rather than gaining empty optional SSH fields.
            if changes["sshTarget"]?.isEmpty != false {
                for key in ["sshTarget", "knownHosts", "expectedHostname", "remoteBatchPath"] where document.values[key] == nil { changes.removeValue(forKey: key) }
            }
            try document.save(changes, kind: .analysis); analysisDocument = document
            error = nil; message = "分析连接已保存，下次同步生效。保存设置不会启动分析或重新连接。"
        } catch { self.error = safeError(error) }
    }
    func saveCreation() {
        guard var document = creationDocument, hasCreation else { error = "生成节点尚未部署，现有配置不会被覆盖。"; return }
        do {
            let editable = ["sshTarget", "knownHosts", "expectedHostname", "localOutputRoot"]
            try document.save(Dictionary(uniqueKeysWithValues: editable.map { ($0, creationFields[$0] ?? "") }), kind: .creation)
            creationDocument = document
            error = nil; message = "生成连接已保存，下次读取任务状态时生效。远端任务与模型未重启。"
        } catch { self.error = safeError(error) }
    }
    private func safeError(_ error: Error) -> String {
        if let known = error as? WorkspaceSettingsError { return known.localizedDescription }
        return "无法读取或保存本机配置。请检查文件权限和 JSON 格式，原文件保持不变。"
    }
}
