import SwiftUI

/// People keep human reference labels separate from automatic associations.
/// This screen never starts extraction or writes back into original files.
struct WorkbenchPeopleView: View {
    @ObservedObject var catalog: WorkbenchCatalog
    var inspect: (CatalogAsset) -> Void
    @State private var pending: [CatalogPersonGroup] = []
    @State private var confirmed: [CatalogPersonGroup] = []
    @State private var names: [CatalogPerson] = []
    @State private var stats: CatalogPeopleStats?
    @State private var review: CatalogPersonGroup?
    @State private var selectedAsset: CatalogAsset?
    @State private var showingIgnored = false
    @State private var pendingLimit = 12
    @State private var showingPending = true
    @State private var confirmedLimit = 24
    @State private var includeSinglePending = false
    @State private var loading = false
    @State private var issue: String?
    @State private var generation = UUID()
    private var visiblePendingCount: Int {
        guard let stats else { return pending.count }
        return includeSinglePending ? stats.pendingGroups : stats.pendingMultiGroups
    }
    private var pendingTitle: String {
        stats == nil ? "待确认" : "待确认 \(visiblePendingCount.formatted()) 组"
    }
    private var confirmedTitle: String {
        guard let stats else { return "已命名" }
        return "已命名 \(stats.confirmedPeople.formatted()) 人"
    }
    private var singleCount: Int { stats?.pendingSingleFaces ?? 0 }
    private var sectionPicker: some View {
        Picker("人物分类", selection: $showingPending) {
            Text(pendingTitle).tag(true)
            Text(confirmedTitle).tag(false)
        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
            .accessibilityIdentifier("people.section")
    }
    @ViewBuilder private var singleFilter: some View {
        if showingPending && singleCount > 0 {
            Toggle("显示零散面孔", isOn: $includeSinglePending)
                .toggleStyle(.checkbox).font(.callout).disabled(loading)
                .help("另有 \(singleCount.formatted()) 组仅包含一张面孔，暂无姓名建议。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                WorkbenchHeading(title: "人物", subtitle: showingPending
                    ? "选一组熟悉的面孔，核对后添加姓名。"
                    : "选择人物查看相关素材或修改姓名。")
                Spacer(minLength: 0)
                if loading && stats != nil { ProgressView().controlSize(.small).frame(height: 30) }
                Menu {
                    Button("已忽略的人物", systemImage: "eye.slash") { showingIgnored = true }
                    Button("刷新", systemImage: "arrow.clockwise") { Task { await reload() } }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 30, height: 30)
                }.menuStyle(.borderlessButton).frame(width: 34)
                    .accessibilityLabel("人物管理").accessibilityIdentifier("people.manage")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { sectionPicker; singleFilter }
                VStack(alignment: .leading, spacing: 10) { sectionPicker; singleFilter }
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            if stats == nil && loading {
                ProgressView("正在整理人物…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if showingPending {
                            if pending.isEmpty {
                                ContentUnavailableView("暂无待确认的分组", systemImage: "person.crop.circle.badge.checkmark",
                                    description: Text(!includeSinglePending && singleCount > 0
                                        ? "勾选“显示零散面孔”还可查看 \(singleCount.formatted()) 张面孔。"
                                        : "新增的面孔会出现在这里。"))
                                    .frame(maxWidth: .infinity).padding(.vertical, 30)
                            } else {
                                groupGrid(pending)
                            }
                            if pending.count < visiblePendingCount {
                                Button("查看更多") { pendingLimit += 12; Task { await reload() } }
                                    .buttonStyle(.bordered).disabled(loading)
                            }
                        } else if confirmed.isEmpty {
                            ContentUnavailableView("还没有已命名的人物", systemImage: "person.crop.circle.badge.plus",
                                description: Text("在“待确认”中为熟悉的人添加姓名。"))
                                .frame(maxWidth: .infinity).padding(.vertical, 30)
                        } else {
                            groupGrid(confirmed)
                            if confirmed.count < (stats?.confirmedPeople ?? 0) {
                                Button("查看更多人物") { confirmedLimit += 24; Task { await reload() } }
                                    .buttonStyle(.bordered).disabled(loading)
                            }
                        }
                    }.padding(.bottom, 20)
                }
            }
        }
        .padding(.horizontal, 26).padding(.top, 30).padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: catalog.revision) { if review == nil { await reload() } }
        .onChange(of: includeSinglePending) { _, _ in pendingLimit = 12; Task { await reload() } }
        .sheet(item: $review, onDismiss: {
            if let asset = selectedAsset {
                selectedAsset = nil
                inspect(asset)
            }
            Task { await reload() }
        }) { group in
            PeopleReviewSheet(catalog: catalog, group: group, people: names, didChange: { await reload() }) { asset in
                selectedAsset = asset
                review = nil
            }
        }
        .sheet(isPresented: $showingIgnored, onDismiss: { Task { await reload() } }) {
            PeopleIgnoredSheet(catalog: catalog, didChange: { await reload() })
        }
    }

    private func groupGrid(_ groups: [CatalogPersonGroup]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 238, maximum: 330), spacing: 14)], spacing: 14) {
            ForEach(groups) { group in PeopleGroupCard(group: group) { review = group } }
        }
    }

    @MainActor private func reload() async {
        guard let database = catalog.db else { return }
        let token = UUID(), pendingCount = pendingLimit, confirmedCount = confirmedLimit, includeSingles = includeSinglePending
        generation = token; loading = true
        defer { if generation == token { loading = false } }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                func groups(confirmed: Bool, count: Int) throws -> [CatalogPersonGroup] {
                    var result: [CatalogPersonGroup] = []
                    while result.count < count {
                        let size = min(200, count - result.count)
                        let page = try database.peopleGroups(isConfirmed: confirmed, includeSinglePending: includeSingles,
                                                             limit: size, offset: result.count)
                        result.append(contentsOf: page)
                        if page.count < size { break }
                    }
                    return result
                }
                return (try groups(confirmed: false, count: pendingCount),
                 try groups(confirmed: true, count: confirmedCount),
                 try database.namedPeople(), try database.peopleStats())
            }.value
            guard !Task.isCancelled, generation == token, catalog.db === database else { return }
            pending = result.0; confirmed = result.1; names = result.2; stats = result.3; issue = nil
        } catch { if generation == token { issue = error.localizedDescription } }
    }
}

