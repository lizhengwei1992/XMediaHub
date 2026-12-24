import SwiftUI
import AppKit

/// Configuration-only editor. No connection tests, media reads or task submission.
struct EnrichmentSettingsView: View {
    @ObservedObject var model: EnrichmentSettingsModel
    private let roles = [("vision", "画面理解"), ("text", "文字整理"), ("embedding", "语义向量")]
    private let toolFields = [("exiftool", "ExifTool"), ("ffmpeg", "FFmpeg"), ("ffprobe", "FFprobe"), ("visionExecutable", "Apple Vision 工具"), ("speechModelDir", "语音模型目录"), ("faceModelDir", "人脸模型目录")]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let error = model.error { note(error, icon: "exclamationmark.circle", color: .orange) }
            else if let message = model.message { note(message, icon: "checkmark.circle", color: WorkspaceTheme.mint) }
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Label("素材理解 · 配置准备", systemImage: "sparkle.magnifyingglass").font(.system(size: 16, weight: .semibold))
                    Text("登记多个目录，为画面、文字与向量分别选择模型。保存只更新本机设置，不扫描文件或启动算力。")
                        .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
                }
                Spacer()
                Button("保存理解设置") { model.save() }.buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("enrichment-save-settings")
            }.padding(20).background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 13))
            sources
            profiles
            routing
            groups
            execution
            Text("设置保存在本机：\(model.url.path)").font(.system(size: 10, design: .monospaced))
                .foregroundStyle(WorkspaceTheme.muted).textSelection(.enabled)
        }
        .onAppear { model.loadIfNeeded() }
        .accessibilityIdentifier("enrichment-settings")
    }

    private var sources: some View {
        section("素材目录", subtitle: "每个来源分别保留 Mac 路径与可选的执行节点映射。原件留在原处。", icon: "folder.badge.plus") {
            HStack {
                Text("\(model.value.sources.count) 个目录 · \(model.value.sources.filter(\.enabled).count) 个启用")
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
                Spacer()
                Button { chooseDirectories() } label: { Label("选择多个目录…", systemImage: "plus") }
                    .buttonStyle(.bordered).accessibilityIdentifier("enrichment-add-directories")
            }
            if model.value.sources.isEmpty {
                Text("尚未登记来源。可选择本地目录或已挂载的 NAS 目录；此处不会读取目录内容。")
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
            }
            ForEach($model.value.sources) { $source in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Image(systemName: "folder").foregroundStyle(WorkspaceTheme.violet)
                        TextField("来源名称", text: $source.name).textFieldStyle(.plain).font(.system(size: 13, weight: .medium))
                        Spacer()
                        Toggle("启用", isOn: $source.enabled).toggleStyle(.switch).controlSize(.small)
                        Button(role: .destructive) { model.value.sources.removeAll { $0.id == source.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("只移除配置，不删除目录或素材")
                    }
                    field("Mac 目录", text: $source.macRoot, prompt: "/Volumes/媒体共享/照片")
                    field("执行节点目录 · 可选", text: optional($source.workerRoot), prompt: "/mnt/media/photos")
                    Text("仅登记 · 未扫描").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                }.padding(16).background(WorkspaceTheme.raised.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            }
            Text("重复路径会跳过，父子目录重叠会拒绝。当前只按路径检查，尚未识别符号链接或同一共享的不同别名。")
                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
        }
    }

    var profiles: some View {
        section("理解模型", subtitle: "支持 OpenAI 兼容接口与 Gemini。这里只保存地址和模型名，不连接服务、不读取 API Key。", icon: "cpu") {
            HStack {
                Text("\(model.value.profiles.count) 个模型配置").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
                Spacer()
                Button { model.value.profiles.append(.init(id: UUID().uuidString, name: "新模型配置")) } label: { Label("添加模型", systemImage: "plus") }
                    .buttonStyle(.bordered).accessibilityIdentifier("enrichment-add-profile")
            }
            ForEach($model.value.profiles) { $profile in
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        TextField("配置名称", text: $profile.name).font(.system(size: 13, weight: .semibold)).textFieldStyle(.plain)
                        Spacer()
                        Button(role: .destructive) { model.removeProfile(profile.id) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("移除配置，同时清空引用它的默认路由")
                    }
                    HStack(spacing: 18) {
                        Picker("适配器", selection: $profile.adapter) {
                            Text("OpenAI 兼容").tag("openai_compatible"); Text("Gemini").tag("gemini")
                        }
                        Picker("位置", selection: $profile.locality) { Text("执行节点本地").tag("local"); Text("云端").tag("cloud") }
                    }.font(.system(size: 12))
                    field("服务地址", text: $profile.endpoint, prompt: profile.adapter == "gemini" ? "https://generativelanguage.googleapis.com/v1beta" : "http://127.0.0.1:8000/v1")
                    HStack(alignment: .top, spacing: 14) {
                        field("模型 ID", text: $profile.model, prompt: "服务提供的模型名称")
                        field("凭据环境变量名 · 非密钥", text: $profile.credentialEnv, prompt: "MY_MODEL_API_KEY")
                    }
                    HStack(spacing: 20) {
                        ForEach(roles, id: \.0) { role, title in
                            Toggle(title, isOn: Binding(get: { profile.capabilities.contains(role) }, set: { enabled in
                                if enabled && !profile.capabilities.contains(role) { profile.capabilities.append(role) }
                                if !enabled { profile.capabilities.removeAll { $0 == role } }
                            })).toggleStyle(.checkbox)
                        }
                    }.font(.system(size: 11))
                    Toggle("允许向云端发送抽样图片", isOn: $profile.allowMediaUpload)
                        .toggleStyle(.switch).font(.system(size: 12)).disabled(profile.locality != "cloud")
                    Text(profile.locality == "cloud"
                         ? "云端图片上传默认关闭。当前适配器仅支持去除文件元数据后的抽样图片；文字请求也可能包含私人素材描述。本页不会发起请求。"
                         : "使用执行节点的回环接口（127.0.0.1 / ::1）；Mac 与 worker 各自读取素材。保存不会启动连接。")
                        .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
                    Text("只保存环境变量名称，由未来执行进程读取。这里不显示、不读取密钥，也不继承搜索页的 DeepSeek 配置。")
                        .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                }.padding(16).background(WorkspaceTheme.raised.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    var routing: some View {
        section("默认模型路由", subtitle: "不同阶段可使用不同模型；只显示声明支持该能力的配置。", icon: "arrow.triangle.branch") {
            ForEach(roles, id: \.0) { role, title in
                Picker(title, selection: Binding(get: { model.value.routes[role] ?? "" }, set: { model.value.routes[role] = $0.isEmpty ? nil : $0 })) {
                    Text("暂不配置").tag("")
                    ForEach(model.value.profiles.filter { $0.capabilities.contains(role) }) { profile in Text(profile.name).tag(profile.id) }
                }.font(.system(size: 12))
            }
        }
    }

    var groups: some View {
        section("人物与场景定义", subtitle: "命名与关键词只是整理规则，保存不会识别人脸、聚类或修改已有素材理解。", icon: "person.2.crop.square.stack") {
            HStack(spacing: 24) {
                threshold("人物候选相似度", value: $model.value.clustering.personSimilarity)
                threshold("场景候选相似度", value: $model.value.clustering.sceneSimilarity)
            }
            Text("阈值与具体模型有关，未经本资料库校准。人物候选组不等于已确认身份。")
                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            field("自定义场景标签 · 用逗号分隔", text: terms($model.value.clustering.customSceneLabels), prompt: "骑车，公园，室内游戏")
            HStack {
                Text("\(model.value.clustering.userGroups.count) 条定义").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
                Spacer()
                Button("添加人物定义") { model.value.clustering.userGroups.append(.init(id: UUID().uuidString, kind: "person", name: "新人物定义")) }
                Button("添加场景定义") { model.value.clustering.userGroups.append(.init(id: UUID().uuidString, kind: "scene", name: "新场景定义")) }
            }.buttonStyle(.bordered).font(.system(size: 11))
            ForEach($model.value.clustering.userGroups) { $group in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        Picker("类型", selection: $group.kind) { Text("人物").tag("person"); Text("场景").tag("scene") }.frame(width: 125)
                        TextField("名称", text: $group.name).textFieldStyle(.plain).font(.system(size: 13, weight: .medium))
                        Spacer()
                        Button(role: .destructive) { model.value.clustering.userGroups.removeAll { $0.id == group.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    }
                    field("别名 · 用逗号分隔", text: terms($group.aliases), prompt: "其他常用称呼")
                    if group.kind == "scene" {
                        field("正向关键词", text: terms($group.positiveTerms), prompt: "用于表达这个场景的词")
                        field("排除关键词", text: terms($group.negativeTerms), prompt: "需要区分或排除的词")
                    } else {
                        Text("仅保存名称与别名，尚未关联任何脸、人物候选或素材。关键词不是身份确认依据。")
                            .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                    }
                }.padding(16).background(WorkspaceTheme.raised.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            }
            if !model.value.clustering.constraints.isEmpty {
                Text("另有 \(model.value.clustering.constraints.count) 条已有约束原样保留；本页暂不编辑素材级归组约束。")
                    .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            }
        }
    }

    private var execution: some View {
        section("执行节点与工具", subtitle: "以下都是未来执行节点的路径。切换 Mac / worker 时，需使用对应节点可访问的路径。", icon: "gearshape.2") {
            HStack {
                Label(model.value.runtime.executionEnabled ? "已登记执行权限 · 本页不启动任务" : "执行关闭 · 默认状态", systemImage: "pause.circle")
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
                Spacer()
                Toggle("允许执行", isOn: $model.value.runtime.executionEnabled).disabled(true).toggleStyle(.switch).controlSize(.small)
            }
            Text("执行开关在本轮设置页只读。没有扫描、提交、连接测试或启动按钮。")
                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            field("派生输出根目录 · 执行节点路径", text: $model.value.runtime.derivedRoot, prompt: "/path/to/isolated-derived-output")
            field("共享 GPU 租约文件 · 执行节点路径", text: $model.value.runtime.sharedLeasePath, prompt: "/path/to/shared-gpu-lease.json")
            Text("GPU 并发：1 · 当前固定为单任务，需遵守共享租约。")
                .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
            DisclosureGroup("工具与本地模型路径") {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(toolFields, id: \.0) { key, title in field(title, text: Binding(get: { model.value.tools[key] ?? "" }, set: { model.value.tools[key] = $0 }), prompt: "执行文件、命令名或模型目录") }
                }.padding(.top, 14)
            }.font(.system(size: 12))
        }
    }

    private func chooseDirectories() {
        let panel = NSOpenPanel()
        panel.title = "登记素材目录 · 不扫描内容"; panel.prompt = "登记目录"
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        model.addSources(panel.urls.map(\.path))
    }
    private func optional(_ value: Binding<String?>) -> Binding<String> { Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 }) }
    private func terms(_ value: Binding<[String]>) -> Binding<String> { Binding(get: { value.wrappedValue.joined(separator: "，") }, set: { value.wrappedValue = $0.components(separatedBy: CharacterSet(charactersIn: ",，\n")) }) }
    private func threshold(_ title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title); Spacer(); Text(value.wrappedValue, format: .number.precision(.fractionLength(2))).monospacedDigit() }
                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            Slider(value: value, in: 0...1, step: 0.01)
        }
    }
    private func field(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            TextField(prompt, text: text).textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
                .padding(10).background(WorkspaceTheme.background, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(WorkspaceTheme.border))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func note(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon).font(.system(size: 12)).foregroundStyle(color).lineSpacing(4)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 10))
    }
    private func section<Content: View>(_ title: String, subtitle: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(WorkspaceTheme.text)
            Text(subtitle).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
            Divider().overlay(WorkspaceTheme.border)
            content()
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(WorkspaceTheme.border))
    }
}
