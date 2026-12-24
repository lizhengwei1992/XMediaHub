import SwiftUI

struct WorkbenchCreationOverview: View {
    let recent: DirectedCreationRecord?
    let openWorkshop: () -> Void
    let openVoices: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                WorkbenchHeading(title: "创空间", subtitle: "用选好的素材开始制作")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 336), spacing: 20)], spacing: 20) {
                    CreationEntry(title: "儿童场景英语生成", subtitle: "用熟悉的生活片段制作英语动画",
                                  recent: recent, action: openWorkshop) {
                        VStack(spacing: 14) {
                            filmHoles
                            Image(systemName: "captions.bubble").font(.system(size: 44, weight: .light))
                            filmHoles
                        }
                    }
                    CreationEntry(title: "声音克隆", subtitle: "从素材中发现熟悉的声音，试听并确认人物",
                                  recent: nil, action: openVoices) {
                        HStack(spacing: 9) {
                            soundBars
                            Image(systemName: "waveform").font(.system(size: 48, weight: .light))
                            soundBars.scaleEffect(x: -1, y: 1)
                        }
                    }
                    .accessibilityIdentifier("creation.voice-cloning")
                }
            }
            .frame(maxWidth: 1000)
            .padding(34)
            .frame(maxWidth: .infinity)
        }
    }

    private var filmHoles: some View {
        HStack(spacing: 9) {
            ForEach(0..<13, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5).frame(width: 8, height: 5)
            }
        }
        .opacity(0.4)
        .mask(LinearGradient(colors: [.clear, .white, .white, .clear], startPoint: .leading, endPoint: .trailing))
    }

    private var soundBars: some View {
        HStack(spacing: 5) {
            ForEach([8, 17, 11, 26, 15, 36, 22, 43, 29], id: \.self) { height in
                Capsule().frame(width: 4, height: CGFloat(height))
            }
        }
        .mask(LinearGradient(colors: [.white.opacity(0.1), .white.opacity(0.7)], startPoint: .leading, endPoint: .trailing))
    }
}

private struct CreationEntry<Artwork: View>: View {
    let title: String
    let subtitle: String
    let recent: DirectedCreationRecord?
    let action: () -> Void
    @ViewBuilder let artwork: () -> Artwork
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        Button(action: action) {
            VStack(spacing: 0) {
                artwork()
                    .foregroundStyle(WorkbenchStyle.ice)
                    .accessibilityHidden(true)
                    .frame(maxWidth: .infinity, minHeight: 168)
                    .background(RadialGradient(colors: [WorkbenchStyle.ice.opacity(0.16), WorkbenchStyle.ice.opacity(0.025)],
                                               center: .center, startRadius: 6, endRadius: 235))
                    .overlay(alignment: .bottomLeading) {
                        if let recent {
                            Label("最近制作 · \(recent.displayState) · \(recent.createdAt.formatted(date: .abbreviated, time: .shortened))",
                                  systemImage: "clock")
                                .font(.callout.monospacedDigit()).foregroundStyle(WorkbenchStyle.ice)
                                .padding(.horizontal, 20).padding(.bottom, 12)
                        }
                    }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(title).font(.title3.weight(.semibold))
                        Text(subtitle).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(hovered ? WorkbenchStyle.ice : .gray)
                        .accessibilityHidden(true)
                }.padding(20)
            }
            .background(WorkbenchStyle.surface)
            .clipShape(shape)
            .overlay(shape.strokeBorder(hovered ? WorkbenchStyle.ice.opacity(0.65) : .white.opacity(0.10)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
