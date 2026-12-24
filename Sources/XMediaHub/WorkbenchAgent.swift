import Foundation
import Security

enum WorkbenchTool: String, Codable { case find_media, library_stats, prepare_creation, list_workflows }

struct WorkbenchIntent: Codable, Equatable {
    var tool: WorkbenchTool
    var text: String = ""
    var kind: String? = nil
    var withinPrevious: Bool = false
    var needsUnderstanding: Bool = false
    var ordinal: Int? = nil

    static func local(_ prompt: String) -> Self {
        let q = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let video = q.contains("视频") || q.contains("影片")
        let image = q.contains("照片") || q.contains("图片") || q.contains("相片")
        let kind: String? = video == image ? nil : (video ? "video" : "image")
        let followUps = ["只保留","只显示","只留","其中","上次","刚才","上面","里面","只看","这些"]
        let previous = followUps.contains(where: q.contains)
        if ["做成","制作","生成动画","做一集","做个","做一个"].contains(where: q.contains) {
            // Match the full ordinal. “第十二段” must never select “第一段”.
            let number = q.split(separator: "第", maxSplits: 1, omittingEmptySubsequences: false)
            let ordinal: Int?
            if number.count == 2 {
                let token = number[1].drop(while: \.isWhitespace).prefix { $0.isNumber || "一二三四五六七八九十百零".contains($0) }
                let digits = ["一","二","三","四","五","六","七","八","九","十","十一","十二"]
                ordinal = Int(token) ?? digits.firstIndex(of: String(token)).map { $0 + 1 } ?? 0
            } else { ordinal = nil }
            return .init(tool: .prepare_creation, ordinal: ordinal)
        }
        if ["创空间","能做什么","工作流"].contains(where: q.contains) { return .init(tool: .list_workflows) }
        let counts = ["多少","统计","概况","情况","几个","几张","几段"]
        let asksCount = counts.contains(where: q.contains)
        var term = q
        var noise = followUps + ["请帮我","帮我","全部","所有","找一下","找出","找到","查找","列出","展示","显示","给我","看看","把","找","的","视频","影片","片段","素材","照片","相片","图片","。","？","?","一下"]
        if asksCount {
            noise = ["当前资料库","当前素材库","资料库里","素材库里","资料库","素材库","当前","请","一共","共有","各有",
                     "有多少个","有多少张","有多少段","有多少","有几个","有几张","有几段","多少个","多少张","多少段"] + counts + noise
        }
        if image && video { noise += ["和","与","、"] }
        for word in noise { term = term.replacingOccurrences(of: word, with: " ") }
        term = term.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if asksCount && !previous && term.isEmpty { return .init(tool: .library_stats, kind: kind) }
        return .init(tool: .find_media, text: term, kind: kind,
                     withinPrevious: previous, needsUnderstanding: !term.isEmpty)
    }
}

struct WorkbenchModelConfig {
    var endpoint: URL
    var model: String
    var key: String
    static let defaultEndpoint = "https://api.deepseek.com/chat/completions"
    static let settings = "workbench.text."
    static func validEndpoint(_ value: String) -> URL? {
        guard let url = URL(string: value), let h = url.host, !h.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.scheme == "https" || (url.scheme == "http" && ["localhost","127.0.0.1","::1","[::1]"].contains(h)) else { return nil }
        return url
    }
    static func load() -> Self? {
        let defaults = UserDefaults.standard
        guard (defaults.string(forKey: settings + "mode") ?? "deepseek") != "offline" else { return nil }
        let mode = defaults.string(forKey: settings + "mode") ?? "deepseek"
        let address = mode == "deepseek" ? defaultEndpoint : defaults.string(forKey: settings + "endpoint") ?? ""
        guard let endpoint = validEndpoint(address) else { return nil }
        var model = defaults.string(forKey: settings + mode + ".model") ?? ""
        var key = WorkbenchCredential.read(address)
        if mode == "deepseek" {
            let file = LibraryAnalysisConnection.configURL.deletingLastPathComponent().appendingPathComponent("semantic-provider.json")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
               attrs[.type] as? FileAttributeType == .typeRegular, let permissions = attrs[.posixPermissions] as? Int,
               permissions & 0o077 == 0, let data = try? Data(contentsOf: file),
               let old = try? JSONSerialization.jsonObject(with: data) as? [String: String], old["provider"] == "deepseek" {
                if model.isEmpty { model = old["model"] ?? "" }
                if key.isEmpty { key = old["apiKey"] ?? "" }
            }
            if model.isEmpty { model = "deepseek-chat" }
            guard !key.isEmpty else { return nil }
        }
        guard !model.isEmpty else { return nil }
        return .init(endpoint: endpoint, model: model, key: key)
    }
}

enum WorkbenchCredential {
    private static func attributes(_ address: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "io.xmediahub.workbench.text", kSecAttrAccount as String: address]
    }
    static func read(_ address: String) -> String {
        var q = attributes(address)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let d = result as? Data else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
    static func save(_ value: String, address: String) throws {
        var q = attributes(address)
        let attr = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(q as CFDictionary, attr as CFDictionary)
        if status == errSecItemNotFound {
            q.merge(attr) { _, new in new }
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw HubError.message("钥匙串无法保存此密钥。") }
    }
}

private final class WorkbenchNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum WorkbenchRouter {
    static func plan(_ prompt: String, prior: [String], config: WorkbenchModelConfig) async throws -> WorkbenchIntent {
        let system = """
        你给本地多媒体库选择一个工具。只返回 JSON。可用 tool 为 find_media, library_stats, list_workflows, prepare_creation。
        格式 {"tool":"find_media","text":"","kind":null,"withinPrevious":false,"needsUnderstanding":false,"ordinal":null}。
        kind 只能取 image, video, null。text 是文件名、目录名、格式、日期或要查的画面/语音概念，不含命令、媒体大类或数量。
        需要推断画面、人物、动作、声音或转录时 needsUnderstanding=true。画面检索的 text 用空格分开独立的实质词，省略介词和连接词，例如“有儿童穿着红色衣服的照片”转换为“儿童 红色 衣服”。数量统计只限基础资料；若统计特定画面，走 find_media。
        追问限定刚才的结果时 withinPrevious=true。要求制作动画时 prepare_creation；明确说第几项时 ordinal 从1计数。不能提交任务或生成素材事实。
        """
        let input = try JSONSerialization.data(withJSONObject: ["priorQueries":Array(prior.suffix(3)), "query":prompt])
        var req = URLRequest(url: config.endpoint)
        req.httpMethod = "POST"; req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.key.isEmpty { req.setValue("Bearer " + config.key, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model":config.model, "max_tokens":400, "response_format":["type":"json_object"],
            "messages":[["role":"system","content":system],["role":"user","content":String(decoding:input,as:UTF8.self)]]
        ])
        let session = URLSession(configuration: .ephemeral, delegate: WorkbenchNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes,response) = try await session.data(for:req)
        guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 131072,
              let body = try JSONSerialization.jsonObject(with: bytes) as? [String:Any],
              let choice = (body["choices"] as? [[String:Any]])?.first,
              let message = choice["message"] as? [String:Any], let content = message["content"] as? String else { throw HubError.message("模型未返回可执行的查询。") }
        let intent = try JSONDecoder().decode(WorkbenchIntent.self, from: Data(content.utf8))
        guard intent.text.count <= 150, intent.kind.map({["image","video"].contains($0)}) ?? true,
              intent.ordinal.map({ (1...500).contains($0) }) ?? true else { throw HubError.message("模型返回的筛选条件无效。") }
        return intent
    }
}
