import SwiftUI
import Foundation

extension Notification.Name {
    static let agentNewConversation = Notification.Name("XmediaHub.agentNewConversation")
}

/// A conversational entry point over the same evidence search and timeline as the library.
/// It never invents assistant messages, matches, or time ranges.
struct AgentHomeView: View {
    @ObservedObject var store: LibraryStore
    var onOpenAsset: (LibraryAsset) -> Void
    var onOpenCreation: () -> Void
    var onOpenSettings: () -> Void

    @AppStorage("agent.recentRequests.v1") private var recentRequestsJSON = "[]"
    @State private var draft = ""
    @State private var submittedQuery = ""
    @State private var results: [LibraryAssetSearchResult] = []
    @State private var resultStatus = ""
    @State private var resolving = false
    @State private var interrupted = false
    @State private var openingAssetID: String?
    @State private var navigationID = UUID()
    @State private var navigationError: String?
    @State private var requestID = UUID()
    @FocusState private var composerFocused: Bool

    private var cleanDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var recentRequests: [AgentRecentRequest] {
        (try? JSONDecoder().decode([AgentRecentRequest].self, from: Data(recentRequestsJSON.utf8)))?
            .filter { $0.libraryID == store.snapshot.id } ?? []
    }
    private var visibleResults: [LibraryAssetSearchResult] {
        guard let sourceID = store.searchSourceID else { return results }
        let versions = Set(store.snapshot.locations.filter { $0.sourceID == sourceID }.map(\.versionID))
        return results.filter { versions.contains($0.asset.currentVersionID) }
    }
    private var matchingCount: Int { visibleResults.reduce(0) { $0 + $1.matchingCount } }
    private var sourceName: String {
        guard let id = store.searchSourceID else { return "全部素材来源" }
        return store.snapshot.sources.first { $0.id == id }?.name ?? "来源不可用"
    }