private struct PeopleGroupCard: View {
    let group: CatalogPersonGroup
    var action: () -> Void
    @State private var hovered = false
    private var title: String? { group.name ?? group.suggestedPersonName.map { "可能是" + $0 } }
    private var countLabel: String {
        group.isConfirmed ? "\(group.photoCount.formatted()) 份素材" : "\(group.photoCount.formatted()) 张照片"
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    ForEach(Array(group.sampleFaces.prefix(4))) { face in
                        Color.clear.aspectRatio(1, contentMode: .fit)
                            .overlay { WorkbenchImage(url: face.thumbnailURL, symbol: "person.crop.circle", maxPixel: 160) }
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.10)))
                    }
                    if group.sampleFaces.isEmpty {
                        Image(systemName: "person.crop.circle").font(.largeTitle).foregroundStyle(.secondary)
                    }
                    if group.sampleFaces.count < 4 { Spacer(minLength: 0) }
                }.frame(height: 56)
                HStack(spacing: 8) {
                    if let title {
                        Text(title).font(.headline).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(countLabel).font(.callout).foregroundStyle(.secondary).fixedSize()
                    } else {
                        Text(countLabel).font(.headline)
                        Spacer(minLength: 0)
                        Text("核对").font(.callout).foregroundStyle(WorkbenchStyle.ice)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(WorkbenchStyle.ice)
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkbenchStyle.surface.opacity(hovered ? 1 : 0.65), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(hovered ? WorkbenchStyle.ice.opacity(0.55) : .white.opacity(0.09)))
                .contentShape(RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .help(group.isConfirmed ? "查看\(group.name ?? "人物")的相关素材" : "核对这组面孔并添加姓名")
            .accessibilityIdentifier("people.group." + group.id)
            .accessibilityLabel("\(group.name ?? group.suggestedPersonName.map { "可能是" + $0 } ?? "待确认人物")，\(group.photoCount)\(group.isConfirmed ? "份素材" : "张照片")")
            .accessibilityHint(group.isConfirmed ? "查看照片或整理姓名" : "检查人脸样例并添加姓名")
    }
}

