import SwiftUI
import AppKit

private enum CreationColors {
    static let forest = WorkspaceTheme.text
    static let green = WorkbenchStyle.ice
    static let canvas = WorkspaceTheme.background
    static let muted = Color(white: 0.67)
    static let line = Color.white.opacity(0.085)
}

extension Notification.Name {
    static let workbenchEnglishDraft = Notification.Name("XmediaHub.workbenchEnglishDraft")
}

private struct CreationPlayback: Identifiable {
    let id = UUID()
    let title: String
    let url: URL
}

struct CreationView: View {
    @ObservedObject var store: CreationStore
    @State private var playback: CreationPlayback?
    @State private var playbackError: String?
    @State private var openingID: String?
    private let phases = [("rectangle.stack.badge.play", "挑选真实片段"), ("text.bubble", "设计简单英语"),
                          ("paintbrush.pointed", "画面动漫化"), ("film", "生成动画"), ("captions.bubble", "配音与剪辑")]

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 950
            let padding: CGFloat = compact ? 22 : 32
            let width = min(geometry.size.width, 1440) - padding * 2
            let controlWidth: CGFloat = 248
            let previewWidth = compact ? width : width - controlWidth - 26
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    let layout = compact
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 22))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: 26))
                    layout {
                        VStack(alignment: .leading, spacing: 24) {
                            comparison(stacked: previewWidth < 540)
                            learningLines(columnCount: max(1, min(3, Int((previewWidth + 12) / 220))))
                            if let source = store.job?.source { sourceDetails(source) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .leading, spacing: 16) {
                            workflowCard
                            statusCard
                            if store.job?.learning != nil { learningCard }
                        }.frame(width: compact ? nil : controlWidth)
                    }
                    historyCard
                    outputSettings
                }
                .padding(padding).frame(maxWidth: 1440)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .background(CreationColors.canvas).foregroundStyle(CreationColors.forest)
        .tint(CreationColors.green).preferredColorScheme(.dark)
        .task { await store.monitor() }
        .task { await store.loadPreviousWorks() }
        .sheet(item: $playback) { item in
            VStack(spacing: 14) {
                HStack {
                    Text(item.title).font(.headline).lineLimit(1)
                    Spacer()
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                        Label("查看文件", systemImage: "folder")
                    }
                    Button("完成") { playback = nil }.keyboardShortcut(.escape, modifiers: [])
                }
                NativeMediaPlayer(url: item.url, assetID: item.id.uuidString, request: nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }.padding(20)
                .frame(width: min(940, (NSScreen.main?.visibleFrame.width ?? 1200) - 100),
                       height: min(620, (NSScreen.main?.visibleFrame.height ?? 800) - 110))
                .background(CreationColors.canvas)
        }
        .alert("暂时无法打开作品", isPresented: Binding(get: { playbackError != nil }, set: { if !$0 { playbackError = nil } })) {
            Button("知道了") { playbackError = nil }
        } message: { Text(playbackError ?? "") }
    }

    private var previousWorks: [CreationJob] {
        store.previousWorks.filter { job in !store.directedHistory.contains { $0.jobID == job.id } }
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("作品与任务").font(.system(size: 17, weight: .medium))
                Text("\(store.directedHistory.count + previousWorks.count)")
                    .font(.callout.monospacedDigit()).foregroundStyle(CreationColors.muted)
                Spacer()
                Button { Task { await store.refreshDirectedHistory(); await store.loadPreviousWorks() } } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }.buttonStyle(.borderless).font(.callout)
            }
            LazyVStack(spacing: 0) {
                if store.directedHistory.isEmpty && previousWorks.isEmpty {
                    HStack(spacing: 15) {
                        Image(systemName: "play.rectangle.on.rectangle").font(.system(size: 26, weight: .light))
                            .foregroundStyle(CreationColors.muted)
                        Text("制作完成的动画会保存在这里。")
                            .font(.callout).foregroundStyle(CreationColors.muted)
                        Spacer()
                    }.padding(22)
                }
                ForEach(store.directedHistory) { record in
                    HStack(spacing: 15) {
                        historyIcon(active: ["queued", "running", "reconciling"].contains(record.state))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("儿童场景英语 · \(record.request.inputs.count) 个片段").font(.callout.weight(.medium))
                            Text(record.message).font(.caption).foregroundStyle(CreationColors.muted).lineLimit(2)
                        }
                        Spacer(minLength: 12)
                        VStack(alignment: .trailing, spacing: 5) {
                            Text(record.displayState).font(.caption.weight(.medium))
                                .foregroundStyle(record.state == "failed" || record.state == "rejected" ? .orange : CreationColors.green)
                            Text(record.createdAt.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption).foregroundStyle(CreationColors.muted)
                        }
                        Button(store.selectedDirectedID == record.id ? "当前" : "查看") {
                            Task { await store.showDirected(record) }
                        }.buttonStyle(.borderless).font(.callout)
                            .disabled(store.refreshing || store.submitting || store.connection?.supportsDirectedCreation != true || store.selectedDirectedID == record.id)
                        if record.finalVideoRelativePath != nil {
                            playButton(id: record.id) {
                                await openPlayback(id: record.id, title: "儿童场景英语") { try record.finalURL() }
                            }
                        }
                        if ["ready", "reconciling"].contains(record.state) {
                            Button("重试") { Task {
                                do { _ = try await store.submitDirected(record.request) }
                                catch { playbackError = error.localizedDescription }
                            } }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }.padding(.horizontal, 18).padding(.vertical, 16)
                    Divider().padding(.leading, 66)
                }
                ForEach(previousWorks, id: \.id) { job in
                    HStack(spacing: 15) {
                        historyIcon(active: job.isActive)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(job.theme ?? "英语动画").font(.callout.weight(.medium)).lineLimit(1)
                            Text(job.isSceneDialogueDemo ? "生活场景改编" : "素材英语动画")
                                .font(.caption).foregroundStyle(CreationColors.muted)
                        }
                        Spacer()
                        Text(job.isComplete ? "已完成" : "已保存").font(.caption).foregroundStyle(CreationColors.muted)
                        playButton(id: job.id ?? "previous") {
                            guard let path = job.finalVideoRelativePath, let connection = store.connection else { return }
                            await openPlayback(id: job.id ?? "previous", title: job.theme ?? "英语动画") { try connection.mediaURL(path) }
                        }.disabled(job.finalVideoRelativePath == nil || store.connection == nil)
                    }.padding(.horizontal, 18).padding(.vertical, 16)
                    Divider().padding(.leading, 66)
                }
            }.creationCard()
        }
    }

    private func historyIcon(active: Bool) -> some View {
        Image(systemName: active ? "waveform" : "play.rectangle")
            .font(.system(size: 17, weight: .regular)).foregroundStyle(CreationColors.green)
            .frame(width: 36, height: 36)
            .background(CreationColors.green.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
    }

    private func playButton(id: String, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            if openingID == id { ProgressView().controlSize(.small).frame(width: 44) }
            else { Label("播放", systemImage: "play.fill").font(.callout) }
        }.buttonStyle(.bordered).controlSize(.small).disabled(openingID != nil)
    }

    private func openPlayback(id: String, title: String, resolve: @escaping () throws -> URL?) async {
        openingID = id
        defer { openingID = nil }
        do {
            guard let url = try await Task.detached(priority: .userInitiated, operation: resolve).value else {
                playbackError = "作品文件尚不可用。"; return
            }
            playback = CreationPlayback(title: title, url: url)
        } catch { playbackError = "请检查 NAS 是否已连接，并允许 App 访问网络卷。" }
    }

    private var outputSettings: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    Text("新作品目录").font(.callout)
                    TextField("使用默认任务目录", text: $store.directedOutputFolder)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                }
                let folder = store.directedOutputFolder.trimmingCharacters(in: .whitespaces)
                if !DirectedCreationRequest.validOutputFolder(folder) {
                    Label(DirectedCreationRequest.folderError, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                } else if let base = store.connection?.localOutputRoot {
                    Text(folder.isEmpty ? base + "/jobs" : base + "/exports/" + folder)
                        .font(.caption).foregroundStyle(CreationColors.muted).textSelection(.enabled)
                }
                Text("目录设置用于之后提交的作品。")
                    .font(.caption).foregroundStyle(CreationColors.muted)
            }.padding(.top, 16)
        } label: {
            Label("作品位置", systemImage: "folder").font(.callout.weight(.medium))
        }.padding(18).creationCard()
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("儿童场景英语").font(.system(size: 27, weight: .medium)).tracking(0.35)
                Text("把生活片段，变成可以跟说的英语。")
                    .font(.callout).foregroundStyle(CreationColors.muted)
            }
            Spacer(minLength: 12)
            Button { Task { await store.refresh() } } label: { Label("刷新进度", systemImage: "arrow.clockwise") }
                .buttonStyle(.bordered).controlSize(.regular).disabled(store.refreshing || store.submitting)
                .accessibilityIdentifier("creation-refresh")
        }.background(WorkspaceWindowDragArea())
    }

    private var workflowCard: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("开始新的创作", systemImage: "captions.bubble")
                .font(.system(size: 14, weight: .medium)).foregroundStyle(CreationColors.green)
            Text("选好熟悉的生活片段，在对话中编排一段英语动画。")
                .font(.callout).foregroundStyle(CreationColors.muted).lineSpacing(4)
            Button { NotificationCenter.default.post(name: .workbenchEnglishDraft, object: nil) } label: {
                Label("选择素材开始制作", systemImage: "plus").font(.callout.weight(.medium))
                    .frame(maxWidth: .infinity).padding(.vertical, 5)
            }.buttonStyle(.borderedProminent).tint(CreationColors.green).foregroundStyle(CreationColors.canvas)
                .accessibilityIdentifier("creation-new-directed")
            if store.job?.isSceneDialogueDemo != true {
                DisclosureGroup("自动选材") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("从已有分析中随机挑选一个生活场景。")
                            .font(.caption).foregroundStyle(CreationColors.muted).lineSpacing(3)
                        Button { Task { await store.submit() } } label: {
                            HStack(spacing: 8) {
                                if store.submitting { ProgressView().controlSize(.small) }
                                else { Image(systemName: "shuffle") }
                                Text(submitLabel)
                            }.font(.callout)
                        }.buttonStyle(.bordered).disabled(!store.canSubmit)
                            .accessibilityIdentifier("creation-submit")
                    }.padding(.top, 12)
                }.font(.caption).foregroundStyle(CreationColors.muted)
            }
            if store.connection == nil {
                Label("制作节点尚未连接", systemImage: "link.badge.plus")
                    .font(.caption).foregroundStyle(CreationColors.muted)
            }
        }.padding(19).creationCard()
    }

    private var learningCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("这次学什么", systemImage: "bubble.left.and.text.bubble.right").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(store.job?.learning?.age ?? 3) 岁").font(.system(size: 11, weight: .medium)).foregroundStyle(CreationColors.green)
            }
            if let topic = store.job?.learning?.displayTopic {
                Text(topic).font(.system(size: 18, weight: .semibold)).foregroundStyle(CreationColors.green)
            }
            if let goal = store.job?.learning?.goal, !goal.isEmpty {
                Text(goal).font(.system(size: 12)).foregroundStyle(CreationColors.muted).lineSpacing(4)
            }
        }.padding(20).creationCard().accessibilityIdentifier("creation-learning-goal")
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("制作进度").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(stateLabel).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(store.job?.state == "failed" ? .orange : CreationColors.green)
            }
            if store.job?.isLegacyDemo == true {
                Text("旧版情景示例已保留。新工作流将从真实素材开始。")
                    .font(.system(size: 11)).foregroundStyle(CreationColors.muted).lineSpacing(4)
            } else {
                ForEach(Array(phases.enumerated()), id: \.offset) { index, phase in
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8).fill(phaseComplete(index) ? CreationColors.green.opacity(0.15) : WorkspaceTheme.raised)
                            Image(systemName: phaseComplete(index) ? "checkmark" : phase.0)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(phaseComplete(index) ? CreationColors.green : CreationColors.green)
                        }.frame(width: 28, height: 28)
                        Text(phase.1).font(.system(size: 12, weight: phaseActive(index) ? .semibold : .regular))
                        Spacer()
                        if phaseActive(index) { ProgressView().controlSize(.small) }
                        else if phaseComplete(index) { Text("完成").font(.system(size: 11)).foregroundStyle(CreationColors.muted) }
                    }
                }
            }
            if let progress = store.job?.progress, progress.isFinite {
                ProgressView(value: min(max(progress, 0), 1))
            }
            if let message = store.job?.message, !message.isEmpty {
                Text(message).font(.system(size: 11)).foregroundStyle(CreationColors.muted).lineSpacing(4)
            } else {
                Text("提交制作后，这里会显示处理进度。")
                    .font(.system(size: 11)).foregroundStyle(CreationColors.muted)
            }
            if let error = store.error {
                Label(error, systemImage: "wifi.exclamationmark")
                    .font(.system(size: 11)).foregroundStyle(.orange).lineSpacing(4)
            }
        }.padding(20).creationCard()
    }

    private func comparison(stacked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("作品预览").font(.system(size: 17, weight: .medium))
                Spacer()
                if store.job?.isComplete == true {
                    Text("已生成").font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(CreationColors.green.opacity(0.12), in: Capsule())
                }
            }
            // Switch the layout without replacing either AVKit player during resizing.
            let previewLayout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            previewLayout {
                sourcePreview.frame(maxWidth: .infinity)
                animationPreview.frame(maxWidth: .infinity)
            }
            if !store.refreshing && ((store.job?.source?.previewRelativePath != nil && store.sourceVideoURL == nil)
                || (store.job?.finalVideoRelativePath != nil && store.finalVideoURL == nil)) {
                Label("视频已保存，但暂时无法读取。请检查 NAS 连接及 macOS 的网络宗卷访问权限，页面会自动重试。", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("creation-media-unavailable")
            }
            Text(store.job?.isLegacyDemo == true
                 ? "这是旧版情景创作示例。点击“再选一段生成”，开始使用真实素材。"
                 : "字幕与配音为英语学习改编。动漫化画面可能与原片存在差异。")
                .font(.system(size: 11)).foregroundStyle(CreationColors.muted).lineSpacing(4)
        }
    }

    private var sourcePreview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("原片选段", systemImage: "video").font(.system(size: 13, weight: .semibold))
            previewSurface {
                if let url = store.sourceVideoURL {
                    NativeMediaPlayer(url: url, assetID: (store.job?.id ?? "creation") + "-source", request: nil)
                        .accessibilityIdentifier("creation-source-player")
                } else if let path = store.job?.source?.posterRelativePath, let image = store.images[path] {
                    ZStack(alignment: .bottom) {
                        Image(nsImage: image).resizable().scaledToFit()
                        Text("原片预览准备中").font(.system(size: 11)).padding(7).background(.black.opacity(0.65))
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
                } else {
                    previewPlaceholder(icon: "rectangle.stack.badge.play", title: sourcePlaceholderTitle,
                                       detail: store.job?.source == nil ? "从已有素材中挑选简单生活场景" : "等待 NAS 预览可用")
                }
            }
            Text(store.job?.source?.displayName ?? "等待选择素材")
                .font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
            Text(store.job?.source?.rangeLabel ?? "实际时间范围将在选片后显示")
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(CreationColors.muted)
        }.padding(16).creationCard()
    }

    private var animationPreview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(store.job?.isLegacyDemo == true ? "旧版情景示例" : (store.job?.isSceneDialogueDemo == true ? "场景改编成片" : "动漫化成片"), systemImage: "sparkles.tv")
                .font(.system(size: 13, weight: .semibold))
            previewSurface {
                if let url = store.finalVideoURL {
                    NativeMediaPlayer(url: url, assetID: store.job?.id ?? "creation", request: nil)
                        .accessibilityIdentifier("creation-video-player")
                } else {
                    previewPlaceholder(icon: "sparkles.tv", title: animationPlaceholderTitle,
                                       detail: "完成后在这里播放，听一句、跟着说")
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(store.job?.learning?.displayTopic ?? "英语小动画").font(.system(size: 11)).lineLimit(1)
                Spacer(minLength: 4)
                if let url = store.finalVideoURL {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                        Label("查看文件", systemImage: "folder")
                    }.buttonStyle(.bordered).controlSize(.mini).accessibilityIdentifier("creation-show-file")
                }
            }
            Text("英语学习改编").font(.system(size: 11)).foregroundStyle(CreationColors.muted)
            if let note = store.job?.audioNote, !note.isEmpty {
                Text(note).font(.system(size: 11)).foregroundStyle(CreationColors.muted).lineSpacing(4)
                    .accessibilityIdentifier("creation-audio-note")
            }
        }.padding(16).creationCard()
    }

    private func previewSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Color.black.aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay { content().frame(maxWidth: .infinity, maxHeight: .infinity) }
            .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func previewPlaceholder(icon: String, title: String, detail: String) -> some View {
        ZStack {
            LinearGradient(colors: [WorkspaceTheme.raised, WorkspaceTheme.background], startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 31, weight: .light)).foregroundStyle(CreationColors.green)
                Text(title).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.center)
                Text(detail).font(.system(size: 11)).foregroundStyle(CreationColors.muted).multilineTextAlignment(.center)
            }.padding(20)
        }
    }

    private func sourceDetails(_ source: CreationSource) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("素材依据", systemImage: "sparkle.magnifyingglass").font(.system(size: 12, weight: .semibold))
                Spacer()
                if let duration = source.durationLabel {
                    Text("选取 \(duration)").font(.system(size: 11)).foregroundStyle(CreationColors.green)
                }
            }
            Text(source.reason.flatMap { $0.isEmpty ? nil : $0 } ?? "已根据素材分析选取这段生活场景。")
                .font(.system(size: 12)).foregroundStyle(CreationColors.muted).lineSpacing(4)
            if let note = source.coverageNote, !note.isEmpty {
                DisclosureGroup("查看选片依据") {
                    Text(note).font(.system(size: 11)).foregroundStyle(CreationColors.muted).lineSpacing(4).padding(.top, 5)
                }.font(.system(size: 11)).foregroundStyle(CreationColors.muted)
            }
        }.padding(18).creationCard().accessibilityIdentifier("creation-source-details")
    }

    private func learningLines(columnCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("跟读台词").font(.system(size: 17, weight: .medium))
                Spacer()
                Text("按镜头顺序").font(.system(size: 11)).foregroundStyle(CreationColors.muted)
            }
            if store.job?.isSceneDialogueDemo == true {
                Text("\(store.job?.shots?.count ?? 0) 个独立镜头 · 按角色听对话")
                    .font(.system(size: 11)).foregroundStyle(CreationColors.green)
                if let note = store.job?.narrationNote, !note.isEmpty {
                    Text(note).font(.system(size: 11)).foregroundStyle(CreationColors.muted).lineSpacing(4)
                        .accessibilityIdentifier("creation-narration-note")
                }
            } else if store.job?.source != nil {
                Text("配音与台词根据生活场景编写。")
                    .font(.system(size: 11)).foregroundStyle(CreationColors.muted)
            }
            if let shots = store.job?.shots, !shots.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: min(shots.count, columnCount)), alignment: .leading, spacing: 12) {
                    ForEach(Array(shots.enumerated()), id: \.offset) { index, shot in
                        shotRow(index: index, shot: shot)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    Label("先找到孩子熟悉的场景", systemImage: "text.bubble").font(.system(size: 13, weight: .medium))
                    Text("制作后可以在这里查看英文短句和中文意思。")
                        .font(.system(size: 11)).foregroundStyle(CreationColors.muted).lineSpacing(4)
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading).creationCard()
            }
        }
    }

    private func shotRow(index: Int, shot: CreationShot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let path = shot.imageRelativePath, let image = store.images[path] {
                GeometryReader { geometry in
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                }.frame(height: 120)
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(String(format: "%02d", index + 1)).font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(CreationColors.green)
                    Text(shot.title).font(.system(size: 11, weight: .medium)).foregroundStyle(CreationColors.muted)
                }
                if store.job?.isSceneDialogueDemo == true {
                    HStack(spacing: 6) {
                        if let speaker = shot.speakerLabel {
                            Label(speaker, systemImage: "person.wave.2")
                        }
                        Spacer(minLength: 2)
                        if let duration = shot.durationLabel { Text(duration).monospacedDigit() }
                    }.font(.system(size: 11)).foregroundStyle(CreationColors.muted)
                    if let voice = shot.voiceLabel, !voice.isEmpty {
                        Text(voice).font(.system(size: 11)).foregroundStyle(CreationColors.muted)
                    }
                }
                Text(shot.english).font(.system(size: 19, weight: .medium, design: .default))
                    .foregroundStyle(CreationColors.green).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(shot.chinese).font(.system(size: 11)).foregroundStyle(CreationColors.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }.creationCard().clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var submitLabel: String {
        if store.submitting { return "正在提交…" }
        if store.job?.isActive == true { return "制作进行中" }
        return store.job?.isComplete == true ? "再选一段生成" : "从我的素材生成"
    }
    private var sourcePlaceholderTitle: String {
        if store.job?.source != nil { return "原片选段已确定" }
        if store.job?.isLegacyDemo == true { return "旧版示例没有原片输入" }
        if store.job?.isActive == true { return "正在挑选熟悉的片段" }
        return store.job?.state == "failed" ? "本次未选到片段" : "等待选取熟悉的一刻"
    }
    private var animationPlaceholderTitle: String {
        if store.job?.isActive == true { return "小动画正在制作中" }
        if store.job?.isComplete == true { return "成片已保存，等待 NAS 预览" }
        return store.job?.state == "failed" ? "本次制作未完成" : "让熟悉的场景动起来"
    }
    private var stateLabel: String {
        if store.submitting { return "提交中" }
        if store.job == nil, let id = store.selectedDirectedID, let record = store.directedHistory.first(where: { $0.id == id }) {
            return record.displayState
        }
        switch store.job?.state {
        case "queued": return "等待开始"
        case "running": return store.job?.stage == "selecting" ? "正在选片" : "制作中"
        case "succeeded": return "制作完成"
        case "failed": return "本次未完成"
        default: return "准备就绪"
        }
    }
    private func phaseComplete(_ index: Int) -> Bool { store.job?.isComplete == true || (store.job?.phaseIndex ?? -1) > index }
    private func phaseActive(_ index: Int) -> Bool { store.job?.isActive == true && store.job?.phaseIndex == index }
}

private extension View {
    func creationCard() -> some View {
        background(WorkbenchStyle.surface.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(CreationColors.line))
    }
}