    var body: some View {
        GeometryReader { geometry in
            let dense = geometry.size.height < 760
            let horizontalPadding: CGFloat = geometry.size.width < 1000 ? 24 : 34
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: dense ? 20 : 26) {
                        if submittedQuery.isEmpty { welcome(dense: dense) }
                        else { response }
                    }
                    .frame(maxWidth: 1080)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, submittedQuery.isEmpty ? (dense ? 24 : 44) : 22)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                }
                if !submittedQuery.isEmpty {
                    composer(compact: true, dense: dense)
                        .frame(maxWidth: 1080).padding(.horizontal, horizontalPadding)
                        .padding(.bottom, dense ? 12 : 20).padding(.top, 10)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(WorkspaceTheme.background).foregroundStyle(WorkspaceTheme.text)
        .tint(WorkspaceTheme.violet)
        .onReceive(NotificationCenter.default.publisher(for: .agentNewConversation)) { _ in reset() }
        .onChange(of: store.query) { _, query in
            // Another workspace can change the shared query while this view remains mounted.
            // Keep a completed result set intact, and never label its new results as this request.
            if resolving && query.trimmingCharacters(in: .whitespacesAndNewlines) != submittedQuery {
                requestID = UUID(); resolving = false; results = []; interrupted = true
                resultStatus = "检索已在素材库中切换，请重新发送这条需求。"
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("素材助理").font(.system(size: 14, weight: .semibold))
            Text("从一句话开始").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
            Spacer()
            HStack(spacing: 6) {
                Circle().fill(WorkspaceTheme.mint).frame(width: 5, height: 5)
                Text("\(store.snapshot.assets.count) 个素材已登记")
            }.font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
            Button(action: onOpenSettings) {
                Image(systemName: "slider.horizontal.3").frame(width: 30, height: 30)
            }.buttonStyle(.plain).help("素材来源与算力设置").accessibilityLabel("打开设置")
        }
        .padding(.horizontal, 26).frame(height: 50)
        .background(WorkspaceWindowDragArea())
        .overlay(alignment: .bottom) { WorkspaceTheme.border.frame(height: 1) }
    }

    private func welcome(dense: Bool) -> some View {
        VStack(alignment: .leading, spacing: dense ? 22 : 28) {
            VStack(alignment: .leading, spacing: dense ? 12 : 18) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle").foregroundStyle(WorkspaceTheme.violet)
                    Text("YOUR MEDIA, IN CONTEXT").tracking(2.2).foregroundStyle(WorkspaceTheme.muted)
                }.font(.system(size: 10, weight: .medium))
                Text("让每个瞬间，都能被找到。")
                    .font(.system(size: dense ? 30 : 34, weight: .semibold)).tracking(-1.1)
                Text("告诉我你想找什么。画面、动作或一句对白，都可以成为重新发现素材的起点。")
                    .font(.system(size: dense ? 13 : 14)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(5)
            }.padding(.top, dense ? 0 : 10)

            composer(compact: false, dense: dense)

            VStack(alignment: .leading, spacing: 13) {
                Text("试着这样开始").font(.system(size: 11, weight: .medium)).foregroundStyle(WorkspaceTheme.muted)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
                    suggestion("figure.outdoor.cycle", "找到生活中的动作", "把所有小朋友骑车的场景找出来", color: WorkspaceTheme.violet, dense: dense)
                    suggestion("fork.knife", "重访一家人的时光", "找出一家人一起吃饭的片段", color: WorkspaceTheme.mint, dense: dense)
                    suggestion("waveform", "从一句对白出发", "找出说到喝水的片段", color: Color(red: 0.86, green: 0.73, blue: 0.52), dense: dense)
                }
            }

            Button(action: onOpenCreation) {
                HStack(spacing: 15) {
                    Image(systemName: "sparkles.tv").font(.system(size: 21)).foregroundStyle(WorkspaceTheme.violet)
                        .frame(width: 44, height: 44).background(WorkspaceTheme.violet.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 5) {
                        Text("让生活素材，变成英语小故事").font(.system(size: 13, weight: .medium))
                        Text("前往英语工坊，挑选场景并制作动画").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right").foregroundStyle(WorkspaceTheme.muted)
                }.padding(dense ? 14 : 17).background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 13))
                    .overlay(RoundedRectangle(cornerRadius: 13).stroke(WorkspaceTheme.border))
            }.buttonStyle(.plain)

            if !recentRequests.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("最近的需求").font(.system(size: 11, weight: .medium))
                        Spacer()
                        Button("清除记录") { clearRecentRequests() }.buttonStyle(.plain).font(.system(size: 10))
                    }.foregroundStyle(WorkspaceTheme.muted)
                    ForEach(Array(recentRequests.prefix(4))) { request in
                        Button {
                            // A removed source must not silently widen a remembered request.
                            store.searchSourceID = request.sourceID
                            submit(request.query)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "clock.arrow.circlepath").foregroundStyle(WorkspaceTheme.muted)
                                Text(request.query).lineLimit(1).truncationMode(.tail)
                                Spacer()
                                Image(systemName: "arrow.up.left").foregroundStyle(WorkspaceTheme.muted)
                            }.font(.system(size: 12)).padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func suggestion(_ icon: String, _ title: String, _ query: String, color: Color, dense: Bool) -> some View {
        Button { submit(query) } label: {
            VStack(alignment: .leading, spacing: dense ? 8 : 11) {
                Image(systemName: icon).font(.system(size: 17, weight: .medium)).foregroundStyle(color)
                Text(title).font(.system(size: 12, weight: .medium))
                HStack(alignment: .bottom, spacing: 8) {
                    Text(query).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "arrow.up.left").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                }
            }.frame(maxWidth: .infinity, minHeight: dense ? 72 : 90, alignment: .leading).padding(dense ? 14 : 17)
                .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(WorkspaceTheme.border))
        }.buttonStyle(.plain).accessibilityLabel(query)
    }

    private func composer(compact: Bool, dense: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: compact ? 10 : (dense ? 14 : 23)) {
            TextField(compact ? "换个角度，再找一些素材…" : "例如：把所有小朋友骑车的场景都找出来", text: $draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(compact ? 1...3 : 2...4)
                .focused($composerFocused).onSubmit { submit(draft) }
                .accessibilityIdentifier("agent-prompt")
            HStack(spacing: 10) {
                Menu {
                    Button("全部素材来源") { store.searchSourceID = nil }
                    Divider()
                    ForEach(store.snapshot.sources) { source in
                        Button { store.searchSourceID = source.id } label: {
                            if store.searchSourceID == source.id { Label(source.name, systemImage: "checkmark") }
                            else { Text(source.name) }
                        }
                    }
                    Divider()
                    Button("管理素材与算力…", action: onOpenSettings)
                } label: {
                    Label(sourceName, systemImage: "folder").font(.system(size: 11)).lineLimit(1)
                }.menuStyle(.borderlessButton).fixedSize().foregroundStyle(WorkspaceTheme.muted)
                    .accessibilityIdentifier("agent-source-scope")
                Text("画面 + 语音").font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)
                Spacer(minLength: 10)
                if cleanDraft.count > 300 { Text("最多 300 字").font(.system(size: 10)).foregroundStyle(.orange) }
                Button { submit(draft) } label: {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(cleanDraft.isEmpty || cleanDraft.count > 300 ? WorkspaceTheme.raised : WorkspaceTheme.violet,
                                    in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(cleanDraft.isEmpty || cleanDraft.count > 300 ? WorkspaceTheme.muted : WorkspaceTheme.background)
                }.buttonStyle(.plain).disabled(cleanDraft.isEmpty || cleanDraft.count > 300)
                    .keyboardShortcut(.return, modifiers: .command).help("查找素材（⌘↩）")
                    .accessibilityLabel("查找素材").accessibilityIdentifier("agent-submit")
            }
        }.padding(dense ? 16 : 19)
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 17))
            .overlay(RoundedRectangle(cornerRadius: 17).stroke(WorkspaceTheme.violet.opacity(composerFocused ? 0.55 : 0.25)))
            .shadow(color: .black.opacity(0.08), radius: 18, y: 8)
    }

    private var response: some View {
        VStack(alignment: .leading, spacing: 23) {
            HStack {
                Spacer(minLength: 90)
                Text(submittedQuery).font(.system(size: 15)).lineSpacing(5).textSelection(.enabled)
                    .padding(.horizontal, 19).padding(.vertical, 15)
                    .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 15))
            }
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "sparkle").font(.system(size: 17, weight: .medium)).foregroundStyle(WorkspaceTheme.violet)
                    .frame(width: 32, height: 32).background(WorkspaceTheme.violet.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 8) {
                    if resolving {
                        HStack(spacing: 9) {
                            Text("正在理解你的需求").font(.system(size: 16, weight: .semibold))
                            ProgressView().controlSize(.small)
                        }
                        Text("先匹配已有理解，再补充语义检索结果。")
                    } else if interrupted {
                        Text("这次检索已切换").font(.system(size: 18, weight: .semibold)).foregroundStyle(WorkspaceTheme.text)
                        Text("素材库中的搜索已更新。可以重新发送上面的需求，继续查看这组结果。")
                    } else {
                        Text(visibleResults.isEmpty ? "暂时没有找到匹配素材" : "找到 \(visibleResults.count) 个相关素材")
                            .font(.system(size: 18, weight: .semibold)).foregroundStyle(WorkspaceTheme.text)
                        Text(visibleResults.isEmpty ? "可以换一种说法，或扩大素材来源范围。未匹配不代表原片中一定没有这个场景。" : "点击素材，查看相关时间轴片段与详细属性；需要的区间可以继续收集、导出。")
                    }
                }.font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(5)
            }
            HStack(spacing: 10) {
                Label(sourceName, systemImage: "folder")
                Text("·")
                Text(resolving ? "本地初步匹配" : resultStatus)
                Spacer()
                if matchingCount > 0 { Text("\(matchingCount) 个相关区间") }
            }.font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted)

            if let navigationError {
                Label(navigationError, systemImage: "info.circle").font(.system(size: 12)).foregroundStyle(.orange)
            }

            if !visibleResults.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 240, maximum: 420), spacing: 15)], alignment: .leading, spacing: 15) {
                    ForEach(visibleResults) { result in resultCard(result) }
                }
            } else if !resolving {
                VStack(spacing: 12) {
                    Image(systemName: "rectangle.stack.badge.magnifyingglass").font(.system(size: 30, weight: .light)).foregroundStyle(WorkspaceTheme.violet.opacity(0.65))
                    Text("试试具体的动作、场景或对白").font(.system(size: 13, weight: .medium))
                    Text("例如“骑车”“在餐桌旁吃饭”“有人说喝水”").font(.system(size: 12)).foregroundStyle(WorkspaceTheme.muted)
                }.frame(maxWidth: .infinity).padding(.vertical, 48)
                    .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 14))
            }
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "info.circle")
                Text("基于已保存的画面与语音理解匹配。画面为抽样分析，相关区间仍需回看确认。")
            }.font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
        }
    }

    private func resultCard(_ result: LibraryAssetSearchResult) -> some View {
        let first = result.matchedSegments.first
        let visualCount = result.matchedSegments.filter { $0.channel == "visual" }.count
        let audioCount = result.matchedSegments.filter { $0.channel == "audio" }.count
        return Button { openResult(result) } label: {
            VStack(alignment: .leading, spacing: 0) {
                StudioArtwork(asset: result.asset, snapshot: store.snapshot, fit: false, timeMS: first?.startMS ?? 0)
                    .frame(height: 143).clipped()
                    .overlay(alignment: .topLeading) {
                        Image(systemName: result.asset.kind == "image" ? "photo" : result.asset.kind == "audio" ? "waveform" : "play.fill")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 26, height: 26).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 7)).padding(10)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if let first {
                            Text(first.target.rangeLabel).font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 5)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5)).padding(10)
                        }
                    }
                VStack(alignment: .leading, spacing: 11) {
                    Text(result.asset.name).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    Text(first?.text ?? store.selectedSummary(for: result.asset))
                        .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted).lineSpacing(4)
                        .lineLimit(2).frame(height: 34, alignment: .topLeading)
                    HStack(spacing: 9) {
                        if visualCount > 0 { Label("\(visualCount) 画面", systemImage: "viewfinder").foregroundStyle(WorkspaceTheme.violet) }
                        if audioCount > 0 { Label("\(audioCount) 语音", systemImage: "waveform").foregroundStyle(WorkspaceTheme.mint) }
                        if first == nil {
                            Text(result.asset.kind == "image" ? "图片内容匹配" : "摘要相关 · 暂无片段定位").foregroundStyle(WorkspaceTheme.muted)
                        }
                        Spacer(minLength: 0)
                        if openingAssetID == result.asset.id { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "arrow.up.right").foregroundStyle(WorkspaceTheme.muted) }
                    }.font(.system(size: 10, weight: .medium))
                }.padding(15)
            }
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 13))
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(WorkspaceTheme.border))
            .contentShape(RoundedRectangle(cornerRadius: 13))
        }.buttonStyle(.plain).disabled(resolving || openingAssetID != nil).accessibilityIdentifier("agent-result-" + result.asset.id)
            .accessibilityLabel("\(result.asset.name)，\(result.matchingCount) 个相关片段，查看详情")
    }

    private func submit(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 300 else { return }
        let id = UUID(); requestID = id
        navigationID = UUID(); openingAssetID = nil; navigationError = nil
        submittedQuery = query; draft = ""; resolving = true; interrupted = false; resultStatus = ""; results = []
        composerFocused = false
        remember(query)
        store.query = query
        results = store.searchResults // Immediate local matches are for this exact query.
        Task { @MainActor in
            await store.prepareSearch()
            guard requestID == id, store.query.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            results = store.searchResults; resultStatus = store.searchStatus; resolving = false
        }
    }

    private func reset() {
        requestID = UUID(); resolving = false; interrupted = false; submittedQuery = ""; draft = ""; results = []; resultStatus = ""
        navigationID = UUID(); openingAssetID = nil; navigationError = nil
        store.query = ""; composerFocused = true
    }

    private func openResult(_ result: LibraryAssetSearchResult) {
        guard !resolving, openingAssetID == nil else { return }
        let id = UUID(), requestedQuery = submittedQuery, requestedScope = store.searchSourceID, submittedID = requestID
        navigationID = id; openingAssetID = result.asset.id; navigationError = nil
        Task { @MainActor in
            defer { if navigationID == id { openingAssetID = nil } }
            // Restore the evidence query before mounting the detail view. Its selection
            // reconciliation must never run against another workspace's interim matches.
            if store.query != requestedQuery { store.query = requestedQuery }
            await store.prepareSearch()
            guard navigationID == id, requestID == submittedID, store.query == requestedQuery,
                  store.searchSourceID == requestedScope else { return }
            results = store.searchResults; resultStatus = store.searchStatus
            guard let refreshed = store.scopedSearchResults.first(where: { $0.asset.id == result.asset.id }) else {
                navigationError = "素材理解已更新，这个素材不再匹配当前需求。结果集合已刷新。"
                return
            }
            onOpenAsset(refreshed.asset)
        }
    }

    private func remember(_ query: String) {
        var all = (try? JSONDecoder().decode([AgentRecentRequest].self, from: Data(recentRequestsJSON.utf8))) ?? []
        all.removeAll { $0.libraryID == store.snapshot.id && $0.query == query && $0.sourceID == store.searchSourceID }
        all.insert(.init(id: UUID(), libraryID: store.snapshot.id, query: query, sourceID: store.searchSourceID), at: 0)
        if let data = try? JSONEncoder().encode(Array(all.prefix(24))), let json = String(data: data, encoding: .utf8) { recentRequestsJSON = json }
    }

    private func clearRecentRequests() {
        var all = (try? JSONDecoder().decode([AgentRecentRequest].self, from: Data(recentRequestsJSON.utf8))) ?? []
        all.removeAll { $0.libraryID == store.snapshot.id }
        if let data = try? JSONEncoder().encode(all), let json = String(data: data, encoding: .utf8) { recentRequestsJSON = json }
    }
}

private struct AgentRecentRequest: Identifiable, Codable {
    let id: UUID
    let libraryID: String
    let query: String
    let sourceID: String?
}
