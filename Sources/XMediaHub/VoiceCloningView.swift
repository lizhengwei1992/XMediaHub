import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers

@MainActor
final class VoiceCloningAudioPlayer: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var sampleID: String?
    @Published private(set) var loading = false
    @Published private(set) var playing = false
    @Published private(set) var elapsed = 0.0
    @Published private(set) var duration = 0.0
    @Published var error: String?
    private var generation = UUID()
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    private func observe(_ item: AVPlayerItem) {
        let token = generation
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 1000), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, token == self.generation, time.seconds.isFinite else { return }
                self.elapsed = time.seconds
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                             object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.playing = false; self.elapsed = self.duration
            }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                                 object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.playbackFailed(token) }
        }
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] current, _ in
            guard current.status == .failed else { return }
            Task { @MainActor [weak self] in self?.playbackFailed(token) }
        }
    }
    private func playbackFailed(_ token: UUID) {
        guard generation == token else { return }
        stop()
        error = "声音播放中断，请检查来源连接后重新试听。"
    }
    deinit {
        if let observer { player.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        player.pause()
    }

    func toggle(_ sample: VoiceCloningManifest.Sample, batch: VoiceCloningBatch) async {
        await toggle(id: sample.id) { try VoiceCloningPaths.audio(sample, batch: batch) }
    }
    func toggleDemo(_ demo: VoiceCloneDemoManifest.Demo, batch: VoiceCloningBatch) async {
        await toggle(id: "demo:" + demo.id) { try VoiceCloningPaths.demoAudio(demo, batch: batch) }
    }
    private func toggle(id: String, resolve: @escaping @Sendable () throws -> URL) async {
        if sampleID == id && !loading && player.currentItem != nil {
            if playing { player.pause(); playing = false }
            else {
                if elapsed >= duration - 0.05 {
                    let token = generation
                    guard await player.seek(to: .zero), generation == token else { return }
                    elapsed = 0
                }
                player.play(); playing = true
            }
            return
        }
        stop(); sampleID = id; loading = true; error = nil
        let token = generation
        do {
            let url = try await Task.detached(priority: .userInitiated) { try resolve() }.value
            let asset = AVURLAsset(url: url)
            let playable = try await asset.load(.isPlayable)
            let duration = try await asset.load(.duration).seconds
            guard playable, duration.isFinite, duration > 0 else { throw VoiceCloningError.missingSample }
            guard token == generation else { return }
            self.duration = duration
            let item = AVPlayerItem(asset: asset)
            observe(item)
            player.replaceCurrentItem(with: item); player.play(); playing = true; loading = false
        } catch { if token == generation { self.error = error.localizedDescription; loading = false } }
    }
    func stop() {
        generation = UUID(); error = nil
        if let observer { player.removeTimeObserver(observer); self.observer = nil }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver); self.failureObserver = nil }
        statusObservation = nil
        player.pause(); player.replaceCurrentItem(with: nil)
        playing = false; loading = false; sampleID = nil; elapsed = 0; duration = 0
    }
}