private struct PersonAssetGallery: View {
    @ObservedObject var catalog: WorkbenchCatalog
    let personID: String
    let inspect: (CatalogAsset) -> Void
    @State private var assets: [CatalogAsset] = []
    @State private var loading = false
    @State private var more = false
    @State private var issue: String?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 136, maximum: 208), spacing: 12)], spacing: 14) {
                ForEach(assets) { asset in
                    Button { inspect(asset) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Color.clear.aspectRatio(1.5, contentMode: .fit)
                                .overlay { WorkbenchImage(url: asset.thumbnailURL, symbol: asset.kind == "video" ? "film" : "photo") }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            Label(asset.filename, systemImage: asset.kind == "video" ? "film" : "photo")
                                .font(.callout).lineLimit(1).truncationMode(.middle)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(asset.relativePath)
                        .accessibilityLabel("查看素材 " + asset.filename)
                }
            }
            if loading {
                ProgressView().controlSize(.small).padding()
            } else if let issue {
                Text(issue).foregroundStyle(.orange)
                Button("重试") { Task { await load() } }
            } else if assets.isEmpty {
                ContentUnavailableView("暂无关联素材", systemImage: "person.crop.rectangle",
                    description: Text("在素材详情中添加人物标签，或确认识别到的人脸。"))
            } else if more {
                Button("加载更多素材") { Task { await load() } }.padding()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .task { await load() }
    }

    private func load() async {
        guard !loading, let db = catalog.db else { return }
        loading = true; issue = nil
        defer { loading = false }
        let id = personID, cursor = assets.last, size = 60
        do {
            let page = try await Task.detached(priority: .userInitiated) {
                try db.assetsForPerson(id, after: cursor, limit: size + 1)
            }.value
            guard !Task.isCancelled, catalog.db === db else { return }
            assets += page.prefix(size)
            more = page.count > size
        } catch { issue = error.localizedDescription }
    }
}

