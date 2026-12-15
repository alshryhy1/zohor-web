import SwiftUI

struct MainShellView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showFirstLook = false

    var body: some View {
        ZStack {
            ZohorDusk()
            tabBody

            if showFirstLook {
                LahzaFirstLookSheet(
                    onPick: { tab in
                        appState.selectedTab = tab
                    },
                    onDismiss: {
                        showFirstLook = false
                    }
                )
                .transition(.opacity)
                .zIndex(20)
            }
        }
        .preferredColorScheme(.dark)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !appState.liveImmersed {
                MainTabBar(selection: $appState.selectedTab, isBroadcasting: appState.isBroadcasting)
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .onAppear {
            if LahzaFirstLook.shouldPresent {
                showFirstLook = true
            }
        }
    }

    @ViewBuilder
    private var tabBody: some View {
        switch appState.selectedTab {
        case .moments:
            MomentsScreen()
        case .map:
            MapScreen()
        case .chat:
            ChatScreen()
        case .live:
            LiveScreen()
        case .profile:
            ProfileScreen()
        }
    }
}
