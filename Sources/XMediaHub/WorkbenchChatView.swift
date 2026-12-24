import SwiftUI
import AppKit

struct WorkbenchChatView: View {
    @ObservedObject var chat: WorkbenchChatStore
    @ObservedObject var catalog: WorkbenchCatalog
    @ObservedObject var creation: CreationStore
    let onInspect: (CatalogAsset) -> Void
    let onShowResults: ([CatalogAsset]) -> Void
    var onInspectHit: ((CatalogAsset,Int?,Int?) -> Void)? = nil
    var onInputFocus: ((Bool)->Void)? = nil
    @FocusState private var focused: Bool
    private let accent = Color(red: 0.65, green: 0.87, blue: 0.96)
    private var ready: Bool { !chat.busy && catalog.db != nil }

    var body: some View {
        VStack(alignment:.leading, spacing:12) {
            if chat.hasMessages {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:20) {
                            ForEach(chat.active?.messages ?? []) { message in
                                messageView(message)
                            }
                            if chat.busy { ProgressView().controlSize(.small) }
                            if chat.active?.creationDraft == true { draftCard }
                            Color.clear.frame(height:1).id("end")
                        }.padding(16)
                    }
                    .onChange(of: chat.active?.messages.count) { _,_ in proxy.scrollTo("end",anchor:.bottom) }
                    .onChange(of: chat.activeID) { _,_ in proxy.scrollTo("end",anchor:.bottom) }
                    .onChange(of: chat.active?.clips.count) { _,_ in
                        if chat.active?.creationDraft == true { proxy.scrollTo("end", anchor: .bottom) }
                    }
                    .onChange(of: chat.active?.creationDraft) { _,_ in proxy.scrollTo("end",anchor:.bottom) }
                    .onAppear { proxy.scrollTo("end",anchor:.bottom) }
                }
                if let session = chat.active, !session.creationDraft && !session.clips.isEmpty {
                    selectedStrip(session.clips).id(session.id)
                }
            }
            if let error = chat.error { Text(error).font(.callout).foregroundStyle(.orange) }
            VStack(alignment: .leading, spacing: 14) {
                let prompt = chat.hasMessages ? "继续查找，或描述想制作的内容…" : "搜照片、视频或对白…"
                TextField("", text: $chat.input, prompt: focused ? Text(prompt) : nil, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 17, weight: .medium)).lineLimit(1...3)
                    .overlay(alignment: .leading) {
                        // Let the native field handle marked text during IME composition.
                        if !focused && chat.input.isEmpty {
                            Text(prompt)
                                .font(.system(size: 17)).foregroundStyle(.white.opacity(0.74)).lineLimit(1)
                                .padding(.leading, 2).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel("想从素材里发现什么？").focused($focused).onSubmit { send() }
                    .accessibilityIdentifier("workbench-prompt")
                HStack(spacing: 14) {
                    Button {
                        if chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { chat.input = "显示所有视频" }
                        send()
                    } label: {
                        let empty = chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Label(empty ? "查看所有视频" : "找素材", systemImage: empty ? "play.rectangle" : "magnifyingglass")
                            .frame(minHeight: 26).contentShape(Rectangle())
                    }.buttonStyle(.borderless).disabled(!ready)
                    Divider().frame(height: 13)
                    Menu {
                        Button("儿童场景英语生成") { chat.draft(true); focused = false }
                    } label: { Label("选择制作方式",systemImage:"square.stack.3d.up") }
                        .menuStyle(.borderlessButton).fixedSize().disabled(!ready)
                    Spacer()
                    Button(action: send) {
                        Image(systemName:"arrow.up").font(.system(size:15,weight:.bold)).foregroundStyle(Color.black)
                            .frame(width:31,height:31).background(accent,in:Circle())
                    }.buttonStyle(.plain).disabled(!ready || chat.input.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .help("发送").accessibilityLabel("发送").keyboardShortcut(.return,modifiers:.command)
                }.font(.system(size:12,weight:.medium)).buttonStyle(.bordered).controlSize(.small)
            }
            .layoutPriority(1)
            .padding(.horizontal,19).padding(.vertical,15)
            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:18))
            .overlay(RoundedRectangle(cornerRadius: 18)
                .strokeBorder(focused ? accent.opacity(0.85) : .white.opacity(0.22), lineWidth: focused ? 1.5 : 1)
                .allowsHitTesting(false))
            .shadow(color:.black.opacity(0.32),radius:15,y:5)
        }
        .onChange(of:focused) { _,value in onInputFocus?(value) }
        .onDisappear { onInputFocus?(false) }
    }
    private func send() {
        guard ready, let db = catalog.db else { return }
        let value = chat.input
        let session = chat.activeID
        Task {
            guard catalog.db === db, chat.activeID == session, chat.input == value else { return }
            await chat.send(value,database:db)
        }
    }
    private func messageView(_ message: WorkbenchMessage) -> some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(alignment:.top,spacing:9) {
                if message.isUser { Spacer(minLength:35) }
                if !message.isUser {
                    Image(systemName:"sparkle").font(.caption.bold()).foregroundStyle(accent).padding(.top,3)
                        .accessibilityHidden(true)
                }
                Text(message.text).font(.body).textSelection(.enabled)
                    .padding(.horizontal,message.isUser ? 12 : 0).padding(.vertical,message.isUser ? 8 : 0)
                    .background(message.isUser ? Color.white.opacity(0.08) : .clear,in:RoundedRectangle(cornerRadius:12))
            }
            if let rows = message.assets, !rows.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing:10) {
                        ForEach(rows.prefix(12)) { item in
                            let selection = WorkbenchResultSelection(asset: item, matches: message.matches,
                                                                     clips: chat.active?.clips ?? [])
                            WorkbenchResultTile(asset: item, selection: selection, busy: chat.busy) {
                                if let hit = message.matches?.first(where: { $0.versionID == item.versionID }), let onInspectHit {
                                    onInspectHit(item, hit.startMs, hit.endMs)
                                } else { onInspect(item) }
                            } attach: {
                                chat.attach(item, startMs: selection.match?.startMs, endMs: selection.match?.endMs)
                            }
                        }
                    }.padding(.vertical,3)
                }
                if let match = message.matches?.first {
                    Text(match.text).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                }
                Button { onShowResults(rows) } label: { Label("在素材库查看全部 \(rows.count) 项",systemImage:"rectangle.stack") }
                    .font(.callout.weight(.medium)).foregroundStyle(accent).buttonStyle(.borderless)
            }
            if let id = message.requestID {
                if let record = creation.directedHistory.first(where:{$0.request.requestID == id}) {
                    Label(record.displayState + " · " + record.message,systemImage:"film.stack").font(.callout)
                    if record.finalVideoRelativePath != nil {
                        Button("播放作品") {
                            Task {
                                do {
                                    let url = try await Task.detached { try record.finalURL() }.value
                                    if let url { NSWorkspace.shared.open(url) }
                                } catch { chat.error = error.localizedDescription }
                            }
                        }
                    }
                    if ["ready","reconciling"].contains(record.state) {
                        Button("核对并重试") {
                            Task { do { _ = try await creation.submitDirected(record.request) } catch { chat.error = error.localizedDescription } }
                        }.disabled(chat.busy)
                    }
                } else {
                    Text(chat.busy ? "等待制作节点确认" : "本机没有这项制作记录，请核对制作草稿。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func selectedStrip(_ clips: [WorkbenchClip]) -> some View {
        HStack(spacing: 14) {
            VStack(spacing: 4) {
                Text("已选").font(.callout).foregroundStyle(.secondary)
                Text("\(clips.count) 项").font(.headline.monospacedDigit()).foregroundStyle(accent)
            }.fixedSize()
            Divider().frame(height: 36)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(Array(clips.enumerated()), id: \.element.id) { index, clip in
                            selectedRow(clip, index: index, compact: true)
                                .padding(8)
                                .background(WorkbenchStyle.surface, in: RoundedRectangle(cornerRadius: 10))
                                .id(clip.id)
                        }
                    }
                }.frame(height: 74)
                    .onChange(of: clips.count) { old, new in
                        if new > old, let last = clips.last { proxy.scrollTo(last.id, anchor: .trailing) }
                    }
            }
        }.padding(.leading, 10)
    }

    private func selectedRow(_ clip: WorkbenchClip, index: Int, compact: Bool) -> some View {
        let caption = WorkbenchResultSelection.caption(for: clip, creating: !compact)
        return HStack(spacing: 4) {
            Button {
                if let onInspectHit, clip.startMs != nil {
                    onInspectHit(clip.asset, clip.startMs, clip.endMs)
                } else if chat.active?.creationDraft == true, let onInspectHit,
                          let duration = clip.asset.duration, let bounds = try? WorkbenchChatStore.range(clip, duration: duration) {
                    onInspectHit(clip.asset, bounds.0, bounds.1)
                } else { onInspect(clip.asset) }
            } label: {
                HStack(spacing: 9) {
                    WorkbenchImage(url: clip.asset.thumbnailURL, symbol: clip.asset.kind == "video" ? "film" : "photo", maxPixel: 160)
                        .frame(width: compact ? 50 : 62, height: 40).clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(alignment: .bottomLeading) {
                            Text("\(index+1)").font(.caption.bold().monospacedDigit())
                                .padding(.horizontal, 5).padding(.vertical, 2).foregroundStyle(.white)
                                .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 5))
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(clip.asset.filename).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Text(caption).font(.caption.monospacedDigit()).foregroundStyle(accent)
                            .lineLimit(1).minimumScaleFactor(0.9)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .frame(width: compact ? (caption.count > 19 ? 154 : 115) : nil)
                    if !compact { Image(systemName: "eye").foregroundStyle(.secondary) }
                }.contentShape(Rectangle())
            }.help("查看素材 · " + clip.asset.filename + " · " + caption)
                .accessibilityLabel("查看第\(index+1)个素材").accessibilityValue(clip.asset.filename + "，" + caption)
            Button {
                chat.editClips { clips in
                    if let i = clips.firstIndex(where: { $0.id == clip.id }), i > 0 { clips.swapAt(i, i-1) }
                }
            } label: {
                Image(systemName: compact ? "chevron.left" : "chevron.up").frame(width: 24, height: 28).contentShape(Rectangle())
            }.disabled(index == 0 || chat.busy).help("向前移动").accessibilityLabel("向前移动第\(index+1)个素材")
            Button { chat.editClips { $0.removeAll(where: { $0.id == clip.id }) } } label: {
                Image(systemName: "minus.circle").frame(width: 24, height: 28).contentShape(Rectangle())
            }.help("移除片段").accessibilityLabel("移除第\(index+1)个素材").disabled(chat.busy)
        }.buttonStyle(.plain).font(.callout)
    }

    private var draftCard: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Label("儿童场景英语生成", systemImage: "film.stack").font(.headline)
                Spacer()
                Button { chat.draft(false) } label: { Image(systemName:"xmark") }.help("收起制作草稿").disabled(chat.busy)
            }
            ForEach(Array((chat.active?.clips ?? []).enumerated()), id: \.element.id) { index, clip in
                selectedRow(clip, index: index, compact: false)
            }
            Group {
                Text("选 1–4 个视频片段，每段 0.5–15 秒。每个区间按顺序映射为一个约 4 秒的镜头。")
                    .font(.caption).foregroundStyle(.secondary)
                if let warning = draftWarning { Text(warning).font(.caption).foregroundStyle(.orange) }
                Text("输出 · " + (creation.directedOutputFolder.isEmpty ? "工坊默认作品目录" : creation.directedOutputFolder))
                    .font(.caption).foregroundStyle(.secondary)
                Button("开始制作") { if let db = catalog.db { Task { await chat.submit(database:db,creation:creation) } } }
                    .buttonStyle(.borderedProminent).disabled(!ready || draftWarning != nil)
            }
        }.buttonStyle(.borderless).padding(14).background(.white.opacity(0.055),in:RoundedRectangle(cornerRadius:12))
    }
    private var draftWarning: String? {
        let clips = chat.active?.clips ?? []
        guard !clips.isEmpty else { return "请点击视频卡片上的加号，或从素材详情添加选段。" }
        guard DirectedCreationRequest.validOutputFolder(creation.directedOutputFolder.trimmingCharacters(in: .whitespaces)) else {
            return DirectedCreationRequest.folderError
        }
        guard clips.count <= 4 else { return "已选 \(clips.count) 项，请移除多余的素材，最多保留 4 段。" }
        for (index, clip) in clips.enumerated() {
            guard clip.asset.kind == "video" else { return "第 \(index+1) 项是图片，请移除后选择视频。" }
            guard let d = clip.asset.duration, (try? WorkbenchChatStore.range(clip, duration: d)) != nil else {
                return "第 \(index+1) 段时长不合要求，请移除后重新选取 0.5–15 秒的视频。"
            }
        }
        return nil
    }
}
