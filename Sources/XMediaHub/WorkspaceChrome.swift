import SwiftUI

/// Shared presentation only; each workspace owns its existing data and tasks.
enum WorkspaceTheme {
    static let background = Color(red: 0.055, green: 0.064, blue: 0.086)
    static let panel = Color(red: 0.074, green: 0.086, blue: 0.114)
    static let raised = Color(red: 0.100, green: 0.114, blue: 0.153)
    static let border = Color.white.opacity(0.085)
    static let text = Color(red: 0.91, green: 0.93, blue: 0.98)
    static let muted = Color(red: 0.56, green: 0.60, blue: 0.69)
    static let violet = Color(red: 0.66, green: 0.61, blue: 1)
    static let mint = Color(red: 0.41, green: 0.85, blue: 0.83)
}

struct WorkspaceNavigation: View {
    @Binding var page: String
    var isCreating = false
    var assetCount = 0
    var selectionCount = 0
    var width: CGFloat = 200
    var onNewConversation: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 23)).foregroundStyle(WorkspaceTheme.violet)
                VStack(alignment: .leading, spacing: 4) {
                    Text("XmediaHub").font(.system(size: 16, weight: .semibold)).tracking(-0.4)
                    Text("YOUR MEDIA, CONNECTED").font(.system(size: 7, weight: .semibold)).tracking(1.2).foregroundStyle(WorkspaceTheme.muted)
                }
            }.padding(.horizontal, 18).padding(.top, 48).padding(.bottom, 24)
                .background(WorkspaceWindowDragArea())
            Button(action: onNewConversation) {
                HStack { Image(systemName: "plus"); Text("新的查找"); Spacer(); Image(systemName: "square.and.pencil").foregroundStyle(WorkspaceTheme.muted) }
                    .font(.system(size: 12, weight: .medium)).padding(12)
                    .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(WorkspaceTheme.border))
            }.buttonStyle(.plain).keyboardShortcut("n", modifiers: [.command, .shift])
                .accessibilityIdentifier("workspace-new-conversation").padding(.horizontal, 14).padding(.bottom, 24)
            Text("工作空间").font(.system(size: 10, weight: .medium)).foregroundStyle(WorkspaceTheme.muted).padding(.horizontal, 23).padding(.bottom, 10)
            nav("对话", icon: "bubble.left.and.text.bubble.right", value: "agent", key: "1")
            nav("素材库", icon: "square.grid.2x2", value: "library", key: "2", badge: String(assetCount))
            nav("英语工坊", icon: "sparkles.tv", value: "creation", key: "3", badge: isCreating ? "制作中" : nil)
            nav("素材空间", icon: "map", value: "space", key: "4", badge: "实验")
            Spacer()
            VStack(alignment: .leading, spacing: 9) {
                HStack { Image(systemName: "bookmark"); Text("已收集片段"); Spacer(); Text(String(selectionCount)).monospacedDigit() }
                    .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.muted)
                Text("理解留在本机，原件留在原处。")
                    .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.muted.opacity(0.8))
            }.padding(16).background(WorkspaceTheme.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 10)).padding(14)
            Rectangle().fill(WorkspaceTheme.border).frame(height: 1).padding(.horizontal, 16)
            nav("设置", icon: "slider.horizontal.3", value: "settings", key: ",")
                .padding(.vertical, 9)
            HStack { Text("LOCAL FIRST").tracking(1.5); Spacer(); Text("DEMO") }
                .font(.system(size: 8, weight: .medium)).foregroundStyle(WorkspaceTheme.muted.opacity(0.65)).padding(.horizontal, 22).padding(.bottom, 18)
        }.frame(width: width).foregroundStyle(WorkspaceTheme.text).background(WorkspaceTheme.panel)
            .overlay(alignment: .trailing) { Rectangle().fill(WorkspaceTheme.border).frame(width: 1) }
    }
    private func nav(_ title: String, icon: String, value: String, key: KeyEquivalent, badge: String? = nil) -> some View {
        Button { page = value } label: {
            HStack(spacing: 11) {
                Image(systemName: icon).font(.system(size: 15)).frame(width: 20)
                Text(title).font(.system(size: 12, weight: page == value ? .semibold : .medium))
                Spacer()
                if let badge { Text(badge).font(.system(size: 10)).monospacedDigit().foregroundStyle(WorkspaceTheme.muted) }
            }.padding(.horizontal, 12).frame(height: 42)
                .foregroundStyle(page == value ? WorkspaceTheme.text : WorkspaceTheme.muted)
                .background(page == value ? WorkspaceTheme.violet.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .leading) {
                    if page == value { RoundedRectangle(cornerRadius: 2).fill(WorkspaceTheme.violet).frame(width: 3, height: 18).padding(.leading, -2) }
                }.contentShape(Rectangle())
        }.buttonStyle(.plain).keyboardShortcut(key, modifiers: .command)
            .accessibilityIdentifier("workspace-tab-" + value)
            .accessibilityAddTraits(page == value ? [.isSelected] : [])
            .padding(.horizontal, 14).padding(.bottom, 4)
    }
}
