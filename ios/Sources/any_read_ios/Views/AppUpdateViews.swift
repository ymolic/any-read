import AnyDiagnostics
import Darwin
import SwiftUI
import UIKit

@MainActor
public final class AppUpdateService: ObservableObject {
    public static let shared = AppUpdateService()

    private enum InstallHandoffState {
        case idle
        case waitingForSystemPrompt
        case systemPromptVisible
        case suspendedWaitingSystemInstall
        case exitingToHomeScreen
    }

    @Published public private(set) var decision: AppUpdateDecision = .upToDate
    @Published public private(set) var isChecking: Bool = false
    @Published public private(set) var isInstalling: Bool = false
    @Published public private(set) var statusMessage: String?
    @Published public var isUpdateSheetPresented: Bool = false

    private let dismissedBuildKey = "anyread.ota.dismissedBuild"
    private var lastManifest: OTAVersionsManifest?
    private var lastCheckTime: CFAbsoluteTime = 0
    private var handoffState: InstallHandoffState = .idle
    private var handoffGeneration: UInt64 = 0
    private var activeInstallTraceId: String?
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        self.session = URLSession(configuration: config)
        registerLifecycleObservers()
    }

    private func registerLifecycleObservers() {
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleWillResignActive()
                }
            }
        }
        for name in [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleDidBecomeActive()
                }
            }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidEnterBackground()
            }
        }
    }

    public var localVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.5"
    }

    public var localBuild: Int {
        let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    public var bundleId: String {
        Bundle.main.bundleIdentifier ?? "app.anyread.ios"
    }

    public var appKey: String {
        (Bundle.main.infoDictionary?["AnyOTAAppKey"] as? String) ?? "anyread"
    }

    public var hasConfiguredUpdateFeed: Bool {
        versionsURL != nil
    }

    private var versionsURL: URL? {
        #if DEBUG
        if let debugURL = ProcessInfo.processInfo.environment["ANY_OTA_VERSIONS_URL_DEBUG"],
           AppUpdatePolicy.isValidHTTPSURL(debugURL) {
            return URL(string: debugURL)
        }
        #endif
        guard let raw = Bundle.main.infoDictionary?["AnyOTAVersionsURL"] as? String,
              AppUpdatePolicy.isValidHTTPSURL(raw) else {
            return nil
        }
        return URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var dismissedBuild: Int {
        get { UserDefaults.standard.integer(forKey: dismissedBuildKey) }
        set { UserDefaults.standard.set(newValue, forKey: dismissedBuildKey) }
    }

    public func checkIfNeeded(force: Bool = false) async {
        #if DEBUG
        if let mock = ProcessInfo.processInfo.environment["ANY_OTA_MOCK_JSON"],
           !mock.isEmpty,
           let data = mock.data(using: .utf8),
           let manifest = try? JSONDecoder().decode(OTAVersionsManifest.self, from: data) {
            applyManifest(manifest, manualCheck: force, traceId: AppDiagnostics.newTraceId(), elapsedMS: 0)
            return
        }
        #endif

        guard let url = versionsURL else {
            if force {
                statusMessage = "当前为本地开发包"
                AppDiagnostics.logger.log(
                    .debug,
                    module: "update",
                    event: "check_skipped_dev_bundle",
                    fields: ["manual": .bool(true), "local_build": .integer(Int64(localBuild))]
                )
            }
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        if !force && (isChecking || (now - lastCheckTime < 20 && lastManifest != nil)) {
            return
        }

        let trace = AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        isChecking = true
        if force { statusMessage = nil }
        defer { isChecking = false }

        AppDiagnostics.logger.log(
            .debug,
            module: "update",
            event: "check_started",
            traceId: trace,
            fields: ["manual": .bool(force), "local_build": .integer(Int64(localBuild))]
        )

        do {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.timeoutInterval = 8
            let (data, response) = try await session.data(for: req)
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                AppDiagnostics.logger.log(
                    .warning,
                    module: "update",
                    event: "check_failed",
                    traceId: trace,
                    fields: [
                        "manual": .bool(force),
                        "http_status": .integer(Int64(code)),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
                if force { statusMessage = "检查更新失败，请稍后重试" }
                return
            }
            let manifest = try JSONDecoder().decode(OTAVersionsManifest.self, from: data)
            lastCheckTime = CFAbsoluteTimeGetCurrent()
            applyManifest(manifest, manualCheck: force, traceId: trace, elapsedMS: elapsed)
        } catch {
            AppDiagnostics.logger.log(
                .warning,
                module: "update",
                event: "check_failed",
                traceId: trace,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "manual": .bool(force),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
            if force {
                statusMessage = "网络不可用，无法检查更新"
            }
        }
    }

    private func applyManifest(_ manifest: OTAVersionsManifest, manualCheck: Bool, traceId: String, elapsedMS: Int64) {
        lastManifest = manifest
        let next = AppUpdatePolicy.evaluate(
            manifest: manifest,
            appKey: appKey,
            bundleId: bundleId,
            localBuild: localBuild,
            dismissedBuild: dismissedBuild
        )
        decision = next
        if manualCheck {
            statusMessage = next.availableEntry == nil ? "已是最新版本" : nil
        }

        let decisionLabel: String
        switch next {
        case .upToDate:
            decisionLabel = "up_to_date"
        case .optionalUpdate(_, let showBanner):
            decisionLabel = showBanner ? "optional_banner" : "optional_muted"
        case .forcedUpdate:
            decisionLabel = "forced"
        }
        let level: DiagnosticLevel = (next != .upToDate || manualCheck) ? .info : .debug
        AppDiagnostics.logger.log(
            level,
            module: "update",
            event: "check_evaluated",
            traceId: traceId,
            fields: [
                "manual": .bool(manualCheck),
                "local_build": .integer(Int64(localBuild)),
                "remote_build": .integer(Int64(next.availableEntry?.build ?? localBuild)),
                "min_required_build": .integer(Int64(next.availableEntry?.minRequiredBuild ?? 0)),
                "decision": .string(decisionLabel),
                "elapsed_ms": .integer(elapsedMS),
            ]
        )
    }

    public func dismissTopBanner() {
        guard let entry = decision.availableEntry, !decision.isForced else { return }
        dismissedBuild = entry.build
        AppDiagnostics.logger.log(
            .info,
            module: "update",
            event: "banner_dismissed",
            fields: ["dismissed_build": .integer(Int64(entry.build))]
        )
        if let manifest = lastManifest {
            decision = AppUpdatePolicy.evaluate(
                manifest: manifest,
                appKey: appKey,
                bundleId: bundleId,
                localBuild: localBuild,
                dismissedBuild: dismissedBuild
            )
        }
    }

    public func handleWillResignActive() {
        if handoffState == .waitingForSystemPrompt {
            handoffState = .systemPromptVisible
            AppDiagnostics.logger.log(
                .info,
                module: "update",
                event: "handoff_state",
                traceId: activeInstallTraceId,
                fields: ["state": .string("system_prompt_visible")]
            )
            Task { try? await AppDiagnostics.logger.flush() }
        }
    }

    public func handleDidBecomeActive() {
        switch handoffState {
        case .systemPromptVisible:
            suspendAndExitToHomeScreen()
        case .suspendedWaitingSystemInstall:
            handoffState = .idle
            isInstalling = false
            AppDiagnostics.logger.log(
                .info,
                module: "update",
                event: "handoff_state",
                traceId: activeInstallTraceId,
                fields: ["state": .string("cancelled_returned_active")]
            )
            activeInstallTraceId = nil
        case .idle, .waitingForSystemPrompt, .exitingToHomeScreen:
            break
        }
    }

    private func handleDidEnterBackground() {
        guard handoffState == .suspendedWaitingSystemInstall else { return }
        let gen = handoffGeneration
        let trace = activeInstallTraceId
        ReadLibraryStore.shared.flushPendingDiskWrites()
        Task { try? await AppDiagnostics.logger.flush() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            guard let self,
                  self.handoffGeneration == gen,
                  self.handoffState == .suspendedWaitingSystemInstall,
                  UIApplication.shared.applicationState == .background else {
                return
            }
            ReadLibraryStore.shared.flushPendingDiskWrites()
            AppDiagnostics.logger.log(
                .error,
                module: "update",
                event: "handoff_exit",
                traceId: trace,
                fields: ["path": .string("background_timeout")]
            )
            #if ENABLE_ADHOC_OTA
            Darwin.exit(0)
            #endif
        }
    }

    public func suspendAndExitToHomeScreen() {
        guard handoffState != .exitingToHomeScreen else { return }
        handoffState = .exitingToHomeScreen
        isInstalling = true
        SpeechService.shared.stop()
        AudioTrackPlayer.shared.stop()
        ReadLibraryStore.shared.savePreferences()
        ReadLibraryStore.shared.flushPendingDiskWrites()
        AppDiagnostics.logger.log(
            .info,
            module: "update",
            event: "handoff_state",
            traceId: activeInstallTraceId,
            fields: ["state": .string("exiting_after_prompt")]
        )
        Task { try? await AppDiagnostics.logger.flush() }

        #if ENABLE_ADHOC_OTA
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.52) {
            ReadLibraryStore.shared.flushPendingDiskWrites()
            Darwin.exit(0)
        }
        #endif
    }

    private func suspendToHomeScreenKeepingAlertAlive(generation: UInt64) {
        guard handoffGeneration == generation, handoffState == .waitingForSystemPrompt else { return }
        handoffState = .suspendedWaitingSystemInstall
        SpeechService.shared.stop()
        AudioTrackPlayer.shared.stop()
        ReadLibraryStore.shared.savePreferences()
        ReadLibraryStore.shared.flushPendingDiskWrites()
        AppDiagnostics.logger.log(
            .info,
            module: "update",
            event: "handoff_state",
            traceId: activeInstallTraceId,
            fields: ["state": .string("fallback_suspended")]
        )
        Task { try? await AppDiagnostics.logger.flush() }
        #if ENABLE_ADHOC_OTA
        UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
        #endif
    }

    public func triggerInstall(_ entry: OTAAppVersionEntry) {
        guard !isInstalling else { return }
        let trace = AppDiagnostics.newTraceId()
        guard AppUpdatePolicy.isValidInstallURL(entry.installURL),
              let url = URL(string: entry.installURL) else {
            statusMessage = "更新地址无效"
            AppDiagnostics.logger.log(
                .error,
                module: "update",
                event: "install_rejected",
                traceId: trace,
                fields: ["reason": .string("invalid_install_url"), "target_build": .integer(Int64(entry.build))]
            )
            return
        }

        handoffGeneration &+= 1
        let gen = handoffGeneration
        activeInstallTraceId = trace
        isInstalling = true
        statusMessage = nil
        handoffState = .waitingForSystemPrompt
        SpeechService.shared.stop()
        AudioTrackPlayer.shared.stop()
        ReadLibraryStore.shared.savePreferences()

        AppDiagnostics.logger.log(
            .info,
            module: "update",
            event: "install_triggered",
            traceId: trace,
            fields: [
                "local_build": .integer(Int64(localBuild)),
                "target_version": .string(AppDiagnostics.safeLabel(entry.version)),
                "target_build": .integer(Int64(entry.build)),
                "forced": .bool(decision.isForced),
            ]
        )
        Task { try? await AppDiagnostics.logger.flush() }

        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            Task { @MainActor in
                guard let self, self.handoffGeneration == gen else { return }
                AppDiagnostics.logger.log(
                    ok ? .info : .error,
                    module: "update",
                    event: "system_open_result",
                    traceId: trace,
                    fields: ["opened": .bool(ok), "target_build": .integer(Int64(entry.build))]
                )
                Task { try? await AppDiagnostics.logger.flush() }
                if ok {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.suspendToHomeScreenKeepingAlertAlive(generation: gen)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { [weak self] in
                        guard let self,
                              self.handoffGeneration == gen,
                              self.handoffState != .exitingToHomeScreen,
                              UIApplication.shared.applicationState == .active else {
                            return
                        }
                        self.handoffState = .idle
                        self.isInstalling = false
                        self.activeInstallTraceId = nil
                    }
                } else {
                    self.handoffState = .idle
                    self.isInstalling = false
                    self.activeInstallTraceId = nil
                    self.statusMessage = "无法拉起系统更新，请稍后重试"
                }
            }
        }
    }
}

// MARK: - Shared Formatting & Button Primitives

private enum AppUpdateVisualMetrics {
    static let dialogCornerRadius: CGFloat = 16
    static let actionButtonHeight: CGFloat = 38

    static func normalizedNotes(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func exceedsTwoLines(_ raw: String, availableWidth: CGFloat = 272) -> Bool {
        let text = normalizedNotes(raw)
        guard !text.isEmpty else { return false }
        let nonEmptyLines = text
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if nonEmptyLines.count > 2 {
            return true
        }
        let font = UIFont.systemFont(ofSize: 13.5)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: availableWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .paragraphStyle: paragraph],
            context: nil
        )
        let twoLineCap = font.lineHeight * 2 + 3 + 4
        return rect.height > twoLineCap
    }
}

private struct AppUpdatePrimaryButton: View {
    let title: String
    let loadingTitle: String
    let isLoading: Bool
    let cornerRadius: CGFloat
    let height: CGFloat
    let isDark: Bool
    let activeBackground: Color
    let activeForeground: Color
    let action: () -> Void

    var body: some View {
        let bg: Color = isLoading
            ? (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.07))
            : activeBackground
        let fg: Color = isLoading
            ? Color.primary.opacity(0.45)
            : activeForeground

        Button(action: action) {
            HStack(spacing: 7) {
                if isLoading {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: fg))
                        .scaleEffect(0.82)
                }
                Text(isLoading ? loadingTitle : title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(fg)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(bg)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
    }
}

private extension View {
    @ViewBuilder
    func compatibleCompactUpdateSheet() -> some View {
        if #available(iOS 16.0, *) {
            self
                .presentationDetents([.height(236), .medium])
                .presentationDragIndicator(.visible)
        } else {
            self
        }
    }
}

