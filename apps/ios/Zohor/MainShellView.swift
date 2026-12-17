import SwiftUI

struct MainShellView: View {
    @EnvironmentObject private var appState: AppState

    private var showsRooms: Bool {
        !appState.liveImmersed && !appState.showAccount && appState.selectedTab != .map && appState.selectedTab != .live
    }

    var body: some View {
        ZStack {
            ZohorDusk()
            tabBody
            if appState.showAccount {
                ProfileScreen()
                    .lahzaBackSwipe { appState.showAccount = false }
            }
        }
        .preferredColorScheme(.dark)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showsRooms {
                MainTabBar(selection: $appState.selectedTab, isBroadcasting: appState.isBroadcasting)
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
    }

    @ViewBuilder
    private var tabBody: some View {
        switch appState.selectedTab {
        case .stories:
            StoriesHome()
        case .camera:
            CameraRoom()
        case .chats:
            ChatScreen()
        case .map:
            MapScreen()
                .safeAreaInset(edge: .top, spacing: 0) {
                    RoomBackBar(title: "الخريطة") { appState.selectedTab = .camera }
                }
                .lahzaBackSwipe { appState.selectedTab = .camera }
        case .live:
            LiveScreen()
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !appState.liveImmersed {
                        RoomBackBar(title: "البث") { appState.selectedTab = .camera }
                    }
                }
                .lahzaBackSwipe {
                    if !appState.liveImmersed { appState.selectedTab = .camera }
                }
        }
    }
}

struct RoomBackBar: View {
    let title: String
    let back: () -> Void

    var body: some View {
        HStack {
            Button(action: back) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 14, weight: .semibold))
                    Text("رجوع")
                        .font(ZohorFont.body(15))
                }
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("رجوع")
            Spacer()
            Text(title)
                .font(ZohorFont.title(17))
                .foregroundStyle(.white)
            Spacer()
            Color.clear.frame(width: 64, height: 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.55))
    }
}
