import SwiftUI
import UIKit

struct MainTabBar: View {
    @Binding var selection: AppTab
    var isBroadcasting: Bool = false

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.rooms) { tab in
                Button {
                    if selection != tab {
                        selection = tab
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                } label: {
                    tabLabel(for: tab)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selection == tab ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 10)
        .frame(minHeight: 58)
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Color.black.opacity(0.72)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.16))
                .frame(height: 0.5)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func tabLabel(for tab: AppTab) -> some View {
        let on = selection == tab || (tab == .camera && (selection == .map || selection == .live))
        VStack(spacing: tab == .camera ? 4 : 5) {
            if tab == .camera {
                ZStack {
                    Circle()
                        .fill(on || isBroadcasting ? ZohorTheme.gold : Color.white.opacity(0.12))
                        .frame(width: 46, height: 46)
                    Image(systemName: "camera")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(on || isBroadcasting ? Color.black : .white)
                }
                .offset(y: -8)
            } else {
                Image(systemName: symbol(for: tab))
                    .font(.system(size: 20, weight: on ? .semibold : .regular))
                    .frame(width: 24, height: 24)
                Capsule()
                    .fill(on ? ZohorTheme.gold : Color.clear)
                    .frame(width: 16, height: 2)
            }
            Text(tab.title)
                .font(ZohorFont.body(11))
                .lineLimit(1)
        }
        .foregroundStyle(on ? Color.white : Color.white.opacity(0.4))
        .frame(maxWidth: .infinity)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    private func symbol(for tab: AppTab) -> String {
        switch tab {
        case .stories: return "book.closed"
        case .camera: return "camera"
        case .chats: return "bubble.left.and.bubble.right"
        case .map: return "map"
        case .live: return "video"
        }
    }
}

struct ZohorLiveMark: View {
    var isSelected: Bool = false
    var isBroadcasting: Bool = false
    var size: CGFloat = 26
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let liveRed = Color(red: 0.92, green: 0.22, blue: 0.26)

    var body: some View {
        Group {
            if isBroadcasting && !reduceMotion {
                TimelineView(.periodic(from: .now, by: 0.38)) { context in
                    let lit = Int(context.date.timeIntervalSinceReferenceDate / 0.38) % 2 == 0
                    mark(lit: lit)
                }
            } else {
                mark(lit: true)
            }
        }
        .accessibilityHidden(true)
    }

    private func mark(lit: Bool) -> some View {
        ZStack {
            if isBroadcasting {
                Circle()
                    .stroke(liveRed.opacity(lit ? 0.95 : 0.15), lineWidth: 3)
                    .frame(width: size + 14, height: size + 14)
                    .opacity(lit ? 1 : 0.2)
                Circle()
                    .fill(liveRed.opacity(lit ? 0.55 : 0.08))
                    .frame(width: size + 8, height: size + 8)
            }
            Circle()
                .fill(liveRed.opacity(isBroadcasting ? (lit ? 1 : 0.28) : 1))
                .frame(width: size, height: size)
                .shadow(color: liveRed.opacity(isBroadcasting && lit ? 0.9 : 0.25), radius: isBroadcasting && lit ? 8 : 2)
        }
        .frame(width: size + 16, height: size + 16)
    }
}