// MARK: - Persistent Floating Top Slide-Down Capsule Host

public struct AppUpdateFloatingBannerHost: View {
    @ObservedObject var updater = AppUpdateService.shared
    public var topPadding: CGFloat = 8

    @State private var renderedEntry: OTAAppVersionEntry?
    @State private var isPresented: Bool = false
    @State private var dragOffsetY: CGFloat = 0
    @State private var hasCompletedInitialSettle: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(topPadding: CGFloat = 8) {
        self.topPadding = topPadding
    }

    private var activeEntry: OTAAppVersionEntry? {
        guard !updater.decision.isForced else { return nil }
        return updater.decision.topBannerEntry
    }

    public var body: some View {
        ZStack(alignment: .top) {
            if let entry = renderedEntry {
                AppUpdateTopBanner(
                    entry: entry,
                    onRequestDismiss: { animateOutAndDismiss() }
                )
                .padding(.top, topPadding)
                .offset(y: (isPresented ? 0 : -150) + min(0, dragOffsetY))
                .scaleEffect(isPresented ? 1.0 : 0.94, anchor: .top)
                .opacity(isPresented ? 1.0 : 0.0)
                .gesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { value in
                            if value.translation.height < 0 {
                                dragOffsetY = value.translation.height
                            }
                        }
                        .onEnded { value in
                            if value.translation.height < -16 || value.predictedEndTranslation.height < -36 {
                                animateOutAndDismiss()
                            } else {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                    dragOffsetY = 0
                                }
                            }
                        }
                )
                .allowsHitTesting(isPresented)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .task(id: activeEntry?.build ?? -1) {
            await syncPresentation(with: activeEntry)
        }
    }