struct VoiceCloningView: View {
    @ObservedObject var catalog: WorkbenchCatalog
    @StateObject private var store = VoiceCloningStore()
    @State private var selected: VoiceCloningGroup?
    @State private var filter: VoiceCloningFilter = .pending
    @State private var personID = ""
    @StateObject private var demoAudio = VoiceCloningAudioPlayer()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                WorkbenchHeading(title: "声音克隆", subtitle: "查看声音匹配结果，试听并确认新的人物片段")
                Spacer()
                Button { chooseManifest() } label: { Label("导入批次", systemImage: "square.and.arrow.down") }
                    .disabled(store.loading || store.state == nil).accessibilityIdentifier("voice.import")
                Button { Task { await store.refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .disabled(store.loading || store.state == nil).accessibilityIdentifier("voice.refresh")
            }
            if let batch = store.batch {
                summary(batch)
                HStack {
                    Picker("显示", selection: $filter) {
                        ForEach(VoiceCloningFilter.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).frame(maxWidth: 450)
                        .accessibilityIdentifier("voice.identity-filter")
                    if !store.voicePeople.isEmpty {
                        Picker("人物", selection: $personID) {
                            Text("所有人物").tag("")
                            ForEach(store.voicePeople) { Text($0.name).tag($0.id) }
                        }.frame(maxWidth: 180).accessibilityIdentifier("voice.person-filter")
                    }
                    Spacer()
                    if store.batches.count > 1 {
                        Picker("批次", selection: Binding(get: { batch.id }, set: { store.selectBatch($0) })) {
                            ForEach(store.batches) { Text($0.manifest.title).tag($0.id) }
                        }.frame(maxWidth: 250)
                    }
                }
            }
            if store.loading {
                HStack { ProgressView().controlSize(.small); Text("正在读取声音批次，已保存的标注仍可查看…").font(.caption).foregroundStyle(.secondary) }
            }
            if let error = store.error { Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange).textSelection(.enabled) }
            if let notice = store.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if store.batch == nil {
                ContentUnavailableView("准备第一批声音", systemImage: "waveform",
                    description: Text("声音分析完成后刷新或导入批次。系统会提供匿名候选组，等你试听并确认人物。"))
            } else {
                ScrollView {
                    if let batch = store.batch, let demos = batch.cloneDemos, !filteredDemos(demos).isEmpty {
                        clonePreviews(demos, batch: batch)
                    }
                    if filter == .clean {
                        Text("单人优选（自动评估）：音质较好，模型支持单人说话，且已关联人物。仍需试听确认；不会自动加入克隆参考。")
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 10)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270, maximum: 400), spacing: 16)], spacing: 16) {
                        ForEach(visibleGroups) { group in
                            VoiceCloningGroupCard(group: group, ignored: filter == .ignored) { demoAudio.stop(); selected = group }
                        }
                    }.padding(.bottom, 16)
                    if visibleGroups.isEmpty {
                        Text(emptyMessage)
                            .foregroundStyle(.secondary).padding(30)
                    }
                }
            }
            Text("身份标注与声音质量分别保存。机器匹配不会自动成为人工参考样本；新标注不会自动启动下一轮识别或训练。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(26).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: catalog.db?.libraryID) {
            store.bind(libraryID: catalog.db?.libraryID)
            await loadPeople()
            guard !Task.isCancelled, store.state?.libraryID == catalog.db?.libraryID, catalog.db != nil else { return }
            await store.refresh()
        }
        .onChange(of: catalog.revision) { _, _ in Task { await loadPeople() } }
        .onChange(of: store.referencedPersonIDs) { _, _ in Task { await loadPeople() } }
        .onChange(of: store.voicePeople.map(\.id)) { _, ids in
            if !personID.isEmpty && !ids.contains(personID) { personID = "" }
        }
        .onChange(of: catalog.db?.libraryID) { _, _ in selected = nil; personID = ""; demoAudio.stop() }
        .onChange(of: store.batch?.id) { _, _ in selected = nil; personID = ""; demoAudio.stop() }
        .onChange(of: store.state?.reviews) { _, _ in demoAudio.stop() }
        .onChange(of: personID) { _, _ in demoAudio.stop() }
        .onDisappear { demoAudio.stop() }
        .sheet(item: $selected) { group in
            if let batch = store.batch, let libraryID = store.state?.libraryID {
                VoiceCloningGroupReview(group: group, batch: batch, libraryID: libraryID, store: store, catalog: catalog) { selected = nil }
            }
        }
    }

    private func summary(_ batch: VoiceCloningBatch) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(batch.manifest.title).font(.headline)
            Text("\(batch.manifest.sourceLabel) · 分析 \(batch.manifest.coverage.videoCount) 段视频 · \(Int(batch.manifest.coverage.analyzedSeconds / 60)) 分钟 · \(batch.manifest.samples.count) 段声音")
                .font(.callout)
            Text(batch.manifest.coverage.description).font(.caption).foregroundStyle(.secondary)
            let counts = store.identityCounts
            let ignored = batch.manifest.samples.count - counts.values.reduce(0, +)
            Text("机器匹配 \(counts[.matched, default: 0]) 段 · 待确认 \(counts[.suggested, default: 0] + counts[.unknown, default: 0]) 段 · 人工确认 \(counts[.confirmed, default: 0]) 段 · 已忽略 \(ignored) 段")
                .font(.callout).foregroundStyle(WorkbenchStyle.ice).accessibilityIdentifier("voice.identity-summary")
            Text("候选组不等于实际人数；同一个人可以分在多组，可关联同一姓名。质量标签是自动估计，仍需试听。")
                .font(.caption).foregroundStyle(.secondary)
            if !referenceSets(batch).isEmpty {
                Text("依据参考批次：" + referenceSets(batch).map { String($0.prefix(16)) }.joined(separator: "、"))
                    .font(.caption).foregroundStyle(.secondary).help(referenceSets(batch).joined(separator: "\n"))
                Text("识别结果保留生成时的参考依据；后续更正标注不会自动重算本批结果。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkbenchStyle.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private var visibleGroups: [VoiceCloningGroup] {
        store.groups(filter: filter, personID: personID.isEmpty ? nil : personID)
    }

    private func filteredDemos(_ manifest: VoiceCloneDemoManifest) -> [VoiceCloneDemoManifest.Demo] {
        manifest.demos.filter { personID.isEmpty || (store.canonicalPeople[$0.personID]?.id ?? $0.personID) == personID }
    }
    private func clonePreviews(_ manifest: VoiceCloneDemoManifest, batch: VoiceCloningBatch) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("克隆音色试听").font(.headline)
            Text("AI 生成的测试音频 · 不是原片录音。用已确认的声音作为参考，试听音色与发音是否自然。")
                .font(.caption).foregroundStyle(.secondary)
            if let error = demoAudio.error { Text(error).font(.caption).foregroundStyle(.orange) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 400), spacing: 16)], spacing: 16) {
                ForEach(filteredDemos(manifest)) { demo in
                    cloneCard(demo, batch: batch)
                }
            }
            Text("模型：\(manifest.model) · 参考版本：\(manifest.referenceSetID)")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }.padding(.bottom, 22).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cloneCard(_ demo: VoiceCloneDemoManifest.Demo, batch: VoiceCloningBatch) -> some View {
        let id = "demo:" + demo.id
        let issue = store.demoReferenceIssue(demo)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(store.personName(id: demo.personID, fallback: demo.personName) ?? demo.personName).font(.title3.weight(.medium))
                Spacer()
                Text("AI 生成").font(.caption).foregroundStyle(WorkbenchStyle.ice)
            }
            Text(demo.text).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            if let issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button {
                    guard store.demoReferenceIssue(demo) == nil else { return }
                    Task { await demoAudio.toggleDemo(demo, batch: batch) }
                } label: {
                    Label(demoAudio.sampleID == id && demoAudio.playing ? "暂停" : "试听音色",
                          systemImage: demoAudio.sampleID == id && demoAudio.playing ? "pause.circle.fill" : "play.circle.fill")
                }.disabled(issue != nil || (demoAudio.sampleID == id && demoAudio.loading))
                    .accessibilityIdentifier("voice.demo.play.\(demo.id)")
                Spacer()
                Text("\(demo.durationSeconds, specifier: "%.1f") 秒 · \(demo.referenceSampleIDs.count) 段参考")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if demoAudio.sampleID == id {
                if demoAudio.loading { ProgressView("正在读取试听…").controlSize(.small) }
                else { ProgressView(value: min(demoAudio.elapsed, demoAudio.duration), total: max(0.1, demoAudio.duration)) }
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
            .background(WorkbenchStyle.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private func loadPeople() async {
        guard let database = catalog.db else { return }
        do {
            let ids = store.referencedPersonIDs
            let revision = catalog.revision
            let (people, canonical) = try await Task.detached {
                let people = try database.namedPeople()
                var canonical: [String: CatalogPerson] = [:]
                for id in ids { canonical[id] = try database.canonicalPerson(id: id) }
                return (people, canonical)
            }.value
            guard catalog.db === database, catalog.revision == revision, store.referencedPersonIDs == ids else { return }
            store.people = people
            store.canonicalPeople = canonical
        } catch { store.error = error.localizedDescription }
    }
    private var emptyMessage: String {
        if !personID.isEmpty { return "所选人物在“\(filter.title)”中没有声音片段。请切换人物或筛选条件。" }
        switch filter {
        case .pending: return "本批次没有待确认的声音。可切换“已识别”查看其他结果。"
        case .identified: return "本批次还没有机器匹配或人工确认的声音。"
        case .clean: return "当前人物还没有符合单人优选条件的片段；可在“待确认”中继续试听标注。"
        case .ignored: return "没有已忽略的声音。"
        case .all: return "本批次暂无声音候选。"
        }
    }
    private func referenceSets(_ batch: VoiceCloningBatch) -> [String] {
        Array(Set(batch.manifest.samples.compactMap { $0.recognition?.referenceSetID })).sorted()
    }
    private func chooseManifest() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.canChooseDirectories = false
        panel.message = "选择声音分析产出的 manifest.json"
        panel.begin { response in
            guard response == .OK, let manifest = panel.url else { return }
            let source = NSOpenPanel(); source.canChooseDirectories = true; source.canChooseFiles = false
            source.message = "选择原视频所在的素材共享根目录（不是声音输出目录）"
            source.begin { response in
                guard response == .OK, let root = source.url else { return }
                Task { await store.importManifest(manifest, sourceRoot: root) }
            }
        }
    }
}

