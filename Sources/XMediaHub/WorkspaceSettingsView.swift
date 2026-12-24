import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Local preferences and connection editing. Loading this page performs no remote work.
struct WorkspaceSettingsView: View {
    @ObservedObject var store: LibraryStore
    @StateObject private var settings = WorkspaceSettingsModel()
    @StateObject private var enrichmentSettings = EnrichmentSettingsModel()
    @State private var category = "素材与资料库"
    private let categories = ["素材与资料库", "素材理解", "搜索意图理解", "算力与连接"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("设置").font(.system(size: 26, weight: .semibold))
                    Text("让素材、文字理解与本地算力各就其位。")
                        .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
                }
                Spacer()
                Button { if category == "素材理解" { enrichmentSettings.load() } else { settings.load() } } label: { Label("重新读取", systemImage: "arrow.clockwise") }
                    .buttonStyle(.bordered).help("重新读取本机配置，未保存的编辑将被替换")
            }.padding(.bottom, 24)
                .background(WorkspaceWindowDragArea())
            HStack(spacing: 6) {
                ForEach(categories, id: \.self) { item in
                    Button { category = item } label: {
                        Text(item).font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .foregroundStyle(category == item ? WorkspaceTheme.text : WorkspaceTheme.muted)
                            .background(category == item ? WorkspaceTheme.raised : .clear, in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                }
                Spacer()
                Label("本机设置", systemImage: "desktopcomputer").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
            }.padding(5).background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 11))
                .padding(.bottom, 20)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if category != "素材理解" {
                        if let error = settings.error { notice(error, symbol: "exclamationmark.circle", color: .orange) }
                        else if let message = settings.message { notice(message, symbol: "checkmark.circle", color: WorkspaceTheme.mint) }
                    }
                    switch category {
                    case "素材理解": EnrichmentSettingsView(model: enrichmentSettings)
                    case "搜索意图理解": textSettings
                    case "算力与连接": computeSettings
                    default: librarySettings
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 20)
            }
        }
        .padding(28).frame(maxWidth: 1120, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(WorkspaceTheme.text).background(WorkspaceTheme.background)
        .tint(WorkspaceTheme.violet)
        .onAppear { settings.load() }
        .accessibilityIdentifier("workspace-settings")
    }

    private var librarySettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("素材来源", subtitle: "搜索基于已保存的素材理解。添加文件只登记原件，不会自动重跑分析。", icon: "externaldrive") {
                HStack {
                    Label("\(store.snapshot.assets.count) 个素材", systemImage: "photo.on.rectangle.angled")
                    Text("·").foregroundStyle(WorkspaceTheme.muted)
                    Text("\(store.snapshot.sources.count) 个来源").foregroundStyle(WorkspaceTheme.muted)
                    Spacer()
                    Button { importMedia() } label: { Label(store.isImporting ? "登记中…" : "添加素材", systemImage: "plus") }
                        .buttonStyle(.borderedProminent).disabled(store.isImporting)
                        .accessibilityIdentifier("settings-add-media")
                }.font(.system(size: 12))
                if store.snapshot.sources.isEmpty {
                    Text("还没有素材来源。选择本地或已挂载 NAS 上的视频、图片与音频开始。")
                        .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted).padding(.vertical, 8)
                }
                ForEach(store.snapshot.sources) { source in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: source.rootPath.hasPrefix("/Volumes/") ? "externaldrive.connected.to.line.below" : "folder")
                            .font(.system(size: 18)).foregroundStyle(WorkspaceTheme.violet).frame(width: 28).padding(.top, 3)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(source.name).font(.system(size: 13, weight: .medium))
                            Text(source.rootPath).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                .foregroundStyle(WorkspaceTheme.muted).lineLimit(2)
                            Text("已登记 · \(sourceCount(source)) 个素材").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                        }
                        Spacer()
                        Button("在 Finder 查看") { reveal(source.rootPath) }.buttonStyle(.borderless).font(.system(size: 11))
                    }.padding(14).background(WorkspaceTheme.raised.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
                }
                Label("原件留在原处。NAS 离线时，已有理解和人工记录仍然保留。", systemImage: "checkmark.shield")
                    .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            }
            section("我的资料库", subtitle: "分析、备注和选段保存在这台 Mac，媒体原件可以放在 NAS。", icon: "square.stack.3d.up") {
                readonly("当前资料库", value: store.libraryURL.path)
                HStack(spacing: 12) {
                    Button("打开其他资料库…") { NotificationCenter.default.post(name: .libraryAction, object: "open") }
                    Button("新建资料库…") { NotificationCenter.default.post(name: .libraryAction, object: "new") }
                    Spacer()
                    Button { reveal(store.libraryURL.path) } label: { Label("查看位置", systemImage: "folder") }
                }.buttonStyle(.bordered).font(.system(size: 11))
                Text("使用本机磁盘保存活动资料库；不要把 SQLite 资料库放在 SMB 共享中。")
                    .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            }
        }
    }

    private var textSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("搜索意图理解", subtitle: "把自然语言整理成检索条件，再匹配资料库里已有的画面与语音理解。", icon: "text.bubble") {
                HStack {
                    Label("DeepSeek", systemImage: "sparkles").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    statePill(settings.hasTextKey ? "密钥已配置 · 未测试连接" : "尚未配置")
                }
                field("模型", text: $settings.textModel, prompt: "deepseek-chat")
                VStack(alignment: .leading, spacing: 7) {
                    Text("API Key").font(.system(size: 11, weight: .medium)).foregroundStyle(WorkspaceTheme.muted)
                    SecureField(settings.hasTextKey ? "已配置 · 留空保持现有密钥" : "输入 API Key", text: $settings.replacementKey)
                        .textFieldStyle(.plain).padding(11).background(WorkspaceTheme.background, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(WorkspaceTheme.border))
                        .accessibilityIdentifier("settings-deepseek-key")
                }
                readonly("服务地址", value: "https://api.deepseek.com/chat/completions")
                HStack {
                    Text("密钥只保存在本机私有配置中。页面不显示已保存的密钥。")
                        .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                    Spacer()
                    Button("保存文字理解设置") { settings.saveText() }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("settings-save-text")
                }
            }
            notice("这里管理搜索意图理解。查询会向 DeepSeek 发送搜索文本与资料库词汇，不上传视频、图片或音轨。未配置或服务不可用时，仍可使用本地文字检索。", symbol: "text.magnifyingglass", color: WorkspaceTheme.muted)
            notice("动画生成使用的文字、画面和视频模型由算力节点部署管理。修改这里的模型不会修改动画生成模型。", symbol: "sparkles.tv", color: WorkspaceTheme.muted)
        }
    }

    private var computeSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("素材理解节点", subtitle: "将已完成的分析同步到本机资料库；读取配置不会触发分析。", icon: "viewfinder") {
                HStack { statePill(settings.hasAnalysis ? "已有连接配置 · 未测试连接" : "尚未部署"); Spacer()
                    Button("同步已完成的分析") { NotificationCenter.default.post(name: .librarySync, object: nil) }
                        .buttonStyle(.bordered).disabled(!settings.hasAnalysis)
                }
                if settings.hasAnalysis {
                    field("Mac 上的素材根目录", text: analysisBinding("sourceRoot"), prompt: "/Volumes/媒体共享")
                    DisclosureGroup("连接与路径") {
                        VStack(alignment: .leading, spacing: 14) {
                            sshFields(fields: $settings.analysisFields)
                            field("远端分析结果", text: analysisBinding("remoteBatchPath"), prompt: "/path/to/batch.json")
                            readonly("本机分析收件箱", value: settings.analysisFields["batchPath"] ?? "")
                            readonly("关联资料库", value: settings.analysisFields["libraryPath"] ?? "")
                            HStack { Spacer(); Button("保存分析连接") { settings.saveAnalysis() }.buttonStyle(.borderedProminent) }
                        }.padding(.top, 14)
                    }.font(.system(size: 12, weight: .medium))
                } else { deploymentHint }
            }
            section("动画生成节点", subtitle: "画面理解与动画在已配置的算力节点运行，生成内容独立保存在 NAS。", icon: "cpu") {
                statePill(settings.hasCreation ? "已有连接配置 · 未测试连接" : "尚未部署")
                if settings.hasCreation {
                    field("Mac 上的生成内容目录", text: creationBinding("localOutputRoot"), prompt: "/Volumes/共享/生成内容")
                    DisclosureGroup("连接与路径") {
                        VStack(alignment: .leading, spacing: 14) {
                            sshFields(fields: $settings.creationFields)
                            readonly("算力节点上的生成内容目录 · 由部署管理", value: settings.creationFields["remoteOutputRoot"] ?? "")
                            Text("两处目录应指向同一份 NAS 生成内容。正在制作时请保持连接配置稳定。")
                                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                            readonly("任务入口 · 由部署管理", value: settings.creationFields["remoteRunner"] ?? "")
                            readonly("节点模型配置 · 由部署管理", value: settings.creationFields["remoteConfig"] ?? "")
                            readonly("任务状态目录", value: settings.creationFields["remoteStatePath"] ?? "")
                            HStack { Spacer(); Button("保存生成连接") { settings.saveCreation() }.buttonStyle(.borderedProminent) }
                        }.padding(.top, 14)
                    }.font(.system(size: 12, weight: .medium))
                } else { deploymentHint }
                Text("生成模型由算力节点部署管理。这里只保存已有节点的连接，不安装模型、不停止任务。实际状态请在英语工坊查看。")
                    .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
            }
        }
    }

    private var deploymentHint: some View {
        Text("先完成算力节点部署，再重新读取连接配置。已部署的节点会自动出现在这里。")
            .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
    }
    private func sshFields(fields: Binding<[String: String]>) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            field("SSH 目标", text: dictionaryBinding(fields, "sshTarget"), prompt: "user@host")
            field("预期主机名", text: dictionaryBinding(fields, "expectedHostname"), prompt: "远端 hostname")
            field("已验证的主机密钥文件", text: dictionaryBinding(fields, "knownHosts"), prompt: "/path/to/known_hosts")
            Text("沿用系统 SSH 连接方式与严格主机密钥校验，不在 App 中保存 SSH 密码。")
                .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
        }
    }
    private func field(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(WorkspaceTheme.muted)
            TextField(prompt, text: text).font(.system(size: 12, design: .monospaced)).textFieldStyle(.plain)
                .padding(11).background(WorkspaceTheme.background, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(WorkspaceTheme.border))
        }
    }
    private func readonly(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            Text(value.isEmpty ? "未配置" : value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private func statePill(_ title: String) -> some View {
        Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(WorkspaceTheme.muted)
            .padding(.horizontal, 9).padding(.vertical, 5).background(WorkspaceTheme.raised, in: Capsule())
    }
    private func notice(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol).font(.system(size: 12)).foregroundStyle(color).lineSpacing(5)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 10))
    }
    private func section<Content: View>(_ title: String, subtitle: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: icon).foregroundStyle(WorkspaceTheme.violet).font(.system(size: 17))
                Text(title).font(.system(size: 16, weight: .semibold))
            }
            Text(subtitle).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
            Divider().overlay(WorkspaceTheme.border)
            content()
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(WorkspaceTheme.border))
    }
    private func dictionaryBinding(_ fields: Binding<[String: String]>, _ key: String) -> Binding<String> {
        Binding(get: { fields.wrappedValue[key] ?? "" }, set: { fields.wrappedValue[key] = $0 })
    }
    private func analysisBinding(_ key: String) -> Binding<String> { dictionaryBinding($settings.analysisFields, key) }
    private func creationBinding(_ key: String) -> Binding<String> { dictionaryBinding($settings.creationFields, key) }
    private func sourceCount(_ source: LibrarySource) -> Int {
        let versions = Set(store.snapshot.locations.filter { $0.sourceID == source.id }.map(\.versionID))
        return store.snapshot.assets.filter { versions.contains($0.currentVersionID) }.count
    }
    private func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    private func importMedia() {
        let panel = NSOpenPanel(); panel.title = "添加素材 · 原件保留原处"; panel.prompt = "添加到资料库"
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .image, .audio]
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await store.importFiles(urls) }
    }
}