    private func syncPresentation(with target: OTAAppVersionEntry?) async {
        guard let target else {
            if isPresented {
                if reduceMotion {
                    isPresented = false
                    renderedEntry = nil
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        isPresented = false
                        dragOffsetY = 0
                    }
                    try? await Task.sleep(nanoseconds: 280_000_000)
                    if activeEntry == nil {
                        renderedEntry = nil
                    }
                }
            } else {
                renderedEntry = nil
            }
            return
        }

        renderedEntry = target
        guard !isPresented else { return }
        dragOffsetY = 0

        let delayNs: UInt64 = hasCompletedInitialSettle ? 80_000_000 : 400_000_000
        hasCompletedInitialSettle = true
        try? await Task.sleep(nanoseconds: delayNs)
        guard !Task.isCancelled, activeEntry?.build == target.build else { return }

        if reduceMotion {
            isPresented = true
        } else {
            withAnimation(.spring(response: 0.50, dampingFraction: 0.78)) {
                isPresented = true
            }
        }
    }

    private func animateOutAndDismiss() {
        if reduceMotion {
            isPresented = false
            renderedEntry = nil
            updater.dismissTopBanner()
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                isPresented = false
                dragOffsetY = 0
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 260_000_000)
                updater.dismissTopBanner()
                if activeEntry == nil {
                    renderedEntry = nil
                }
            }
        }
    }
}