private struct VoiceCloningGroupCard: View {
    let group: VoiceCloningGroup
    let ignored: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: group.identityStatus == .unknown ? "waveform" : "person.wave.2")
                        .font(.system(size: 26, weight: .light)).foregroundStyle(WorkbenchStyle.ice)
                    Spacer()
                    Text(ignored ? "已忽略" : group.identityStatus.label)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(group.title).font(.title3.weight(.medium))
                if group.identityStatus == .matched {
                    Text("自动关联，尚未经你确认").font(.caption).foregroundStyle(.secondary)
                } else if group.identityStatus == .unknown {
                    Text("尚未认出，请试听确认").font(.caption).foregroundStyle(.secondary)
                }
                Text("\(group.samples.count) 段 · \(Int(group.samples.reduce(0) { $0 + $1.seconds })) 秒")
                    .font(.callout).foregroundStyle(.secondary)
                Text(group.samples.first?.transcript?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "打开试听，确认熟悉的声音")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2).frame(height: 40, alignment: .topLeading)
                HStack { Label("试听与标注", systemImage: "play.circle"); Spacer(); Image(systemName: "chevron.right") }
                    .font(.caption).foregroundStyle(WorkbenchStyle.ice)
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkbenchStyle.surface, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.09)))
        }.buttonStyle(.plain).accessibilityIdentifier("voice.group.\(group.id)")
    }
}

