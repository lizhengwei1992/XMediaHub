import Foundation
import Combine
import CryptoKit
import Darwin

struct EnrichmentSource: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var macRoot: String
    var workerRoot: String? = nil
    var enabled = true
}
struct EnrichmentProfile: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var adapter = "openai_compatible"
    var endpoint = ""
    var model = ""
    var credentialEnv = ""
    var locality = "local"
    var capabilities = ["vision"]
    var allowMediaUpload = false
}
struct EnrichmentRoutes: Codable, Equatable {
    var vision: String? = nil
    var text: String? = nil
    var embedding: String? = nil
    subscript(_ key: String) -> String? {
        get { switch key { case "vision": return vision; case "text": return text; case "embedding": return embedding; default: return nil } }
        set { switch key { case "vision": vision = newValue; case "text": text = newValue; case "embedding": embedding = newValue; default: break } }
    }
}
struct EnrichmentRuntime: Codable, Equatable {
    var executionEnabled = false
    var derivedRoot = ""
    var sharedLeasePath = ""
    var gpuConcurrency = 1
    init() {}
    private enum CodingKeys: String, CodingKey { case executionEnabled, derivedRoot, sharedLeasePath, gpuConcurrency }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        executionEnabled = try c.decodeIfPresent(Bool.self, forKey: .executionEnabled) ?? false
        derivedRoot = try c.decodeIfPresent(String.self, forKey: .derivedRoot) ?? ""
        sharedLeasePath = try c.decodeIfPresent(String.self, forKey: .sharedLeasePath) ?? ""
        gpuConcurrency = try c.decodeIfPresent(Int.self, forKey: .gpuConcurrency) ?? 1
    }
}
struct EnrichmentUserGroup: Codable, Equatable, Identifiable {
    var id: String
    var kind: String
    var name: String
    var aliases: [String] = []
    var positiveTerms: [String] = []
    var negativeTerms: [String] = []
    init(id: String, kind: String, name: String) { self.id = id; self.kind = kind; self.name = name }
    private enum CodingKeys: String, CodingKey { case id, kind, name, aliases, positiveTerms, negativeTerms }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); kind = try c.decode(String.self, forKey: .kind); name = try c.decode(String.self, forKey: .name)
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        positiveTerms = try c.decodeIfPresent([String].self, forKey: .positiveTerms) ?? []
        negativeTerms = try c.decodeIfPresent([String].self, forKey: .negativeTerms) ?? []
    }
}
struct EnrichmentClustering: Codable, Equatable {
    var personSimilarity = 0.6
    var sceneSimilarity = 0.75
    var customSceneLabels: [String] = []
    var constraints: [LibraryJSONValue] = []
    var userGroups: [EnrichmentUserGroup] = []
    init() {}
    private enum CodingKeys: String, CodingKey { case personSimilarity, sceneSimilarity, customSceneLabels, constraints, userGroups }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        personSimilarity = try c.decodeIfPresent(Double.self, forKey: .personSimilarity) ?? 0.6
        sceneSimilarity = try c.decodeIfPresent(Double.self, forKey: .sceneSimilarity) ?? 0.75
        customSceneLabels = try c.decodeIfPresent([String].self, forKey: .customSceneLabels) ?? []
        constraints = try c.decodeIfPresent([LibraryJSONValue].self, forKey: .constraints) ?? []
        userGroups = try c.decodeIfPresent([EnrichmentUserGroup].self, forKey: .userGroups) ?? []
    }
}
struct EnrichmentSettings: Codable, Equatable {
    static let formatName = "xmediahub.enrichment-settings.v1"
    var format = Self.formatName
    var sources: [EnrichmentSource] = []
    var profiles: [EnrichmentProfile] = []
    var routes = EnrichmentRoutes()
    var tools: [String: String] = [:]
    var runtime = EnrichmentRuntime()
    var clustering = EnrichmentClustering()
    init() {}
    private enum CodingKeys: String, CodingKey { case format, sources, profiles, routes, tools, runtime, clustering }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        sources = try c.decodeIfPresent([EnrichmentSource].self, forKey: .sources) ?? []
        profiles = try c.decodeIfPresent([EnrichmentProfile].self, forKey: .profiles) ?? []
        routes = try c.decodeIfPresent(EnrichmentRoutes.self, forKey: .routes) ?? .init()
        tools = try c.decodeIfPresent([String: String].self, forKey: .tools) ?? [:]
        runtime = try c.decodeIfPresent(EnrichmentRuntime.self, forKey: .runtime) ?? .init()
        clustering = try c.decodeIfPresent(EnrichmentClustering.self, forKey: .clustering) ?? .init()
    }
    static var configURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XmediaHub", isDirectory: true).appendingPathComponent("enrichment-settings.json")
    }
    static func trim(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Pure lexical path handling: deliberately never resolves symlinks or probes NAS.
    static func path(_ raw: String, optional: Bool = false) throws -> String {
        let value = trim(raw)
        if optional && value.isEmpty { return "" }
        guard value.hasPrefix("/"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw EnrichmentSettingsError("目录须填写绝对路径。") }
        var components: [String] = []
        for item in value.split(separator: "/") {
            if item == "." { continue }
            if item == ".." { if !components.isEmpty { components.removeLast() }; continue }
            components.append(String(item))
        }
        let normalized = "/" + components.joined(separator: "/")
        guard normalized != "/", normalized.hasPrefix("/") else { throw EnrichmentSettingsError("不能把磁盘根目录登记为素材或输出目录。") }
        return normalized
    }
    static func overlaps(_ first: String, _ second: String) -> Bool {
        first == second || first.hasPrefix(second + "/") || second.hasPrefix(first + "/")
    }
    static func terms(_ text: String) -> [String] {
        var seen: Set<String> = []
        return text.components(separatedBy: CharacterSet(charactersIn: ",，\n")).map(trim).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    mutating func addSources(paths: [String]) throws -> Int {
        var next = sources; var skipped = 0
        for value in paths {
            let root = try Self.path(value)
            let normalized = try next.map { try Self.path($0.macRoot) }
            if normalized.contains(root) { skipped += 1; continue }
            guard !normalized.contains(where: { Self.overlaps($0, root) }) else { throw EnrichmentSettingsError("所选目录与已有来源存在父子重叠。请只保留一个范围；本次未添加任何目录。") }
            let id = "source-" + SHA256.hash(data: Data(root.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            next.append(.init(id: id, name: URL(fileURLWithPath: root).lastPathComponent, macRoot: root))
        }
        sources = next
        return skipped
    }
    func normalized() throws -> Self {
        var result = self
        for i in result.sources.indices {
            result.sources[i].name = Self.trim(result.sources[i].name)
            result.sources[i].macRoot = try Self.path(result.sources[i].macRoot)
            let worker = try Self.path(result.sources[i].workerRoot ?? "", optional: true)
            result.sources[i].workerRoot = worker.isEmpty ? nil : worker
        }
        for i in result.profiles.indices {
            result.profiles[i].name = Self.trim(result.profiles[i].name)
            result.profiles[i].endpoint = Self.trim(result.profiles[i].endpoint)
            result.profiles[i].model = Self.trim(result.profiles[i].model)
            result.profiles[i].credentialEnv = Self.trim(result.profiles[i].credentialEnv)
        }
        for key in ["vision", "text", "embedding"] { if let value = result.routes[key] { let v = Self.trim(value); result.routes[key] = v.isEmpty ? nil : v } }
        for key in ["exiftool", "ffmpeg", "ffprobe", "visionExecutable", "speechModelDir", "faceModelDir"] {
            if let value = result.tools[key] { result.tools[key] = Self.trim(value) }
        }
        result.runtime.derivedRoot = try Self.path(result.runtime.derivedRoot, optional: true)
        result.runtime.sharedLeasePath = try Self.path(result.runtime.sharedLeasePath, optional: true)
        result.clustering.customSceneLabels = Self.terms(result.clustering.customSceneLabels.joined(separator: "\n"))
        for i in result.clustering.userGroups.indices {
            result.clustering.userGroups[i].name = Self.trim(result.clustering.userGroups[i].name)
            result.clustering.userGroups[i].aliases = Self.terms(result.clustering.userGroups[i].aliases.joined(separator: "\n"))
            result.clustering.userGroups[i].positiveTerms = Self.terms(result.clustering.userGroups[i].positiveTerms.joined(separator: "\n"))
            result.clustering.userGroups[i].negativeTerms = Self.terms(result.clustering.userGroups[i].negativeTerms.joined(separator: "\n"))
        }
        try result.validate()
        return result
    }
    func validate() throws {
        func require(_ condition: Bool, _ message: String) throws { if !condition { throw EnrichmentSettingsError(message) } }
        func ids(_ values: [String]) throws { try require(Set(values).count == values.count && values.allSatisfy { $0.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$", options: .regularExpression) != nil }, "配置 ID 须唯一，且仅使用字母、数字、横线或下划线。") }
        func label(_ name: String) -> Bool { !Self.trim(name).isEmpty && name.count <= 160 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
        try require(format == Self.formatName, "暂不支持此理解设置版本，原文件保持不变。")
        try ids(sources.map(\.id)); try ids(profiles.map(\.id)); try ids(clustering.userGroups.map(\.id))
        for s in sources { try require(label(s.name), "请填写来源名称。") }
        for roots in [try sources.map { try Self.path($0.macRoot) }, try sources.compactMap { $0.workerRoot }.filter { !Self.trim($0).isEmpty }.map { try Self.path($0) }] {
            for i in roots.indices { for j in roots.indices where j > i { try require(!Self.overlaps(roots[i], roots[j]), "来源目录重复或存在父子重叠，请调整 Mac / 执行节点路径。") } }
        }
        for p in profiles {
            try require(label(p.name) && p.model.range(of: "^[A-Za-z0-9][A-Za-z0-9._/-]{0,159}$", options: .regularExpression) != nil, "请填写配置名称与有效的模型 ID（字母、数字、点、横线、下划线或斜杠）。")
            try require(["openai_compatible", "gemini"].contains(p.adapter) && ["local", "cloud"].contains(p.locality), "模型适配器或运行位置无效。")
            guard let url = URLComponents(string: p.endpoint) else { throw EnrichmentSettingsError("模型服务地址格式无效。") }
            try require(["http", "https"].contains(url.scheme ?? "") && url.host?.isEmpty == false && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil && p.endpoint.count <= 2048 && !p.endpoint.contains("\\") && !url.percentEncodedPath.contains("%") && !url.path.split(separator: "/").contains("..") && !p.endpoint.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains), "服务地址须为 HTTP(S) 地址，不得内嵌密钥、用户信息或查询参数。")
            if let port = url.port { try require((1...65535).contains(port), "服务端口无效。") }
            let host = (url.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
            let address = Self.addressKind(host)
            try require(host.range(of: "^[A-Za-z0-9.:-]+$", options: .regularExpression) != nil, "服务主机名无效。")
            if p.locality == "local" { try require(address.loopback, "本地模型请使用执行节点的字面回环地址，如 127.0.0.1 或 ::1；不会在保存时连接。") }
            else { try require(url.scheme == "https" && host != "localhost" && !address.privateAddress, "云端模型须使用公开 HTTPS 服务地址。") }
            let apiPath = url.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            try require(apiPath.hasSuffix("/v1") || apiPath.hasSuffix("/v1beta"), "请填写 API 版本根地址，例如 /v1 或 /v1beta，而不是请求操作路径。")
            if p.adapter == "gemini" {
                let model = p.model.hasPrefix("models/") ? String(p.model.dropFirst(7)) : p.model
                try require(!model.contains("/"), "Gemini 模型 ID 格式无效。")
                if p.locality == "cloud" { try require(host == "generativelanguage.googleapis.com" && apiPath == "/v1beta", "Gemini 云端地址请使用 https://generativelanguage.googleapis.com/v1beta。") }
            }
            try require(p.credentialEnv.isEmpty || p.credentialEnv.range(of: "^[A-Za-z_][A-Za-z0-9_]{0,127}$", options: .regularExpression) != nil, "凭据字段只接受环境变量名，不接受 API Key。")
            try require(p.locality != "cloud" || !p.credentialEnv.isEmpty, "云端模型请填写凭据环境变量名；这里不会读取密钥。")
            try require(!p.capabilities.isEmpty && Set(p.capabilities).count == p.capabilities.count && p.capabilities.allSatisfy { ["vision", "text", "embedding"].contains($0) }, "至少选择一项模型能力，且不能重复。")
        }
        let byID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        for role in ["vision", "text", "embedding"] { if let id = routes[role] { try require(byID[id]?.capabilities.contains(role) == true, "默认路由指向不存在或不支持该能力的模型。") } }
        for (key, value) in tools {
            try require(!key.isEmpty && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), "工具配置包含无效字符。")
            if ["speechModelDir", "faceModelDir"].contains(key) { _ = try Self.path(value, optional: true) }
            if ["exiftool", "ffmpeg", "ffprobe", "visionExecutable"].contains(key), !value.isEmpty {
                try require(value.hasPrefix("/") || value.range(of: "^[A-Za-z0-9_.+-]+$", options: .regularExpression) != nil, "工具请填可执行文件路径或命令名，不要附加 shell 命令参数。")
            }
        }
        _ = try Self.path(runtime.derivedRoot, optional: true); _ = try Self.path(runtime.sharedLeasePath, optional: true)
        try require(runtime.gpuConcurrency == 1, "当前仅支持 GPU 并发 1，避免与其他任务争用。")
        try require(clustering.personSimilarity.isFinite && (0...1).contains(clustering.personSimilarity) && clustering.sceneSimilarity.isFinite && (0...1).contains(clustering.sceneSimilarity), "相似度阈值须在 0–1 之间。")
        for group in clustering.userGroups { try require(["person", "scene"].contains(group.kind) && label(group.name), "人物 / 场景定义须有有效类型和名称。") }
    }
    private static func addressKind(_ host: String) -> (loopback: Bool, privateAddress: Bool) {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let b = withUnsafeBytes(of: v4) { Array($0) }
            let loopback = b[0] == 127
            let reserved = b[0] == 0 || b[0] == 10 || loopback || b[0] >= 224 || (b[0] == 169 && b[1] == 254) || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168) || (b[0] == 100 && (64...127).contains(b[1])) || (b[0] == 192 && b[1] == 0) || (b[0] == 198 && (b[1] == 18 || b[1] == 19 || b[1] == 51)) || (b[0] == 203 && b[1] == 0 && b[2] == 113)
            return (loopback, reserved)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            let loopback = b.dropLast().allSatisfy { $0 == 0 } && b.last == 1
            let reserved = loopback || b.allSatisfy { $0 == 0 } || b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80) || b[0] == 0xff || (b[0] == 0x20 && b[1] == 1 && b[2] == 0x0d && b[3] == 0xb8)
            return (loopback, reserved)
        }
        return (false, false)
    }
}

struct EnrichmentSettingsError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Local settings only. Unknown fields survive saves; arrays merge by stable ID.
/// No source paths, environment credentials or remote endpoints are opened here.
struct EnrichmentSettingsDocument {
    let url: URL
    private(set) var settings: EnrichmentSettings
    private var raw: [String: LibraryJSONValue]
    private var original: Data?
    init(url: URL = EnrichmentSettings.configURL) throws {
        self.url = url
        original = try Self.read(url)
        if let original {
            raw = try JSONDecoder().decode([String: LibraryJSONValue].self, from: original)
            settings = try JSONDecoder().decode(EnrichmentSettings.self, from: original)
            try settings.validate()
        } else { raw = [:]; settings = .init() }
    }
    mutating func save(_ edited: EnrichmentSettings) throws {
        let normalized = try edited.normalized()
        let encoded = try JSONDecoder().decode([String: LibraryJSONValue].self, from: JSONEncoder().encode(normalized))
        let next = Self.merge(raw, encoded)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(next)
        try Self.checkNoSymlink(url)
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else { throw EnrichmentSettingsError("理解设置只能保存在本机磁盘。") }
        let lockURL = parent.appendingPathComponent(".enrichment-settings.lock")
        let lock = Darwin.open(lockURL.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw EnrichmentSettingsError("无法取得配置保存锁。") }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw EnrichmentSettingsError("其他任务正在保存配置，请稍后重新读取。") }
        defer { flock(lock, LOCK_UN) }
        guard try Self.read(url) == original else { throw EnrichmentSettingsError("设置已被其他任务更新。请重新读取，避免覆盖更新。") }
        let temporary = parent.appendingPathComponent(".enrichment-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw EnrichmentSettingsError("无法创建私有设置文件。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data); try handle.synchronize()
        guard try Self.read(url) == original else { throw EnrichmentSettingsError("设置刚被外部任务更新，请重新读取后保存。") }
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw EnrichmentSettingsError("保存失败，原设置保持不变。") }
        original = data; raw = next; settings = normalized
    }
    private static func merge(_ old: [String: LibraryJSONValue], _ new: [String: LibraryJSONValue]) -> [String: LibraryJSONValue] {
        var result = old
        func object(_ key: String, known: [String]) {
            var value = old[key]?.object ?? [:]
            for name in known { value.removeValue(forKey: name) }
            for (name, item) in new[key]?.object ?? [:] { value[name] = item }
            result[key] = .object(value)
        }
        func rows(_ previous: LibraryJSONValue?, _ replacement: LibraryJSONValue?, known: [String]) -> LibraryJSONValue {
            guard case .array(let added) = replacement else { return .array([]) }
            let prior: [LibraryJSONValue]; if case .array(let a) = previous { prior = a } else { prior = [] }
            return .array(added.map { item in
                guard let value = item.object else { return item }
                var existing = prior.first { $0.object?["id"] == value["id"] }?.object ?? [:]
                for name in known { existing.removeValue(forKey: name) }
                for (name, field) in value { existing[name] = field }
                return .object(existing)
            })
        }
        result["format"] = new["format"]
        result["sources"] = rows(old["sources"], new["sources"], known: ["id","name","macRoot","workerRoot","enabled"])
        result["profiles"] = rows(old["profiles"], new["profiles"], known: ["id","name","adapter","endpoint","model","credentialEnv","locality","capabilities","allowMediaUpload"])
        object("routes", known: ["vision","text","embedding"])
        object("runtime", known: ["executionEnabled","derivedRoot","sharedLeasePath","gpuConcurrency"])
        object("tools", known: ["exiftool","ffmpeg","ffprobe","visionExecutable","speechModelDir","faceModelDir"])
        object("clustering", known: ["personSimilarity","sceneSimilarity","customSceneLabels","constraints","userGroups"])
        var clustering = result["clustering"]?.object ?? [:]
        clustering["userGroups"] = rows(old["clustering"]?.object?["userGroups"], new["clustering"]?.object?["userGroups"], known: ["id","kind","name","aliases","positiveTerms","negativeTerms"])
        result["clustering"] = .object(clustering)
        return result
    }
    private static func checkNoSymlink(_ url: URL) throws {
        var current = url.standardizedFileURL
        while current.path != "/" {
            if let type = try? FileManager.default.attributesOfItem(atPath: current.path)[.type], type as? FileAttributeType == .typeSymbolicLink { throw EnrichmentSettingsError("设置文件路径不能经过符号链接。") }
            current.deleteLastPathComponent()
        }
    }
    private static func read(_ url: URL) throws -> Data? {
        try checkNoSymlink(url)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 { if errno == ENOENT { return nil }; throw EnrichmentSettingsError("无法读取本机理解设置。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 1_048_576 else { throw EnrichmentSettingsError("理解设置必须是小于 1 MiB 的普通 JSON 文件。") }
        return try handle.readToEnd() ?? Data()
    }
}

@MainActor
final class EnrichmentSettingsModel: ObservableObject {
    @Published var value = EnrichmentSettings()
    @Published private(set) var message: String?
    @Published private(set) var error: String?
    private var document: EnrichmentSettingsDocument?
    private var attemptedLoad = false
    let url: URL
    init(url: URL = EnrichmentSettings.configURL) { self.url = url }
    func loadIfNeeded() { if !attemptedLoad { load() } }
    func load() {
        attemptedLoad = true
        do { let next = try EnrichmentSettingsDocument(url: url); document = next; value = next.settings; error = nil; message = nil }
        catch { document = nil; self.error = safe(error); message = nil }
    }
    func save() {
        guard var doc = document else { error = "请先重新读取设置。"; return }
        do { try doc.save(value); document = doc; value = doc.settings; error = nil; message = "理解设置已保存。目录仅登记，未扫描素材或启动任务。" }
        catch { self.error = safe(error); message = nil }
    }
    func addSources(_ paths: [String]) {
        do { let skipped = try value.addSources(paths: paths); error = nil; message = skipped > 0 ? "目录已加入待保存设置，跳过 \(skipped) 个重复目录。" : "目录已加入待保存设置，尚未扫描或分析。" }
        catch { self.error = safe(error); message = nil }
    }
    func removeProfile(_ id: String) {
        value.profiles.removeAll { $0.id == id }
        for role in ["vision", "text", "embedding"] where value.routes[role] == id { value.routes[role] = nil }
    }
    private func safe(_ error: Error) -> String { (error as? EnrichmentSettingsError)?.message ?? "无法读取或保存理解设置。请检查 JSON 格式与本机文件权限，原文件保持不变。" }
}