// MARK: - Top Non-Intrusive Floating Capsule Banner (Minimal Single-Row)

public struct AppUpdateTopBanner: View {
    @ObservedObject var updater = AppUpdateService.shared
    @ObservedObject private var store = ReadLibraryStore.shared
    let entry: OTAAppVersionEntry
    var onRequestDismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    public init(entry: OTAAppVersionEntry, onRequestDismiss: @escaping () -> Void = {}) {
        self.entry = entry
        self.onRequestDismiss = onRequestDismiss
    }

    public var body: some View {
        let theme = store.preferences.colorTheme
        let isDark = AppTheme.isDark(theme: theme, scheme: colorScheme)
        let pillBg: Color = updater.isInstalling
            ? (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.07))
            : AppTheme.pillSelectedBackground(theme: theme, scheme: colorScheme)
        let pillFg: Color = updater.isInstalling
            ? Color.primary.opacity(0.45)
            : AppTheme.pillSelectedForeground(theme: theme, scheme: colorScheme)

        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .accessibilityHidden(true)

            Button {
                updater.isUpdateSheetPresented = true
            } label: {
                Text("发现新版本 v\(entry.version)")
                    .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                AppHaptics.impactLight()
                updater.triggerInstall(entry)
            } label: {
                HStack(spacing: 5) {
                    if updater.isInstalling {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: pillFg))
                            .scaleEffect(0.72)
                    }
                    Text(updater.isInstalling ? "更新中" : "立即更新")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(pillFg)
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(
                    Capsule(style: .continuous)
                        .fill(pillBg)
                )
            }
            .buttonStyle(.plain)
            .disabled(updater.isInstalling)
            .accessibilityIdentifier("update.topBanner.installButton")

            if !updater.isInstalling {
                Button {
                    onRequestDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("暂不提醒此版本")
                .accessibilityIdentifier("update.topBanner.dismissButton")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, updater.isInstalling ? 12 : 8)
        .padding(.vertical, 8)
        .frame(maxWidth: 380)
        .background(
            Capsule(style: .continuous)
                .fill(isDark ? Color(red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 31.0 / 255.0) : Color.white)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.48 : 0.12), radius: 16, y: 6)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.topBanner")
    }
}