private struct VoiceCloningSourcePreview: Identifiable {
    let id = UUID()
    let url: URL
    let request: PlaybackRequest
}

private struct VoiceCloningGroupReview: View {
    let group: VoiceCloningGroup
    let batch: VoiceCloningBatch
    let libraryID: String
    @ObservedObject var store: VoiceCloningStore
    @ObservedObject var catalog: WorkbenchCatalog
    let close: () -> Void
    @StateObject private var audio = VoiceCloningAudioPlayer()
    @State private var name = ""
    @State private var chosenPerson = ""
    @State private var saving = false
    @State private var loadingSource = false
    @State private var sourcePreview: VoiceCloningSourcePreview?
    @State private var issue: String?
    @State private var removed: Set<String> = []
    private var samples: [VoiceCloningManifest.Sample] { group.samples.filter { !removed.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(group.title).font(.title2.weight(.medium))
                    Text("请试听几段；混入别人的片段可移出，稍后单独标注。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(); Button("完成", action: close).keyboardShortcut(.cancelAction).disabled(saving)
            }
            if let issue = issue ?? audio.error { Text(issue).foregroundStyle(.orange).font(.callout) }
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(samples) { sample in
                        sampleRow(sample)
                    }
                }
            }.disabled(saving)
            Divider()
            HStack {
                TextField("这是谁？填写姓名或称呼", text: $name).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("voice.person.name")
                    .onChange(of: name) { _, text in
                        if let person = store.people.first(where: { $0.id == chosenPerson }), person.name != text {
                            chosenPerson = ""
                        }
                    }
                Picker("关联人物", selection: $chosenPerson) {
                    Text("选择已有姓名").tag("")
                    ForEach(store.people) { Text($0.name).tag($0.id) }
                }.frame(width: 200).onChange(of: chosenPerson) { _, id in
                    if let person = store.people.first(where: { $0.id == id }) { name = person.name }
                }
                Button("确认全部 \(samples.count) 段声音") { Task { await confirm() } }
                    .buttonStyle(.borderedProminent).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving || samples.isEmpty)
                    .accessibilityIdentifier("voice.person.confirm")
            }.disabled(saving)
            Text("确认姓名不会把录音自动加入克隆训练集。所有修改仅保存在本机索引。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24).frame(minWidth: 700, idealWidth: 820, minHeight: 560, idealHeight: 680)
        .background(WorkspaceTheme.background).foregroundStyle(WorkspaceTheme.text)
        .onAppear {
            if let personID = group.personID {
                chosenPerson = store.people.contains(where: { $0.id == personID }) ? personID : ""
                name = store.personName(id: personID, fallback: group.title) ?? ""
            } else if let suggested = group.suggestedPersonID {
                // Preselection is a form hint only; no persisted review changes
                // until the user explicitly presses the confirmation button.
                chosenPerson = store.people.contains(where: { $0.id == suggested }) ? suggested : ""
                name = store.personName(id: suggested, fallback: group.suggestedPersonName) ?? ""
            }
        }
        .onDisappear { audio.stop() }
        .sheet(item: $sourcePreview) { preview in
            VStack(alignment: .trailing) {
                Button("关闭") { sourcePreview = nil }.keyboardShortcut(.cancelAction)
                NativeMediaPlayer(url: preview.url, assetID: preview.request.assetID, request: preview.request)
            }.padding(16).frame(width: 850, height: 540)
        }
    }

    private func sampleRow(_ sample: VoiceCloningManifest.Sample) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(store.identityLabel(for: sample)).font(.caption).foregroundStyle(WorkbenchStyle.ice)
            HStack(alignment: .top, spacing: 14) {
                Button { issue = nil; Task { await audio.toggle(sample, batch: batch) } } label: {
                    Image(systemName: audio.sampleID == sample.id && audio.playing ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 32)).foregroundStyle(WorkbenchStyle.ice)
                }.buttonStyle(.plain).disabled(loadingSource || (audio.sampleID == sample.id && audio.loading))
                    .accessibilityLabel(audio.sampleID == sample.id && audio.playing ? "暂停声音片段" : "试听声音片段")
                    .accessibilityIdentifier("voice.play.\(sample.id)")
                VStack(alignment: .leading, spacing: 6) {
                    Text(sample.transcript?.nilIfEmpty ?? "未提供转录，请以原声为准").font(.callout).textSelection(.enabled)
                    Text(sourceName(sample) + "  ·  " + time(sample.startMs) + "–" + time(sample.endMs))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Menu {
                    Button("移出，单独待确认") { perform { try store.separate(sample.id); removed.insert(sample.id); audio.stop() } }
                    let ignored = store.review(sample.id).ignored
                    Button(ignored ? "恢复声音片段" : "忽略声音片段") {
                        perform { try store.ignore([sample.id], ignored: !ignored); removed.insert(sample.id); audio.stop() }
                    }
                } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).frame(width: 24)
            }
            if audio.sampleID == sample.id {
                if audio.loading { ProgressView("正在读取声音…").controlSize(.small) }
                else { ProgressView(value: min(audio.elapsed, audio.duration), total: max(0.1, audio.duration)) }
            }
            HStack {
                Label(sample.quality.label, systemImage: sample.quality.tier == "good" ? "checkmark.circle" : "ear")
                    .foregroundStyle(sample.quality.tier == "poor" ? Color.orange : WorkbenchStyle.ice)
                Text("· " + sample.quality.overlapLabel).foregroundStyle(.secondary)
                Spacer()
                Button("回看原片") { Task { await openSource(sample) } }.disabled(loadingSource)
            }.font(.caption)
            if sample.quality.singleSpeaker != nil {
                Text(sample.quality.singleSpeakerLabel).font(.caption).foregroundStyle(.secondary)
            }
            if !sample.quality.reasons.isEmpty {
                Text(sample.quality.reasons.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
            if let recognition = sample.recognition {
                DisclosureGroup("查看识别依据") {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("声音相似度 \(recognition.score, specifier: "%.3f") · 与其他人物的差距 \(recognition.margin, specifier: "%.3f")")
                        Text("相似度是声音特征的比较分数，不是身份正确的概率。")
                        Text("参考样本 \(recognition.referenceCount) 段 · 参考批次：\(recognition.referenceSetID)")
                        ForEach(Array(recognition.reasons.enumerated()), id: \.offset) { _, reason in Text(reason) }
                        Text("方法：" + recognition.method)
                        if store.review(sample.id).personID != nil || store.review(sample.id).isolated {
                            Text("以上为生成时的机器结果；当前人工确认或移出操作优先。")
                        }
                    }.font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }.font(.caption).foregroundStyle(.secondary)
            }
            if !sample.quality.metrics.isEmpty {
                DisclosureGroup("自动评估详情") {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(sample.quality.metrics.keys.sorted(), id: \.self) { key in
                            if key != "halfReliability" { Text(metric(key, quality: sample.quality)) }
                        }
                        Text("方法：" + sample.quality.method)
                    }.font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.padding(14).background(WorkbenchStyle.surface, in: RoundedRectangle(cornerRadius: 12))
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); issue = nil } catch { issue = error.localizedDescription }
    }
    private func confirm() async {
        guard !saving else { return }
        saving = true; defer { saving = false }
        do {
            guard store.state?.libraryID == libraryID, store.batch?.id == batch.id else { throw VoiceCloningError.wrongLibrary }
            let person = try await catalog.ensureVoicePerson(name: name)
            guard store.state?.libraryID == libraryID, store.batch?.id == batch.id else { throw VoiceCloningError.wrongLibrary }
            try store.confirm(sampleIDs: samples.map(\.id), person: person)
            close()
        } catch { issue = error.localizedDescription }
    }
    private func openSource(_ sample: VoiceCloningManifest.Sample) async {
        loadingSource = true; issue = nil; audio.stop(); defer { loadingSource = false }
        do {
            let url = try await Task.detached(priority: .userInitiated) { try VoiceCloningPaths.source(sample, batch: batch) }.value
            sourcePreview = VoiceCloningSourcePreview(url: url,
                request: PlaybackRequest(assetID: sample.sourceID, seconds: Double(sample.startMs) / 1000, endSeconds: Double(sample.endMs) / 1000))
        } catch { issue = error.localizedDescription }
    }
    private func sourceName(_ sample: VoiceCloningManifest.Sample) -> String {
        batch.manifest.sources.first { $0.id == sample.sourceID }.map { URL(fileURLWithPath: $0.relativePath).lastPathComponent } ?? "来源未知"
    }
    private func time(_ ms: Int) -> String { String(format: "%02d:%02d.%01d", ms / 60000, ms / 1000 % 60, ms / 100 % 10) }
    private func metric(_ key: String, quality: VoiceCloningManifest.Quality) -> String {
        let value = quality.metrics[key] ?? 0
        let labels = ["durationSeconds": "片段时长（秒）", "clipFraction": "削波比例", "rmsDBFS": "平均电平（dBFS）",
                      "dnsSig": "人声音质估计", "dnsBak": "背景干净度估计", "dnsOvr": "整体音质估计",
                      "halfSimilarity": "前后段音色相似度"]
        if key == "halfSimilarity", quality.metrics["halfReliability"] == 0 { return "前后段音色相似度：片段较短，未评估" }
        if key == "clipFraction" { return "削波比例：" + String(format: "%.2f%%", value * 100) }
        return (labels[key] ?? key) + "：" + String(format: "%.3f", value)
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
