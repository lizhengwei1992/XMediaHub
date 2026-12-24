import SwiftUI

/// A single library backs conversation results, timeline details, and settings.
/// Changing a page never reopens the database or discards an in-flight export.
struct WorkspaceShell: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var creation: CreationStore
    @Binding var page: String
    @State private var inspectionID: UUID?
    @State private var inspectingFromConversation = false
    @StateObject private var mediaSpace = MediaSpaceStore()

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                WorkspaceNavigation(page: $page, isCreating: creation.job?.isActive == true,
                                    assetCount: store.snapshot.assets.count, selectionCount: store.snapshot.selections.count,
                                    width: geometry.size.width < 1220 ? 188 : 200) {
                    page = "agent"
                    NotificationCenter.default.post(name: .agentNewConversation, object: nil)
                }
                ZStack {
                    AgentHomeView(store: store, onOpenAsset: { asset in
                        store.selectedAssetID = asset.id
                        inspectionID = UUID()
                        inspectingFromConversation = true
                        page = "library"
                    }, onOpenCreation: { page = "creation" }, onOpenSettings: { page = "settings" })
                        .opacity(page == "agent" ? 1 : 0).allowsHitTesting(page == "agent")
                        .disabled(page != "agent")
                        .accessibilityHidden(page != "agent")
                    VStack(spacing: 0) {
                        if inspectingFromConversation {
                            HStack(spacing: 12) {
                                Button { page = "agent" } label: { Label("返回查找结果", systemImage: "arrow.left") }
                                    .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.violet)
                                    .accessibilityIdentifier("agent-back-to-results")
                                Text(store.query).foregroundStyle(WorkspaceTheme.muted).lineLimit(1)
                                Spacer()
                            }.font(.system(size: 11)).padding(.horizontal, 22).padding(.vertical, 13)
                                .background(WorkspaceTheme.background)
                        }
                        LibraryDemoView(store: store, inspectionID: inspectionID, isWorkspaceActive: page == "library")
                    }.opacity(page == "library" ? 1 : 0).allowsHitTesting(page == "library")
                        .disabled(page != "library")
                        .accessibilityHidden(page != "library")
                    if page == "creation" { CreationView(store: creation) }
                    if page == "space" {
                        MediaSpaceView(store: mediaSpace)
                            .task { await mediaSpace.load() }
                    }
                    if page == "settings" { WorkspaceSettingsView(store: store) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14))
            }.background(WorkspaceTheme.panel).preferredColorScheme(.dark)
        }
    }
}