// MARK: - Lightweight Top-Banner Detail Sheet (Minimal, No Noise)

public struct AppUpdateDetailSheet: View {
    @ObservedObject var updater = AppUpdateService.shared
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        let theme = store.preferences.colorTheme
        let isDark = AppTheme.isDark(theme: theme, scheme: colorScheme)

        ZStack {
            AppTheme.canvasBackground(theme: theme, scheme: colorScheme)
                .ignoresSafeArea()

            if let entry = updater.decision.availableEntry {
                let notes = AppUpdateVisualMetrics.normalizedNotes(entry.notes)
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center, spacing: 8) {
                        Text("新版本 v\(entry.version)")
                            .font(.system(size: 17, weight: .bold).monospacedDigit())
                            .foregroundStyle(.primary)

                        Spacer()

                        Button {
                            updater.isUpdateSheetPresented = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Color.primary.opacity(isDark ? 0.12 : 0.06), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭更新弹窗")
                    }

                    ScrollView(.vertical, showsIndicators: false) {
                        Text(notes.isEmpty ? "常规体验优化与问题修复" : notes)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)

                    Spacer(minLength: 0)

                    AppUpdatePrimaryButton(
                        title: "立即更新",
                        loadingTitle: "正在更新…",
                        isLoading: updater.isInstalling,
                        cornerRadius: AppUpdateVisualMetrics.dialogCornerRadius,
                        height: AppUpdateVisualMetrics.actionButtonHeight,
                        isDark: isDark,
                        activeBackground: AppTheme.pillSelectedBackground(theme: theme, scheme: colorScheme),
                        activeForeground: AppTheme.pillSelectedForeground(theme: theme, scheme: colorScheme)
                    ) {
                        AppHaptics.impactLight()
                        updater.triggerInstall(entry)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 18)
            }
        }
    }
}

