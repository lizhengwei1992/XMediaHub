import SwiftUI
import AppKit

private enum WorkbenchSetting: String, CaseIterable {
    case sources = "素材", understanding = "素材理解", models = "模型配置"
    var symbol: String { switch self { case .sources: return "folder"; case .understanding: return "square.stack.3d.up"; case .models: return "cpu" } }
}

struct WorkbenchSettingsView: View {
    @ObservedObject var catalog: WorkbenchCatalog
    let onDismiss: () -> Void
    @State private var tab = WorkbenchSetting.sources
    @State private var removing: CatalogSource?
    @StateObject private var models = EnrichmentSettingsModel()
    @AppStorage("workbench.cacheRoot") private var cache = ""
    @AppStorage("workbench.exportRoot") private var exports = ""
    @State private var localNotice = ""
    @State private var disabledFields = Set<String>()
    @State private var automatic = true
    @State private var policyError: String?
    @State private var expandedGroup = "capture"
    @State private var textMode = "deepseek"
    @State private var endpoint = ""
    @State private var modelName = ""
    @State private var replacementKey = ""
    private let groups = [("file","文件"),("technical","媒体格式"),("capture","拍摄信息"),("metadata","原始元数据"),("visual","画面"),("audio","声音"),("person","人物"),("summary","摘要")]