struct PeopleReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var catalog: WorkbenchCatalog
    let group: CatalogPersonGroup
    let people: [CatalogPerson]
    var didChange: () async -> Void
    var inspect: (CatalogAsset) -> Void
    @State private var reviewingFaces = false
    @State private var faces: [CatalogFace] = []
    @State private var focusedID: String?
    @State private var selected = Set<String>()
    @State private var original: CatalogAsset?
    @State private var originalIssue: String?
    @State private var name = ""
    @State private var existingID = ""
    @State private var mergeTargetID = ""
    @State private var showingMerge = false
    @State private var loading = false
    @State private var saving = false
    @State private var hasMore = false
    @State private var issue: String?
    @State private var feedback: String?
    @State private var faceLimit = 12
    @State private var initialSelectionMade = false
    @State private var sheetSize = WorkspaceWindowPlacement.reviewSheetSize(
        preferred: NSSize(width: 940, height: 680),
        visibleFrame: NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768))
    @FocusState private var nameFocused: Bool
    private var focused: CatalogFace? { faces.first { $0.id == focusedID } }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var alternatives: [CatalogPerson] { people.filter { $0.id != group.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(24)
            Divider()
            if group.isConfirmed {
                Picker("人物浏览方式", selection: $reviewingFaces) {
                    Text("相关素材").tag(false)
                    Text("核对人脸").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 270)
                    .padding(.top, 14).disabled(saving)
            }
            if group.isConfirmed && !reviewingFaces {
                PersonAssetGallery(catalog: catalog, personID: group.id, inspect: inspect)
                    .padding(20).disabled(saving)
            } else {
                GeometryReader { geometry in
                    let columns = geometry.size.width >= 660
                    let layout = columns ? AnyLayout(HStackLayout(alignment: .top, spacing: 24)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                    layout {
                        faceCollection.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        originalPreview.frame(width: columns ? 310 : nil, height: columns ? nil : 200)
                    }.padding(24)
                }
            }
            Divider()
            footer.padding(.horizontal, 24).padding(.vertical, 18)
        }
        .frame(width: sheetSize.width, height: sheetSize.height)
        .background(WorkbenchStyle.rail)
        .accessibilityIdentifier("people.review")
        .interactiveDismissDisabled(saving)
        .task {
            name = group.name ?? ""
            existingID = group.isConfirmed ? "" : (group.suggestedPersonID ?? "")
            await reloadFaces()
        }
        .task(id: focusedID) { await loadOriginal() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                Text(group.isConfirmed ? (group.name ?? "人物") : group.suggestedPersonName.map { "这是\($0)吗？" } ?? "认识这个人吗？")
                    .font(.system(size: 23, weight: .medium)).lineLimit(2)
                Text(group.isConfirmed ? "查看自动关联和手动标注的素材，或核对识别到的人脸。" : "勾选你能认出的脸，再确认姓名。点击照片可查看原图。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if group.isConfirmed {
                Menu {
                    if !alternatives.isEmpty { Button("合并人物") { showingMerge = true; mergeTargetID = "" } }
                    Button("忽略此人", systemImage: "eye.slash") {
                        let id = group.id
                        mutate(close: true) { try $0.ignorePerson(id: id) }
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 28, height: 28) }
                    .menuStyle(.borderlessButton).frame(width: 30).disabled(saving)
                    .accessibilityLabel("整理此人物")
            }
            Button(group.isConfirmed ? "关闭" : "稍后") { dismiss() }
                .keyboardShortcut(.cancelAction).disabled(saving)
        }
    }

    private var faceCollection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(group.isConfirmed ? "已关联的人脸" : "选择认识的面孔").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small) }
                if !selected.isEmpty {
                    Button("取消选择") { selected.removeAll() }.font(.caption)
                }
            }
            if faces.isEmpty && !loading {
                ContentUnavailableView(group.isConfirmed ? "没有可核对的人脸" : "本组已整理完成", systemImage: "checkmark.circle",
                    description: Text(group.isConfirmed ? "手动标注的照片或视频可在“相关素材”中查看。" : "可以关闭此页，继续确认其他人物。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 112), spacing: 12)], spacing: 16) {
                        ForEach(faces) { face in
                            faceCell(face)
                        }
                    }.padding(.vertical, 3)
                    if hasMore {
                        Button("加载更多人脸") { faceLimit += 24; Task { await reloadFaces() } }
                            .buttonStyle(.bordered).disabled(loading).padding(.top, 14)
                    }
                }
            }
            if !selected.isEmpty {
                selectionActions
            }
        }
    }

    private func faceCell(_ face: CatalogFace) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Button { focusedID = face.id } label: {
                WorkbenchImage(url: face.thumbnailURL, symbol: "person.crop.square", maxPixel: 240)
                    .aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(focusedID == face.id ? WorkbenchStyle.ice : .white.opacity(0.08), lineWidth: focusedID == face.id ? 2 : 1))
            }.buttonStyle(.plain)
                .accessibilityIdentifier("people.face." + face.id)
                .accessibilityLabel("查看来源照片：\(face.filename)")
                .accessibilityAddTraits(focusedID == face.id ? .isSelected : [])
            HStack(spacing: 5) {
                Toggle("选择此人脸", isOn: Binding(get: { selected.contains(face.id) }, set: { chosen in
                    if chosen { selected.insert(face.id) } else { selected.remove(face.id) }
                })).labelsHidden().toggleStyle(.checkbox).disabled(saving)
                    .frame(minWidth: 24, minHeight: 28)
                    .accessibilityLabel("选择 \(face.filename) 中的人脸")
                Text(face.filename).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }

        }
    }

    private var selectionActions: some View {
        HStack(spacing: 12) {
            Text("已选 \(selected.count) 张").font(.callout.weight(.medium))
            Spacer()
            if group.isConfirmed {
                Button("确认是此人") {
                    let ids = Array(selected), personID = group.id, personName = group.name ?? ""
                    mutate(feedback: "已记住这些面孔。") { _ = try $0.confirmFaces(ids, name: personName, personID: personID) }
                }.buttonStyle(.bordered).disabled(saving)
                    .accessibilityIdentifier("people.review.confirm-selected")
                Button("这些不是此人") {
                    let ids = Array(selected)
                    mutate(feedback: "已移出，可以重新确认这些面孔。") { try $0.unassignFaces(ids) }
                }.buttonStyle(.bordered).disabled(saving)
            } else {
                Button("忽略此人", systemImage: "eye.slash") {
                    let ids = Array(selected)
                    mutate(close: true) { _ = try $0.ignoreUnknownFaces(ids) }
                }.buttonStyle(.bordered).disabled(saving)
                    .help("用选中的面孔记住此人，以后认出时不再提示；可随时恢复")
                    .accessibilityIdentifier("people.review.ignore-selected")
            }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkbenchStyle.surface, in: RoundedRectangle(cornerRadius: 9))
    }

    private var originalPreview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("对应原图").font(.callout.weight(.medium))
            if let original {
                PeopleOriginalImage(asset: original, face: focused)
                    .frame(maxWidth: .infinity).frame(minHeight: 130, idealHeight: 220, maxHeight: 270)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .accessibilityLabel("当前人脸所在的原始照片")
                VStack(alignment: .leading, spacing: 5) {
                    Text(original.filename).font(.callout).lineLimit(2).textSelection(.enabled)
                    Text([original.captureDay, original.sourceName].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button { inspect(original) } label: {
                    Label("查看素材详情", systemImage: "arrow.up.right.square")
                }.buttonStyle(.bordered).disabled(saving)
            } else {
                ContentUnavailableView(originalIssue == nil ? "选择一个人脸" : "原图暂不可用", systemImage: "photo",
                                       description: Text(originalIssue ?? "右侧会显示它所在的照片。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let issue {
                Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            } else if let feedback {
                Label(feedback, systemImage: "checkmark.circle").font(.callout).foregroundStyle(WorkbenchStyle.ice)
            }
            if showingMerge {
                mergeControls
            } else {
                namingControls
            }
        }
    }

    private var namingControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("姓名").font(.callout.weight(.medium))
                TextField("输入姓名或昵称", text: $name).textFieldStyle(.roundedBorder)
                    .focused($nameFocused).disabled(saving || !existingID.isEmpty).frame(maxWidth: 300)
                    .accessibilityIdentifier("people.review.name")
                    .onSubmit { saveName() }
                if !group.isConfirmed && !people.isEmpty {
                    Picker("已有姓名", selection: $existingID) {
                        Text("新建姓名").tag("")
                        ForEach(people) { person in Text(person.name).tag(person.id) }
                    }.labelsHidden().frame(maxWidth: 190).disabled(saving)
                }
                Spacer(minLength: 0)
                if saving { ProgressView().controlSize(.small) }
                Button(saveTitle) { saveName() }
                    .buttonStyle(.borderedProminent).tint(WorkbenchStyle.ice)
                    .disabled(saving || loading || (group.isConfirmed ? (cleanName.isEmpty || cleanName == group.name) : (selected.isEmpty || (cleanName.isEmpty && existingID.isEmpty))))
                    .accessibilityIdentifier("people.review.confirm")
                    .keyboardShortcut(.defaultAction)
            }
            Text(group.isConfirmed ? "修改姓名会同步到相关素材。" : "仅确认勾选的面孔，其余照片会按新的参考继续识别。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var saveTitle: String {
        if group.isConfirmed { return "保存姓名" }
        return existingID.isEmpty ? "确认并命名" : "确认并关联"
    }

    private var mergeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("将此人物合并到已有的人物，使用对方的姓名。").font(.callout)
            HStack(spacing: 12) {
                Picker("合并到", selection: $mergeTargetID) {
                    Text("选择人物").tag("")
                    ForEach(alternatives) { person in Text(person.name).tag(person.id) }
                }.frame(maxWidth: 350).disabled(saving)
                Spacer()
                Button("取消合并") { showingMerge = false }.disabled(saving)
                Button("确认合并") {
                    let source = group.id, target = mergeTargetID
                    mutate(close: true) { try $0.mergePeople(sourceID: source, into: target) }
                }.buttonStyle(.borderedProminent).tint(WorkbenchStyle.ice)
                    .disabled(mergeTargetID.isEmpty || saving)
            }
        }
    }

    private func saveName() {
        guard !saving, !loading else { return }
        if group.isConfirmed {
            guard !cleanName.isEmpty, cleanName != group.name else { return }
            let id = group.id, chosenName = cleanName
            mutate(close: true) { try $0.renamePerson(id: id, name: chosenName) }
        } else {
            let target = people.first { $0.id == existingID }
            let chosenName = target?.name ?? cleanName, ids = Array(selected)
            guard !chosenName.isEmpty, !ids.isEmpty else { return }
            mutate(close: true) { _ = try $0.confirmFaces(ids, name: chosenName, personID: target?.id) }
        }
    }

    private func mutate(close: Bool = false, feedback message: String? = nil,
                        _ operation: @escaping @Sendable (CatalogDatabase) throws -> Void) {
        guard !saving, let database = catalog.db else { return }
        saving = true; issue = nil; feedback = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try operation(database) }.value
                guard catalog.db === database else { dismiss(); return }
                selected.removeAll(); feedback = message
                await catalog.refreshChanges()
                await didChange()
                if close { dismiss() } else { await reloadFaces() }
            } catch { issue = error.localizedDescription }
            saving = false
        }
    }

    @MainActor private func reloadFaces() async {
        guard let database = catalog.db else { return }
        loading = true
        defer { loading = false }
        let id = group.id, confirmed = group.isConfirmed, limit = faceLimit
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                var result: [CatalogFace] = []
                while result.count < limit + 1 {
                    let size = min(200, limit + 1 - result.count)
                    let page = try database.peopleFaces(groupID: id, isConfirmed: confirmed, limit: size, offset: result.count)
                    result.append(contentsOf: page)
                    if page.count < size { break }
                }
                return result
            }.value
            guard !Task.isCancelled, catalog.db === database else { return }
            faces = Array(result.prefix(limit)); hasMore = result.count > limit
            selected.formIntersection(Set(faces.map(\.id)))
            if !faces.contains(where: { $0.id == focusedID }) { focusedID = faces.first?.id }
            if !initialSelectionMade, !group.isConfirmed, let first = faces.first {
                selected = [first.id]; initialSelectionMade = true
            }
        } catch { issue = error.localizedDescription }
    }

    @MainActor private func loadOriginal() async {
        original = nil; originalIssue = nil
        guard let face = focused, let database = catalog.db else { return }
        do {
            let asset = try await Task.detached(priority: .userInitiated) { try database.asset(id: face.assetID) }.value
            guard !Task.isCancelled, focusedID == face.id, catalog.db === database else { return }
            original = asset
            if asset == nil { originalIssue = "素材不在当前目录索引中。" }
        } catch { if !Task.isCancelled { originalIssue = error.localizedDescription } }
    }
}