// MARK: - Full-Screen Blocking Modal (Important / Mandatory Mode — Redesigned)

public struct AppForcedUpdateModal: View {
    @ObservedObject var updater = AppUpdateService.shared
    @ObservedObject private var store = ReadLibraryStore.shared
    let entry: OTAAppVersionEntry
    @State private var isNotesExpanded: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    public init(entry: OTAAppVersionEntry) {
        self.entry = entry
    }

    public var body: some View {
        let theme = store.preferences.colorTheme
        let isDark = AppTheme.isDark(theme: theme, scheme: colorScheme)
        let radius = AppUpdateVisualMetrics.dialogCornerRadius
        let notes = AppUpdateVisualMetrics.normalizedNotes(entry.notes)
        let canExpand = AppUpdateVisualMetrics.exceedsTwoLines(notes)

        ZStack {
            Color.black.opacity(isDark ? 0.68 : 0.42)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 8) {
                    Text("发现新版本")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 8)

                    Text("v\(entry.version)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(isDark ? 0.11 : 0.06))
                        )
                }

                if !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        if isNotesExpanded {
                            ScrollView(.vertical, showsIndicators: true) {
                                Text(notes)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(.secondary)
                                    .lineSpacing(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxHeight: 148)
                        } else {
                            Text(notes)
                                .font(.system(size: 13.5))
                                .foregroundStyle(.secondary)
                                .lineSpacing(3)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if canExpand {
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    isNotesExpanded.toggle()
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(isNotesExpanded ? "收起" : "查看全部")
                                    Image(systemName: isNotesExpanded ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.72))
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("update.forcedModal.expandButton")
                        }
                    }
                }

                AppUpdatePrimaryButton(
                    title: "立即更新",
                    loadingTitle: "正在更新…",
                    isLoading: updater.isInstalling,
                    cornerRadius: radius,
                    height: AppUpdateVisualMetrics.actionButtonHeight,
                    isDark: isDark,
                    activeBackground: AppTheme.pillSelectedBackground(theme: theme, scheme: colorScheme),
                    activeForeground: AppTheme.pillSelectedForeground(theme: theme, scheme: colorScheme)
                ) {
                    AppHaptics.impactLight()
                    updater.triggerInstall(entry)
                }
                .padding(.top, 2)
                .accessibilityIdentifier("update.forcedModal.installButton")
            }
            .padding(20)
            .frame(maxWidth: 312)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(isDark ? Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 27.0 / 255.0) : Color.white)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.06), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.18), radius: 24, y: 10)
            .padding(.horizontal, 28)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("update.forcedModal")
    }
}

// MARK: - Settings Subpage (Manual Check & Clean Version Card)

public struct AppUpdateSettingsView: View {
    @ObservedObject var updater = AppUpdateService.shared
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme
    public var showsCloseButton: Bool

    public init(showsCloseButton: Bool = false) {
        self.showsCloseButton = showsCloseButton
    }

