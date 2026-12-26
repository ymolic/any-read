import AnyDiagnostics
import SwiftUI

public struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var store = ReadLibraryStore.shared
    @State private var selectedTab: Int = 0
    @State private var deepLinkTriggerReview: Bool = false
    @State private var deepLinkVocabDetailId: String? = nil
    @State private var deepLinkOpenScanner: Bool = false
    @State private var dismissModalsToken: Int = 0
    @State private var deepLinkTask: Task<Void, Never>? = nil

    public init() {}

    private static func tabLabel(_ index: Int) -> String {
        switch index {
        case 0: return "library"
        case 1: return "vocab"
        case 2: return "settings"
        default: return "other"
        }
    }

    public var body: some View {
        ZStack {
            LibraryView(
                selectedTab: $selectedTab,
                externalOpenScanner: $deepLinkOpenScanner,
                dismissModalsToken: dismissModalsToken
            )
            .opacity(selectedTab == 0 ? 1 : 0)
            .allowsHitTesting(selectedTab == 0)
            .accessibilityHidden(selectedTab != 0)

            VocabView(
                selectedTab: $selectedTab,
                externalShowReview: $deepLinkTriggerReview,
                externalDetailItemId: $deepLinkVocabDetailId,
                dismissModalsToken: dismissModalsToken
            )
            .opacity(selectedTab == 1 ? 1 : 0)
            .allowsHitTesting(selectedTab == 1)
            .accessibilityHidden(selectedTab != 1)

            SettingsView(selectedTab: $selectedTab, dismissModalsToken: dismissModalsToken)
                .opacity(selectedTab == 2 ? 1 : 0)
                .allowsHitTesting(selectedTab == 2)
                .accessibilityHidden(selectedTab != 2)
        }
        .tint(.primary)
        .preferredColorScheme(store.preferences.colorTheme.preferredColorScheme)
        .modifier(AppUpdateRootHostModifier())
        .onChange(of: store.activeSessionResetToken) { _ in
            dismissModalsToken &+= 1
            Task { @MainActor in
                await AppTheme.tearDownAllModalsAndPopToRoot()
            }
        }
        .onChange(of: selectedTab) { next in
            AppDiagnostics.logger.log(
                .debug,
                module: "app",
                event: "tab_selected",
                fields: ["tab": .string(Self.tabLabel(next))]
            )
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                store.flushPendingDiskWrites()
            }
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
        .onAppear {
            #if DEBUG
            let mode = ProcessInfo.processInfo.environment["ANYREAD_DEBUG_DEMO_LOOKUP"] ?? ""
            if mode == "settings" || mode == "account" || mode == "mcp" || mode == "speech_settings" {
                selectedTab = 2
            } else if mode == "vocab" {
                selectedTab = 1
            } else if mode == "review" {
                selectedTab = 1
                deepLinkTriggerReview = true
            }
            #endif
        }
        .task {
            if store.hasServerToken {
                await store.syncAllFromServer(trigger: "app_launch")
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard let route = AnyReadDeepLink.parse(url) else { return }
        if case .forcedUpdate = AppUpdateService.shared.decision { return }

        deepLinkTask?.cancel()
        SpeechService.shared.stop()
        AudioTrackPlayer.shared.stop()
        deepLinkTriggerReview = false
        deepLinkVocabDetailId = nil
        deepLinkOpenScanner = false
        AppUpdateService.shared.isUpdateSheetPresented = false
        dismissModalsToken &+= 1

        switch route {
        case .startReview:
            AppDiagnostics.logger.log(
                .info,
                module: "app",
                event: "deep_link_opened",
                fields: ["route_target": .string("review")]
            )
        case .openVocabDetail(let id):
            AppDiagnostics.logger.log(
                .info,
                module: "app",
                event: "deep_link_opened",
                fields: [
                    "route_target": .string("vocab_detail"),
                    "item_ref": .string(AppDiagnostics.shortRef(id)),
                ]
            )
        case .openScanner:
            AppDiagnostics.logger.log(
                .info,
                module: "app",
                event: "deep_link_opened",
                fields: ["route_target": .string("scanner")]
            )
        }

        deepLinkTask = Task { @MainActor in
            await AppTheme.tearDownAllModalsAndPopToRoot()
            try? await Task.sleep(nanoseconds: 75_000_000)
            guard !Task.isCancelled else { return }

            switch route {
            case .startReview:
                selectedTab = 1
                deepLinkTriggerReview = true
            case .openVocabDetail(let id):
                selectedTab = 1
                deepLinkVocabDetailId = id
            case .openScanner:
                selectedTab = 0
                deepLinkOpenScanner = true
            }
        }
    }
}