/// Ignoring a person persists their identity, not just one pending observation.
private struct PeopleIgnoredSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var catalog: WorkbenchCatalog
    var didChange: () async -> Void
    @State private var people: [CatalogPerson] = []
    @State private var samples: [String: [CatalogFace]] = [:]
    @State private var loading = false
    @State private var saving = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("已忽略的人物").font(.title2.weight(.medium))
                    Text("认出这些人时，不再提示，也不显示人物标签。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            }
            Divider()
            if loading && people.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if people.isEmpty {
                ContentUnavailableView("没有已忽略的人物", systemImage: "eye",
                    description: Text("不想整理的人可以忽略，需要时从这里恢复。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(people) { person in
                            HStack(spacing: 14) {
                                HStack(spacing: -8) {
                                    ForEach(samples[person.id, default: []].prefix(3)) { face in
                                        WorkbenchImage(url: face.thumbnailURL, symbol: "person.crop.circle", maxPixel: 120)
                                            .frame(width: 48, height: 48).clipShape(Circle())
                                            .overlay(Circle().strokeBorder(WorkbenchStyle.rail, lineWidth: 2))
                                    }
                                }
                                Text(person.name).font(.callout)
                                Spacer()
                                Button("恢复") { restore(person.id) }.buttonStyle(.bordered).disabled(saving)
                                    .accessibilityIdentifier("people.ignored.restore." + person.id)
                            }.padding(14).background(WorkbenchStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
            }
            if let issue { Text(issue).font(.callout).foregroundStyle(.orange) }
        }.padding(24).frame(width: 650, height: 480).background(WorkbenchStyle.rail)
            .interactiveDismissDisabled(saving).accessibilityIdentifier("people.ignored")
            .task { await reload() }
    }

    @MainActor private func reload() async {
        guard let db = catalog.db else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let people = try db.ignoredPeople()
                var samples: [String: [CatalogFace]] = [:]
                for person in people { samples[person.id] = try db.ignoredPersonFaces(id: person.id, limit: 3) }
                return (people, samples)
            }.value
            guard !Task.isCancelled, catalog.db === db else { return }
            people = result.0; samples = result.1; issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func restore(_ id: String) {
        guard !saving, let db = catalog.db else { return }
        saving = true
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try db.restorePerson(id: id) }.value
                guard catalog.db === db else { dismiss(); return }
                await catalog.refreshChanges(); await didChange(); await reload()
            } catch { issue = error.localizedDescription }
            saving = false
        }
    }
}