    public var body: some View {
        let theme = store.preferences.colorTheme
        let isDark = AppTheme.isDark(theme: theme, scheme: colorScheme)

        ZStack {
            AppTheme.canvasBackground(theme: theme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    if showsCloseButton {
                        HStack {
                            Text("版本更新")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Button {
                                updater.isUpdateSheetPresented = false
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28)
                                    .background(Color.primary.opacity(isDark ? 0.12 : 0.06), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭版本更新")
                        }
                        .padding(.bottom, 2)
                    }

                    UnifiedGroupSection {
                        UnifiedRowLabel(
                            icon: "app.badge.checkmark",
                            title: "当前版本",
                            value: "v\(updater.localVersion)",
                            showChevron: false
                        )
                    }

                    if let entry = updater.decision.availableEntry {
                        let notes = AppUpdateVisualMetrics.normalizedNotes(entry.notes)
                        UnifiedGroupSection("新版本") {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("v\(entry.version)")
                                    .font(.system(size: 17, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.primary)

                                if !notes.isEmpty {
                                    Text(notes)
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(.secondary)
                                        .lineSpacing(3)
                                }

                                AppUpdatePrimaryButton(
                                    title: "立即更新",
                                    loadingTitle: "正在更新…",
                                    isLoading: updater.isInstalling,
                                    cornerRadius: AppUpdateVisualMetrics.dialogCornerRadius,
                                    height: AppUpdateVisualMetrics.actionButtonHeight,
                                    isDark: isDark,
                                    activeBackground: AppTheme.pillSelectedBackground(theme: theme, scheme: colorScheme),
                                    activeForeground: AppTheme.pillSelectedForeground(theme: theme, scheme: colorScheme)
                                ) {
                                    AppHaptics.impactLight()
                                    updater.triggerInstall(entry)
                                }
                                .accessibilityIdentifier("settings.update.installButton")
                            }
                            .padding(16)
                        }
                    }

                    UnifiedGroupSection {
                        Button {
                            Task { await updater.checkIfNeeded(force: true) }
                        } label: {
                            HStack(spacing: 13) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 17, weight: .regular))
                                    .foregroundStyle(.primary)
                                    .frame(width: 24, alignment: .center)
                                    .accessibilityHidden(true)

                                Text("检查更新")
                                    .font(AppFont.rowTitle)
                                    .foregroundStyle(.primary)

                                Spacer(minLength: 8)

                                if updater.isChecking {
                                    ProgressView().scaleEffect(0.8)
                                }
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 50)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(updater.isChecking)
                        .accessibilityIdentifier("settings.update.checkButton")
                    }

                    if let msg = updater.statusMessage, !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                .padding(.top, 14)
                .padding(.bottom, 40)
            }
        }
        .compatibleInlineNavigationTitle("版本更新")
        .task {
            await updater.checkIfNeeded(force: false)
        }
    }
}

public struct AppUpdateRootHostModifier: ViewModifier {
    @ObservedObject private var updater = AppUpdateService.shared
    @ObservedObject private var store = ReadLibraryStore.shared

    public init() {}

    private var isForcedDecision: Bool {
        if case .forcedUpdate = updater.decision { return true }
        return false
    }

    public func body(content: Content) -> some View {
        content
            .disabled(isForcedDecision)
            .accessibilityHidden(isForcedDecision)
            .overlay(alignment: .top) {
                AppUpdateFloatingBannerHost(topPadding: 8)
            }
            .overlay {
                if case .forcedUpdate(let entry) = updater.decision {
                    AppForcedUpdateModal(entry: entry)
                        .transition(.opacity)
                }
            }
            .sheet(isPresented: $updater.isUpdateSheetPresented) {
                AppUpdateDetailSheet()
                    .compatibleCompactUpdateSheet()
                    .preferredColorScheme(store.preferences.colorTheme.preferredColorScheme)
            }
            .onChange(of: isForcedDecision) { forced in
                if forced {
                    updater.isUpdateSheetPresented = false
                    SpeechService.shared.stop()
                    AudioTrackPlayer.shared.stop()
                    Task { @MainActor in
                        await AppTheme.tearDownAllModalsAndPopToRoot()
                    }
                }
            }
            .task {
                await updater.checkIfNeeded(force: false)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                Task { await updater.checkIfNeeded(force: false) }
            }
    }
}
