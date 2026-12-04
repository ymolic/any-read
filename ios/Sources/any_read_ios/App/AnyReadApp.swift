import SwiftUI

@main
public struct AnyReadApp: App {
    public init() {
        // Hydrate persisted account/preferences first so lifecycle.start() configures the active user scope
        // before emitting app.launch, store.loaded, and dict.opened in exact order.
        _ = ReadLibraryStore.shared
        AppDiagnostics.lifecycle.start()
        ReadLibraryStore.shared.emitStartupDiagnostics()
        LocalDictionaryEngine.shared.warmUpAndLog()
    }

    public var body: some Scene {
        WindowGroup {
            MainTabView()
        }
    }
}