/// Uses the EXIF-corrected decoded dimensions, not raw metadata dimensions, so
/// the face marker stays on the image even for portrait HEIC and letterboxing.
private struct PeopleOriginalImage: View {
    let asset: CatalogAsset
    let face: CatalogFace?
    @State private var image: CGImage?
    @State private var loading = true

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                WorkbenchStyle.surface
                if let image {
                    let scale = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
                    let fitted = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                    Image(decorative: image, scale: 1).resizable()
                        .frame(width: fitted.width, height: fitted.height)
                        .overlay(alignment: .topLeading) {
                            if let face, face.bbox.count == 4 {
                                RoundedRectangle(cornerRadius: 3)
                                    .strokeBorder(WorkbenchStyle.ice, lineWidth: 2)
                                    .shadow(color: .black.opacity(0.65), radius: 1)
                                    .frame(width: fitted.width * face.bbox[2], height: fitted.height * face.bbox[3])
                                    .offset(x: fitted.width * face.bbox[0], y: fitted.height * face.bbox[1])
                            }
                        }
                } else if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Label("原图暂不可用", systemImage: "photo").font(.callout).foregroundStyle(.secondary)
                }
            }.frame(width: geometry.size.width, height: geometry.size.height)
        }.accessibilityElement(children: .ignore)
            .accessibilityIdentifier("people.original")
            .accessibilityLabel("对应原图")
            .accessibilityValue(image != nil ? "原图已加载，人脸定位已显示" : (loading ? "原图加载中" : "原图暂不可用"))
        .task(id: asset.versionID) {
            loading = true; image = nil
            let result = await MediaSpaceImageCache.shared.image(at: asset.url, maxPixel: 1200, version: asset.versionID)
            guard !Task.isCancelled else { return }
            image = result; loading = false
        }
    }
}