    var body: some View {
        HStack(spacing:0) {
            VStack(alignment:.leading,spacing:6) {
                Button(action:onDismiss) { Label("返回工作台",systemImage:"chevron.left") }.buttonStyle(.borderless)
                    .keyboardShortcut(.escape,modifiers:[]).padding(.bottom,25)
                Text("设置").font(.title2.weight(.semibold)).padding(.bottom,12)
                ForEach(WorkbenchSetting.allCases,id:\.self) { item in
                    Button {
                        tab = item; localNotice = ""
                    } label: {
                        Label(item.rawValue,systemImage:item.symbol).frame(maxWidth:.infinity,alignment:.leading)
                            .contentShape(Rectangle()).padding(10)
                            .background(item == tab ? Color.white.opacity(0.10) : .clear,in:RoundedRectangle(cornerRadius:8))
                    }.buttonStyle(.plain)
                }
                Spacer()
            }.padding(.horizontal,16).padding(.top,50).frame(width:196).background(Color(white:0.083))
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    Text(tab.rawValue).font(.system(size:29,weight:.semibold))
                    if catalog.busy { ProgressView("正在更新资料库…").controlSize(.small) }
                    if let e = catalog.error { Text(e).foregroundStyle(.orange) }
                    if let status = catalog.status, tab != .models { Text(status).foregroundStyle(.secondary) }
                    if let error = models.error, tab != .sources { Text(error).foregroundStyle(.orange) }
                    if !localNotice.isEmpty { Text(localNotice).foregroundStyle(.secondary) }
                    switch tab {
                    case .sources: sourceSettings
                    case .understanding: understanding
                    case .models: modelSettings
                    }
                }.padding(38).frame(maxWidth:840,alignment:.leading)
            }.id(tab).frame(maxWidth:.infinity)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(Color(red:0.052,green:0.061,blue:0.079))
        .onAppear {
            models.loadIfNeeded()
            loadFieldOptions()
            let mode = UserDefaults.standard.string(forKey:WorkbenchModelConfig.settings + "mode") ?? "deepseek"
            if mode == textMode { readModelFields() } else { textMode = mode }
        }
        .onChange(of:catalog.db?.url) { _,_ in localNotice = ""; loadFieldOptions() }
        .onChange(of:textMode) { _,_ in readModelFields() }
        .confirmationDialog("从资料库移除此来源？",isPresented:Binding(get:{removing != nil}, set:{if !$0 {removing=nil}}),presenting:removing) { source in
            Button("移除登记",role:.destructive) { Task { await catalog.remove(source) } }
            Button("取消",role:.cancel) {}
        } message: { _ in Text("原片仍保存在原目录。") }
    }

    private var sourceSettings: some View {
        VStack(alignment:.leading,spacing:18) {
            GroupBox {
                VStack(alignment:.leading,spacing:13) {
                    ForEach(catalog.sources) { source in
                        HStack {
                            Image(systemName:"externaldrive").foregroundStyle(.secondary)
                            VStack(alignment:.leading,spacing:3) {
                                Text(source.name).font(.body.weight(.medium))
                                Text(source.root.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            Spacer()
                            Button(role:.destructive) { removing = source } label:{ Image(systemName:"minus.circle") }.buttonStyle(.borderless)
                                .disabled(catalog.busy).accessibilityLabel("移除来源登记 " + source.name)
                        }
                    }
                    Divider()
                    HStack {
                        Button("添加来源…") {
                            let urls = pickFolders("选择要登记的来源",multiple:true)
                            if !urls.isEmpty { Task { await catalog.importFolders(urls,registerOnly:true) } }
                        }
                        Button("登记目录中的素材…") {
                            let urls = pickFolders("选择本轮登记的子目录",multiple:true)
                            if !urls.isEmpty { Task { await catalog.importFolders(urls) } }
                        }
                    }.disabled(catalog.busy || catalog.db == nil)
                    Text("添加来源只保存目录位置。选择“登记目录中的素材”后，才会读取基础信息与封面。").font(.callout).foregroundStyle(.secondary)
                }.padding(10)
            } label:{ Text("素材来源").font(.headline) }
            directoryRow("片段导出", value: exports, fallback: "每次选择", reset: { exports = "" }) {
                guard let u = pickFolders("选择片段导出目录").first, let db = catalog.db else { return }
                Task {
                    do {
                        let path = try await Task.detached { try db.validatedExportDirectory(u) }.value
                        guard catalog.db === db else { return }
                        exports = path.path
                        localNotice = "已设置片段导出目录。"
                    } catch { localNotice = error.localizedDescription }
                }
            }
            directoryRow("缩略图缓存", value: cache, fallback: "资料库默认位置", reset: { cache = "" }) {
                if let u = pickFolders("选择本机缓存目录").first?.standardizedFileURL.resolvingSymlinksInPath() {
                    guard (try? u.resourceValues(forKeys:[.volumeIsLocalKey]).volumeIsLocal) == true,
                          !catalog.sources.contains(where:{u.path == $0.root.path || u.path.hasPrefix($0.root.path + "/")}) else { localNotice = "请选择素材来源以外的本机缓存目录。"; return }
                    cache = u.path
                    localNotice = "新的封面将写入所选目录。"
                }
            }
        }
    }
    private var understanding: some View {
        VStack(alignment:.leading,spacing:18) {
            GroupBox {
                VStack(alignment:.leading,spacing:12) {
                    Text(catalog.db?.url.path ?? (catalog.error == nil ? "正在打开资料库" : "未打开资料库")).font(.callout.monospaced()).textSelection(.enabled)
                    HStack {
                        Button("新建资料库…") {
                            if let dir = pickFolders("选择新资料库的本机保存位置").first {
                                let url = dir.appendingPathComponent("Workspace-" + String(UUID().uuidString.prefix(8))).appendingPathComponent("catalog.sqlite")
                                Task { await catalog.switchLibrary(to:url, create:true) }
                            }
                        }
                        Button("打开已有索引…") {
                            let p = NSOpenPanel(); p.title = "选择本机的 XMediaHub 素材索引"; p.canChooseFiles=true; p.canChooseDirectories=false
                            if p.runModal() == .OK, let url = p.url { Task { await catalog.switchLibrary(to:url) } }
                        }
                        Button("备份素材索引…") {
                            let p = NSSavePanel(); p.nameFieldStringValue = "XMediaHub-" + String(UUID().uuidString.prefix(8)) + ".sqlite"
                            if p.runModal() == .OK, let url = p.url { Task { await catalog.backup(to:url) } }
                        }
                        .disabled(catalog.db == nil)
                    }.disabled(catalog.busy).controlSize(.small)
                    Text("备份包含索引与人物标注，不含原片、对话、导出列表和作品。").font(.caption).foregroundStyle(.secondary)
                }.padding(10)
            } label:{ Text("资料库存储").font(.headline) }
            GroupBox {
                VStack(alignment:.leading,spacing:14) {
                    Text("已有画面描述的图片 · \(catalog.understoodImages) / \(catalog.counts?.images ?? 0)").foregroundStyle(.secondary)
                    Text("在「素材库」选择目录，点「补充画面描述」检查并手动分析。新增素材不会自动分析，其他字段偏好用于后续采集计划。")
                        .font(.callout).foregroundStyle(.secondary)
                    if let policyError { Text(policyError).foregroundStyle(.orange) }
                    Divider()
                    ForEach(groups,id:\.0) { key,title in
                        let fields = LibraryPropertyRegistry.types.keys.filter{$0.hasPrefix(key + ".")}.sorted()
                        DisclosureGroup(isExpanded:Binding(get:{expandedGroup == key},set:{expandedGroup = $0 ? key : ""})) {
                            ForEach(fields,id:\.self) { field in
                                Toggle(isOn:Binding(get:{!disabledFields.contains(field)},set:{ selected in
                                    if selected {disabledFields.remove(field)} else {disabledFields.insert(field)}
                                    saveFieldOptions()
                                })) { Text(Self.fieldNames[field] ?? field).help(field) }.toggleStyle(.checkbox).disabled(catalog.db == nil || policyError != nil)
                                    .frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,2)
                            }.padding(.top,3)
                        } label:{
                            HStack { Text(title); Spacer(); Text("\(fields.filter{!disabledFields.contains($0)}.count) / \(fields.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                        }
                    }
                }.padding(10)
            } label:{ Text("采集属性").font(.headline) }
            Text("人物姓名请在「素材库 → 人物」中确认。下方是分类规则，不会为照片中的人脸指定姓名。")
                .font(.callout).foregroundStyle(.secondary)
            EnrichmentSettingsView(model:models).groups
            Button("保存分类规则") { models.save(); localNotice = models.message ?? "" }
        }
    }
    private var modelSettings: some View {
        VStack(alignment:.leading,spacing:18) {
            GroupBox {
                VStack(alignment:.leading,spacing:13) {
                    Picker("对话模型",selection:$textMode) {
                        Text("DeepSeek").tag("deepseek"); Text("自定义兼容 API").tag("custom"); Text("仅本地筛选").tag("offline")
                    }
                    if textMode != "offline" {
                        if textMode == "custom" { TextField("完整对话 API 地址",text:$endpoint) }
                        TextField("模型 ID",text:$modelName)
                        SecureField("替换 API Key（可留空）",text:$replacementKey)
                        Text("仅发送本轮问题及最近的追问上下文。自定义地址支持 HTTPS 或本机回环 HTTP。").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("保存对话模型") { saveTextModel() }
                }.padding(10)
            } label:{ Text("Agent 基础模型").font(.headline) }
            EnrichmentSettingsView(model:models).profiles
            EnrichmentSettingsView(model:models).routing
            Button("保存理解模型") { models.save(); localNotice = models.message ?? "" }
        }
    }
    private func readModelFields() {
        let d = UserDefaults.standard
        endpoint = textMode == "deepseek" ? WorkbenchModelConfig.defaultEndpoint : d.string(forKey:WorkbenchModelConfig.settings + "endpoint") ?? "http://127.0.0.1:8081/v1/chat/completions"
        modelName = d.string(forKey:WorkbenchModelConfig.settings + textMode + ".model") ?? ""
        if textMode == "deepseek", modelName.isEmpty {
            let existing = WorkspaceSettingsModel(); existing.load(); modelName = existing.textModel
        }
        replacementKey = ""
    }
    private func saveTextModel() {
        let d = UserDefaults.standard, base = WorkbenchModelConfig.settings
        if textMode != "offline" {
            guard WorkbenchModelConfig.validEndpoint(endpoint) != nil, !modelName.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                localNotice = "请检查模型名称和 API 地址。"; return
            }
            if !replacementKey.isEmpty {
                do { try WorkbenchCredential.save(replacementKey,address:endpoint) } catch { localNotice=error.localizedDescription; return }
            }
            if textMode == "custom" { d.set(endpoint,forKey:base + "endpoint") }
            d.set(modelName,forKey:base + textMode + ".model")
        }
        d.set(textMode,forKey:base + "mode"); replacementKey = ""; localNotice="对话模型已保存。"
    }
    private func directoryRow(_ title:String, value:String, fallback:String, reset:@escaping ()->Void, action:@escaping ()->Void) -> some View {
        HStack {
            VStack(alignment:.leading,spacing:5){ Text(title).font(.headline); Text(value.isEmpty ? fallback : value).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            Spacer()
            if !value.isEmpty {
                Button("重置") { reset(); localNotice = title + "已恢复为“" + fallback + "”。" }
                    .accessibilityLabel("重置" + title)
            }
            Button("选择…",action:action).disabled(catalog.busy || catalog.db == nil).accessibilityLabel("选择" + title + "目录")
        }.padding(16).background(.white.opacity(0.045),in:RoundedRectangle(cornerRadius:10))
    }
    private func pickFolders(_ title:String,multiple:Bool=false) -> [URL] {
        let p = NSOpenPanel(); p.title=title; p.canChooseDirectories=true; p.canChooseFiles=false; p.allowsMultipleSelection=multiple
        return p.runModal() == .OK ? p.urls : []
    }
    private var policyURL: URL? { catalog.db?.url.appendingPathExtension("policy.json") }
    private struct Policy: Codable { var disabled: Set<String>; var automatic: Bool }
    private func loadFieldOptions() {
        policyError = nil; disabledFields = []; automatic = true
        guard let url = policyURL, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let policy = try JSONDecoder().decode(Policy.self, from: Data(contentsOf: url))
            disabledFields = policy.disabled; automatic = policy.automatic
        } catch { policyError = "无法读取采集属性偏好。已保留原文件，请检查格式与权限。" }
    }
    private func saveFieldOptions() {
        guard let url=policyURL else{return}
        do { try JSONEncoder().encode(Policy(disabled:disabledFields,automatic:automatic)).write(to:url,options:.atomic) }
        catch { loadFieldOptions(); localNotice = "无法保存采集属性偏好，已恢复到上次保存的设置。" }
    }
    static let fieldNames = [
        "file.identity":"文件身份","metadata.raw":"原始标签","metadata.time_candidates":"时间候选","technical.container":"封装格式","technical.streams":"音视频流",
        "capture.time":"拍摄时间","capture.location":"拍摄位置","capture.device":"相机与镜头","capture.exposure":"曝光","capture.orientation":"方向",
        "capture.auxiliary":"辅助元数据","capture.motion_samples":"运动传感器","visual.description":"画面描述","visual.objects":"物体","visual.scenes":"场景",
        "visual.actions":"动作","visual.ocr":"可见文字","visual.labels":"画面标签","visual.saliency":"视觉显著区域","visual.spatial_relations":"空间关系",
        "visual.composition":"构图","visual.uncertainties":"不确定项","visual.quality":"画质","visual.color":"色彩","audio.transcript":"转录","audio.events":"声音事件",
        "audio.music":"音乐","audio.levels":"响度","audio.speech_activity":"人声活动","audio.transcript_detail":"带时间码的转录","person.face_detection":"人脸检测",
        "person.embedded_regions":"内嵌人物区域","person.body_pose":"身体姿态","person.cluster_membership":"人物归组","summary.evidence":"证据摘要"
    ]
}
