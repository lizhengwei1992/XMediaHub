import SwiftUI

struct PhotoAnalysisEntry: View {
    let db: CatalogDatabase
    let revision: Int
    let busy: Bool
    @EnvironmentObject private var jobs: PhotoAnalysisStore
    let scope: PhotoAnalysisScope
    @State private var coverage: PhotoAnalysisCoverage?
    @State private var failed = false
    private struct Key: Hashable {
        let scope: PhotoAnalysisScope
        let revision: Int
    }

    var body: some View {
        // Keep the task attached to a concrete container during the first load.
        // A Group with no visible branch does not start a SwiftUI task.
        VStack(alignment: .leading, spacing: 0) {
            if let coverage, coverage.total > 0 {
                HStack(spacing: 12) {
                    ProgressView(value: Double(coverage.described), total: Double(coverage.total))
                        .progressViewStyle(.linear).frame(width: 74)
                        .accessibilityLabel("照片画面描述覆盖率")
                    Text("含子目录 · 照片描述 \(coverage.described) / \(coverage.total)")
                        .monospacedDigit().foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if coverage.pending > 0 || jobs.active {
                        Button {
                            jobs.open(scope)
                        } label: {
                            Label(jobs.active ? "查看分析进度" : "补充画面描述", systemImage: "photo.badge.plus")
                        }.controlSize(.small).disabled(busy)
                            .accessibilityIdentifier("photo-analysis.open")
                    } else {
                        Label("已覆盖", systemImage: "checkmark.circle")
                    }
                }.font(.callout)
            } else if failed {
                Label("读取照片描述数量失败，请重新打开目录。", systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            } else if coverage == nil {
                Text("正在统计照片描述…").font(.callout).foregroundStyle(.secondary)
            }
        }
        .task(id: Key(scope: scope, revision: revision)) {
            let value = try? await Task.detached(priority: .utility) { [db, scope] in try db.photoCoverage(in: scope) }.value
            guard !Task.isCancelled else { return }
            coverage = value
            failed = value == nil
        }
    }
}

struct PhotoAnalysisSheet: View {
    @ObservedObject var catalog: WorkbenchCatalog
    @ObservedObject var jobs: PhotoAnalysisStore
    @State private var limit = 5
    @State private var coverage: PhotoAnalysisCoverage?
    @State private var expanded = false
    @Environment(\.dismiss) private var dismiss

    private var title: String {
        if let batch = jobs.batch { return batch.title }
        guard let scope = jobs.selected, let source = catalog.sources.first(where: { $0.id == scope.sourceID }) else { return "所选目录" }
        return source.name + (scope.folder.isEmpty ? "" : "/" + scope.folder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("补充画面描述").font(.title2.weight(.semibold))
            Text(title).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            if let coverage {
                Text("含子目录，共 \(coverage.total) 张照片 · 已有描述 \(coverage.described) 张 · 待补充 \(coverage.pending) 张")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if !jobs.active {
                        Picker("本批上限", selection: $limit) {
                            ForEach([1,5,10,20], id: \.self) { Text("\($0) 张").tag($0) }
                        }
                        .pickerStyle(.segmented).frame(maxWidth: 350).disabled(jobs.busy)
                        .onChange(of: limit) { _, _ in jobs.clear(); expanded = false }
                        Text("按文件路径选择缺少描述的照片。检查时只发送资料库、来源和批次编号，不运行模型。")
                            .foregroundStyle(.secondary)
                    }
                    if let plan = jobs.batch {
                        DisclosureGroup("本批照片（\(plan.items.count) 张）", isExpanded: $expanded) {
                            ForEach(plan.items, id: \.versionID) { item in
                                Text(item.relativePath).lineLimit(1).truncationMode(.middle).help(item.relativePath)
                                    .frame(maxWidth: .infinity, alignment: .leading).font(.caption)
                            }
                        }
                        if !plan.model.isEmpty {
                            Text("节点模型 · " + plan.model).font(.callout).foregroundStyle(.secondary)
                        }
                        if jobs.active || jobs.processed > 0 {
                            ProgressView(value: Double(jobs.processed), total: Double(plan.items.count)) {
                                Text("已处理 \(jobs.processed) / \(plan.items.count)")
                            }
                            Text("已保存 \(jobs.saved) 张 · 已有描述 \(jobs.skipped) 张 · 失败 \(jobs.failures.count) 张")
                                .monospacedDigit()
                        }
                    }
                    HStack {
                        if jobs.busy { ProgressView().controlSize(.small) }
                        if !jobs.message.isEmpty { Text(jobs.message).fontWeight(.medium) }
                    }
                    ForEach(Array((jobs.issues + jobs.failures).enumerated()), id: \.offset) { item in
                        Label(item.element, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                    Text(jobs.active
                         ? "关闭窗口后任务会在算力节点继续。停止时保留已保存的描述。"
                         : "开始后，算力节点从 NAS 只读打开原图，参考已确认的人物和近似地区。生成的描述可以搜索，可能有误。不会改动原片或人物标注。")
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
            }
            Divider()
            HStack {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if jobs.active {
                    Button(jobs.stopping ? "正在停止…" : "停止本批") { Task { await jobs.update(.stop) } }
                        .disabled(jobs.stopping || jobs.busy)
                    Button("刷新进度") { Task { await jobs.update() } }.disabled(jobs.busy)
                } else if jobs.ready {
                    Button("开始分析 \(jobs.batch?.items.count ?? 0) 张") { Task { await jobs.start() } }
                        .buttonStyle(.borderedProminent).disabled(jobs.busy || catalog.busy)
                        .accessibilityIdentifier("photo-analysis.start")
                } else {
                    Button(jobs.issues.isEmpty ? "检查分析条件" : "重新检查") { Task { await jobs.check(limit: limit) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(jobs.busy || catalog.busy || coverage?.pending == 0 || !jobs.canCheck)
                        .accessibilityIdentifier("photo-analysis.check")
                }
            }
        }
        .padding(24).frame(width: 540, height: 505)
        .task(id: catalog.revision) {
            guard let db = catalog.db, let scope = jobs.selected else { return }
            let value = try? await Task.detached { try db.photoCoverage(in: scope) }.value
            if !Task.isCancelled { coverage = value }
        }
    }
}
