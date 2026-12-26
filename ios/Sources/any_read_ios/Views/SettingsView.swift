import SwiftUI
import AnyDiagnostics
import UIKit

/// Refined monochrome Apple HIG Settings page:
/// pure white/black canvas, soft 20pt rounded grouped cards, uniform 24pt SF Symbol rail,
/// zero raw text fields cluttering the root screen, account login (zero manual tokens),
/// and Remote OAuth MCP browser authorization console.
public struct SettingsView: View {
    @Binding public var selectedTab: Int
    public let dismissModalsToken: Int
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared
    @ObservedObject private var appUpdater = AppUpdateService.shared
    @Environment(\.colorScheme) private var colorScheme
    #if DEBUG
    @State private var debugShowSpeechSettings: Bool = false
    #endif

    private let dictStats = LocalDictionaryEngine.shared.stats()

    public init(selectedTab: Binding<Int> = .constant(2), dismissModalsToken: Int = 0) {
        self._selectedTab = selectedTab
        self.dismissModalsToken = dismissModalsToken
    }

    private var accountStatusValue: String {
        if store.hasServerToken {
            return store.preferences.loggedInUsername.isEmpty ? "已连接" : store.preferences.loggedInUsername
        }
        return "未登录"
    }

    private var activeLLMShortName: String {
        store.activeLLMProvider?.name ?? "未配置"
    }

    private var totalAnnotationsCount: Int {
        store.articles.reduce(0) { $0 + $1.annotations.count }
    }

    private var masteredVocabCount: Int {
        store.vocabItems.filter { $0.status == .mastered }.count
    }

    private var updateRowTrailingText: String {
        if let entry = appUpdater.decision.availableEntry {
            return "发现 v\(entry.version)"
        }
        return "v\(appUpdater.localVersion)"
    }

    public var body: some View {
        CompatibleNavigationContainer {
            ZStack(alignment: .bottom) {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    UnifiedRootHeader(title: "设置") {
                        EmptyView()
                    }

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 22) {
                            studyOverviewCard

                            UnifiedGroupSection("连接与同步") {
                                NavigationLink {
                                    DiagnosticSettingsView(
                                        logger: AppDiagnostics.logger,
                                        lifecycle: AppDiagnostics.lifecycle,
                                        scope: { store.preferences.loggedInUsername.isEmpty ? "guest" : store.preferences.loggedInUsername },
                                        supportsRemoteUpload: AppDiagnostics.hasConfiguredCollector
                                    )
                                    .tint(AppTheme.toggleTint(theme: store.preferences.colorTheme, scheme: colorScheme))
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "ant",
                                        title: AppDiagnostics.hasConfiguredCollector ? "调试日志与云端上传" : "本地调试日志"
                                    )
                                }
                                .buttonStyle(.plain)
                                UnifiedRowDivider()
                                NavigationLink {
                                    AccountSyncSettingsView()
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "person.circle",
                                        title: "Any Read 账号",
                                        value: accountStatusValue
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.accountRow")

                                UnifiedRowDivider()

                                NavigationLink {
                                    AgentMCPSettingsView()
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "link",
                                        title: "Agent 授权",
                                        value: "MCP OAuth"
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.mcpRow")
                            }

                            UnifiedGroupSection("查词与 AI") {
                                NavigationLink {
                                    TranslationProvidersSettingsView()
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "globe",
                                        title: "翻译引擎",
                                        value: store.preferences.primaryTranslationEngine.shortName
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.translationRow")

                                UnifiedRowDivider()

                                NavigationLink {
                                    LLMProvidersSettingsView()
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "sparkles",
                                        title: "AI 精讲模型",
                                        value: activeLLMShortName
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.llmRow")

                                UnifiedRowDivider()

                                NavigationLink {
                                    SpeechAudioSettingsView()
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "waveform",
                                        title: "语音与音轨",
                                        value: store.speechAudioConfig.statusSummaryLabel
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.speechAudioRow")

                                UnifiedRowDivider()

                                HStack(spacing: 13) {
                                    Image(systemName: "text.bubble")
                                        .font(.system(size: 17, weight: .regular))
                                        .foregroundStyle(.primary)
                                        .frame(width: 24, alignment: .center)

                                    Toggle("自动翻译句段", isOn: $store.preferences.autoTranslateSelection)
                                        .font(AppFont.rowTitle)
                                        .tint(AppTheme.toggleTint(theme: store.preferences.colorTheme, scheme: colorScheme))
                                        .onChange(of: store.preferences.autoTranslateSelection) { _ in store.savePreferences() }
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 50)
                            }

                            UnifiedGroupSection("阅读与词典") {
                                Menu {
                                    ForEach(ReaderColorTheme.allCases) { t in
                                        Button {
                                            store.preferences.colorTheme = t
                                            store.savePreferences()
                                            AppDiagnostics.logger.log(
                                                .debug,
                                                module: "settings",
                                                event: "theme_changed",
                                                fields: ["theme": .string(t.rawValue)]
                                            )
                                        } label: {
                                            if store.preferences.colorTheme == t {
                                                Label(t.displayName, systemImage: "checkmark")
                                            } else {
                                                Text(t.displayName)
                                            }
                                        }
                                    }
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "sun.max",
                                        title: "外观",
                                        value: store.preferences.colorTheme.displayName
                                    )
                                }
                                .buttonStyle(.plain)

                                UnifiedRowDivider()

                                Menu {
                                    ForEach(SpeechAccent.allCases) { a in
                                        Button {
                                            store.preferences.speechAccent = a
                                            store.savePreferences()
                                        } label: {
                                            if store.preferences.speechAccent == a {
                                                Label(a.displayName, systemImage: "checkmark")
                                            } else {
                                                Text(a.displayName)
                                            }
                                        }
                                    }
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "speaker.wave.2",
                                        title: "发音",
                                        value: store.preferences.speechAccent.displayName
                                    )
                                }
                                .buttonStyle(.plain)

                                UnifiedRowDivider()

                                Menu {
                                    ForEach(SpeechService.speedPresets, id: \.label) { preset in
                                        Button {
                                            store.preferences.speechRate = preset.rate
                                            store.savePreferences()
                                            speech.speak("Small daily sessions pay off.", accent: store.preferences.speechAccent, rate: preset.rate)
                                        } label: {
                                            if abs(store.preferences.speechRate - preset.rate) < 0.025 {
                                                Label(preset.label, systemImage: "checkmark")
                                            } else {
                                                Text(preset.label)
                                            }
                                        }
                                    }
                                } label: {
                                    UnifiedRowLabel(
                                        icon: "gauge.with.needle",
                                        title: "朗读语速",
                                        value: SpeechService.speedLabel(for: store.preferences.speechRate)
                                    )
                                }
                                .buttonStyle(.plain)

                                UnifiedRowDivider()

                                UnifiedRowLabel(
                                    icon: "book.closed",
                                    title: "离线词典",
                                    value: dictStats.isLoaded ? "\(dictStats.entriesCount.formatted()) 词" : "未加载",
                                    showChevron: false
                                )

                                if appUpdater.hasConfiguredUpdateFeed {
                                    UnifiedRowDivider()

                                    NavigationLink {
                                        AppUpdateSettingsView()
                                    } label: {
                                        UnifiedRowLabel(
                                            icon: "arrow.down.circle",
                                            title: "版本更新",
                                            value: updateRowTrailingText
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("settings.appUpdateRow")
                                }
                            }

                            HStack {
                                Spacer()
                                let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
                                let displayVer = (ver == nil || ver == "0.1.0") ? "0.5.5" : ver!
                                Text("Any Read · v\(displayVer)")
                                    .font(AppFont.meta)
                                    .foregroundStyle(.tertiary)
                                Spacer()
                            }
                            .padding(.top, 2)
                        }
                        .frame(maxWidth: 700, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                        .padding(.top, 6)
                        .padding(.bottom, 108)
                    }
                }

                FloatingTabBar(selectedTab: $selectedTab)
            }
            .compatibleHiddenNavBar()
            #if DEBUG
            .fullScreenCover(isPresented: $debugShowSpeechSettings) {
                CompatibleNavigationContainer {
                    SpeechAudioSettingsView()
                }
            }
            .onAppear {
                if ProcessInfo.processInfo.environment["ANYREAD_DEBUG_DEMO_LOOKUP"] == "speech_settings" {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        debugShowSpeechSettings = true
                    }
                }
            }
            #endif
        }
    }

    private var studyOverviewCard: some View {
        HStack(spacing: 0) {
            overviewMetric(value: "\(store.articles.count)", label: "精读文章")
            Rectangle()
                .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                .frame(width: 0.5, height: 32)
            overviewMetric(value: "\(masteredVocabCount)/\(store.vocabItems.count)", label: "生词掌握")
            Rectangle()
                .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                .frame(width: 0.5, height: 32)
            overviewMetric(value: "\(totalAnnotationsCount)", label: "AI 精讲")
        }
        .padding(.vertical, 16)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
    }

    private func overviewMetric(value: String, label: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 19, weight: .bold).monospacedDigit())
                .foregroundStyle(.primary)
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Level 2: Account Login & Sync (Unified Apple HIG Row System)

public struct AccountSyncSettingsView: View {
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var username: String = ""
    @State private var password: String = ""
    @State private var confirmPassword: String = ""
    @State private var setupToken: String = ""
    @State private var setupTokenRequired: Bool = false
    @State private var draftServerBaseURL: String = ""
    @State private var serverInitialized: Bool = true
    @State private var isCheckingStatus: Bool = false
    @State private var isSubmitting: Bool = false
    @State private var statusMessage: String = ""
    @State private var showServerEditor: Bool = false

    public init() {}

    public var body: some View {
        ZStack {
            AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    if store.hasServerToken {
                        UnifiedGroupSection("当前账号") {
                            UnifiedRowLabel(
                                icon: "person.circle.fill",
                                title: store.preferences.loggedInUsername.isEmpty ? "已登录" : store.preferences.loggedInUsername,
                                value: "已连接",
                                showChevron: false
                            )

                            UnifiedRowDivider()

                            Button {
                                AppHaptics.selection()
                                Task {
                                    await store.syncAllFromServer(trigger: "settings_account")
                                    statusMessage = store.syncStatusMessage
                                }
                            } label: {
                                UnifiedActionRow(icon: "arrow.clockwise", title: "立即同步", isLoading: store.isSyncing)
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isSyncing)

                            UnifiedRowDivider()

                            Button {
                                AppHaptics.impactLight()
                                Task {
                                    await store.signOutAccount()
                                    statusMessage = ""
                                    await probeServerStatus()
                                }
                            } label: {
                                UnifiedRowLabel(icon: "rectangle.portrait.and.arrow.right", title: "退出登录", showChevron: false, isDestructive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        UnifiedGroupSection(serverInitialized ? "账号登录" : "首次创建个人账号") {
                            if !serverInitialized && setupTokenRequired {
                                UnifiedLabeledFieldRow(
                                    label: "初始口令",
                                    placeholder: "输入服务端启动口令 (arsetup_...)",
                                    text: $setupToken,
                                    isSecure: true,
                                    isCode: true,
                                    submitLabel: .next
                                )

                                UnifiedRowDivider(leadingInset: 16)
                            }

                            UnifiedLabeledFieldRow(
                                label: "用户名",
                                placeholder: "输入用户名",
                                text: $username,
                                submitLabel: .next
                            )

                            UnifiedRowDivider(leadingInset: 16)

                            UnifiedLabeledFieldRow(
                                label: "密码",
                                placeholder: "至少 8 位密码",
                                text: $password,
                                isSecure: true,
                                submitLabel: serverInitialized ? .done : .next,
                                onSubmit: { if serverInitialized { submitAuth() } }
                            )

                            if !serverInitialized {
                                UnifiedRowDivider(leadingInset: 16)

                                UnifiedLabeledFieldRow(
                                    label: "确认密码",
                                    placeholder: "再次输入密码",
                                    text: $confirmPassword,
                                    isSecure: true,
                                    submitLabel: .done,
                                    onSubmit: { submitAuth() }
                                )
                            }
                        }

                        if !serverInitialized && setupTokenRequired {
                            Text("公网或容器首次初始化需验证初始安装口令，请粘贴环境变量 READ_SETUP_TOKEN 或服务端启动日志打印的 arsetup_... 口令。")
                                .font(.system(size: 12.5))
                                .lineSpacing(3)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                        }

                        let effectiveBaseURL = draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        let hasServerURL = !effectiveBaseURL.isEmpty
                        let hasRequiredSetupToken = serverInitialized || !setupTokenRequired || !setupToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let canSubmit = !isSubmitting && hasServerURL && hasRequiredSetupToken && !username.trimmingCharacters(in: .whitespaces).isEmpty && password.count >= 8
                        Button {
                            submitAuth()
                        } label: {
                            HStack(spacing: 8) {
                                Spacer()
                                if isSubmitting {
                                    ProgressView()
                                        .tint(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                } else {
                                    Text(serverInitialized ? "登录" : "创建账号")
                                        .font(.system(size: 16, weight: .semibold))
                                }
                                Spacer()
                            }
                            .frame(height: 50)
                            .background(
                                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                                    .fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                    .opacity(canSubmit ? 1 : 0.35)
                            )
                            .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSubmit)
                    }

                    if !statusMessage.isEmpty {
                        Text(statusMessage)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }

                    UnifiedGroupSection("同步服务") {
                        Button {
                            AppHaptics.selection()
                            AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) { showServerEditor.toggle() }
                        } label: {
                            HStack(spacing: 13) {
                                Image(systemName: "server.rack")
                                    .font(.system(size: 17, weight: .regular))
                                    .foregroundStyle(.primary)
                                    .frame(width: 24, alignment: .center)
                                Text("同步地址")
                                    .font(AppFont.rowTitle)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                let trimmedBase = draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                                Text(trimmedBase.isEmpty ? "未配置" : (URL(string: trimmedBase)?.host ?? "自定义"))
                                    .font(AppFont.rowValue)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Image(systemName: showServerEditor ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Color(UIColor.tertiaryLabel))
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 50)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if showServerEditor {
                            UnifiedRowDivider(leadingInset: 16)
                            UnifiedLabeledFieldRow(
                                label: "API 地址",
                                placeholder: "https://read.example.com/v1",
                                text: $draftServerBaseURL,
                                isURL: true,
                                isCode: true,
                                onSubmit: {
                                    commitDraftServerURLAndProbe()
                                }
                            )

                            if draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) != store.preferences.serverBaseURL {
                                UnifiedRowDivider(leadingInset: 16)
                                Button {
                                    AppHaptics.selection()
                                    commitDraftServerURLAndProbe()
                                } label: {
                                    UnifiedActionRow(icon: "checkmark.circle", title: "保存并检测同步地址", isLoading: isCheckingStatus)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                .padding(.top, 14)
                .padding(.bottom, 40)
            }
            .compatibleScrollDismissesKeyboard()
        }
        .compatibleInlineNavigationTitle("Any Read 账号")
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { AppTheme.hideKeyboard() }
            }
        }
        .task {
            draftServerBaseURL = store.preferences.serverBaseURL
            if draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                showServerEditor = true
                statusMessage = "请先填写你的自建服务端地址（未配置时仍可离线精读、查词、拍照 OCR 与复习生词）"
            } else {
                await probeServerStatus()
            }
        }
    }

    private func commitDraftServerURLAndProbe() {
        AppTheme.hideKeyboard()
        let cleaned = draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        draftServerBaseURL = cleaned
        store.applyServerBaseURL(cleaned)
        statusMessage = ""
        Task { await probeServerStatus() }
    }

    private func probeServerStatus() async {
        let trimmedBase = draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else {
            setupTokenRequired = false
            statusMessage = "请先填写你的自建服务端地址（如 https://read.example.com/v1）"
            return
        }
        if store.preferences.serverBaseURL != trimmedBase {
            store.applyServerBaseURL(trimmedBase)
        }
        isCheckingStatus = true
        defer { isCheckingStatus = false }
        let start = AppDiagnostics.nowMonotonic()
        let epKind = AppDiagnostics.endpointKind(trimmedBase)
        do {
            let st = try await AnyReadAPIClient.shared.fetchAuthStatus(baseURL: trimmedBase)
            guard draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedBase else { return }
            serverInitialized = st.initialized
            setupTokenRequired = !st.initialized && st.setupTokenRequired
            AppDiagnostics.logger.log(
                .debug,
                module: "settings",
                event: "server_probed",
                fields: [
                    "endpoint_kind": .string(epKind),
                    "initialized": .bool(st.initialized),
                    "setup_gate": .bool(st.setupTokenRequired),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
        } catch {
            if draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedBase {
                statusMessage = error.localizedDescription
            }
            AppDiagnostics.logger.log(
                .warning,
                module: "settings",
                event: "server_probe_failed",
                fields: AppDiagnostics.errorFields(error, extra: [
                    "endpoint_kind": .string(epKind),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
        }
    }

    private func submitAuth() {
        AppTheme.hideKeyboard()
        let cleanedURL = draftServerBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if store.preferences.serverBaseURL != cleanedURL {
            store.applyServerBaseURL(cleanedURL)
        }
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedURL.isEmpty, !u.isEmpty, password.count >= 8 else { return }
        if !serverInitialized && password != confirmPassword {
            statusMessage = "两次输入的密码不一致"
            return
        }
        let trimmedSetup = setupToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !serverInitialized && setupTokenRequired && trimmedSetup.isEmpty {
            statusMessage = "请输入服务端初始安装口令"
            return
        }
        isSubmitting = true
        statusMessage = ""
        Task {
            do {
                try await store.signInAccount(
                    username: u,
                    password: password,
                    isRegister: !serverInitialized,
                    setupToken: !serverInitialized ? trimmedSetup : nil
                )
                password = ""
                confirmPassword = ""
                setupToken = ""
                statusMessage = store.syncStatusMessage
                AppHaptics.success()
            } catch {
                statusMessage = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}

// MARK: - Level 2: Remote MCP & Browser OAuth Console

public struct AgentMCPSettingsView: View {
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var copied: Bool = false

    public init() {}

    public var body: some View {
        ZStack {
            AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        UnifiedGroupSection("Remote MCP 地址") {
                            Text(store.remoteMcpURL)
                                .font(.system(size: 13.5, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 14)

                            UnifiedRowDivider(leadingInset: 16)

                            Button {
                                AppHaptics.selection()
                                UIPasteboard.general.string = store.remoteMcpURL
                                copied = true
                                AppDiagnostics.logger.log(
                                    .debug,
                                    module: "settings",
                                    event: "mcp_action",
                                    fields: [
                                        "action": .string("copy_mcp_url"),
                                        "endpoint_kind": .string(AppDiagnostics.endpointKind(store.preferences.serverBaseURL)),
                                    ]
                                )
                                Task {
                                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                                    copied = false
                                }
                            } label: {
                                UnifiedActionRow(
                                    icon: "doc.on.doc",
                                    title: copied ? "已复制 MCP 地址" : "复制 MCP 地址",
                                    isSelected: copied
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        Text("在 Claude / Cursor / Codex 等支持 OAuth 2.1 的 MCP 客户端填入该地址，首次连接会自动拉起网页授权。")
                            .font(.system(size: 12.5))
                            .lineSpacing(3)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }

                    UnifiedGroupSection("网页授权管理") {
                        Button {
                            AppHaptics.selection()
                            AppDiagnostics.logger.log(
                                .debug,
                                module: "settings",
                                event: "mcp_action",
                                fields: [
                                    "action": .string("open_web_console"),
                                    "endpoint_kind": .string(AppDiagnostics.endpointKind(store.preferences.serverBaseURL)),
                                ]
                            )
                            if let url = URL(string: store.webConsoleURL) {
                                openURL(url)
                            }
                        } label: {
                            UnifiedRowLabel(icon: "safari", title: "打开网页授权控制台", value: "管理 / 吊销")
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                .padding(.top, 14)
                .padding(.bottom, 40)
            }
        }
        .compatibleInlineNavigationTitle("Agent 授权")
    }
}

// MARK: - Level 2 & 3: Translation Engine Config List & Detail

public struct TranslationProvidersSettingsView: View {
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme

    public var body: some View {
        ZStack {
            AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        UnifiedGroupSection("翻译引擎") {
                            ForEach(Array(store.translationProviders.indices), id: \.self) { idx in
                                if idx > 0 { UnifiedRowDivider() }
                                let cfg = store.translationProviders[idx]
                                let isPrimary = store.preferences.primaryTranslationEngine == cfg.kind
                                NavigationLink {
                                    TranslationProviderDetailView(config: $store.translationProviders[idx])
                                } label: {
                                    UnifiedRowLabel(
                                        icon: isPrimary ? "checkmark.circle.fill" : "globe",
                                        title: cfg.kind.displayName,
                                        value: isPrimary ? "首选" : (cfg.isReady ? "就绪" : "未配置")
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.translator.\(cfg.kind.rawValue)")
                            }
                        }

                        Text("点击任一引擎可配置 API Key、切换首选并测试连通性。")
                            .font(.system(size: 12.5))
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
        .compatibleInlineNavigationTitle("翻译引擎")
        .onDisappear { store.saveTranslationProviders() }
    }
}

private struct TranslationProviderDetailView: View {
    @Binding var config: TranslationProviderConfig
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var apiKeyInput: String = ""
    @State private var testResult: String = ""
    @State private var isTesting: Bool = false

    var body: some View {
        ZStack {
            AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    // Section 1: Status & Primary (symmetric with LLM Detail)
                    UnifiedGroupSection("状态与默认") {
                        Button {
                            AppHaptics.selection()
                            store.preferences.primaryTranslationEngine = config.kind
                            config.enabled = true
                            store.savePreferences()
                            store.saveTranslationProviders()
                            AppDiagnostics.logger.log(
                                .info,
                                module: "settings",
                                event: "primary_translator_changed",
                                fields: ["engine": .string(config.kind.rawValue)]
                            )
                        } label: {
                            UnifiedActionRow(
                                icon: "star",
                                title: "设为首选翻译引擎",
                                isSelected: store.preferences.primaryTranslationEngine == config.kind
                            )
                        }
                        .buttonStyle(.plain)

                        UnifiedRowDivider()

                        UnifiedToggleRow(icon: "power", title: "启用该引擎", isOn: $config.enabled)
                            .onChange(of: config.enabled) { _ in store.saveTranslationProviders() }

                        if config.kind == .deepl {
                            UnifiedRowDivider()
                            UnifiedToggleRow(icon: "text.quote", title: "上下文消歧", isOn: $config.useContextParam)
                                .onChange(of: config.useContextParam) { _ in store.saveTranslationProviders() }
                        }
                    }

                    // Section 2: Inline Labeled Endpoint & Credentials (zero double-nested boxes)
                    if config.kind != .llm {
                        VStack(alignment: .leading, spacing: 8) {
                            UnifiedGroupSection("接口与凭据") {
                                UnifiedLabeledFieldRow(
                                    label: "端点",
                                    placeholder: config.kind.defaultBaseURL,
                                    text: $config.baseURL,
                                    isURL: true,
                                    isCode: true
                                )

                                if config.kind.supportsRegion {
                                    UnifiedRowDivider(leadingInset: 16)
                                    UnifiedLabeledFieldRow(
                                        label: "区域",
                                        placeholder: "如 eastasia",
                                        text: $config.region,
                                        isCode: true
                                    )
                                }

                                UnifiedRowDivider(leadingInset: 16)

                                UnifiedLabeledFieldRow(
                                    label: "API Key",
                                    placeholder: config.hasAPIKey ? "已保存在 Keychain（输入可更新）" : "粘贴 API Key",
                                    text: $apiKeyInput,
                                    isSecure: true
                                )
                            }

                            Text(config.hasAPIKey ? "密钥仅安全保存在本机 iOS Keychain，不写入同步数据。" : "配置完成后点击下方「保存配置」或「测试连通性」。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                        }
                    }

                    // Section 3: Clean Row-Based Operations (symmetric with Level 1)
                    UnifiedGroupSection("操作与测试") {
                        if config.kind != .llm {
                            Button {
                                AppTheme.hideKeyboard()
                                saveConfig()
                            } label: {
                                UnifiedActionRow(icon: "checkmark.circle", title: "保存配置")
                            }
                            .buttonStyle(.plain)

                            UnifiedRowDivider()
                        }

                        Button {
                            AppTheme.hideKeyboard()
                            runTest()
                        } label: {
                            UnifiedActionRow(icon: "bolt", title: "测试连通性", isLoading: isTesting)
                        }
                        .buttonStyle(.plain)
                        .disabled(isTesting)

                        if !testResult.isEmpty {
                            UnifiedRowDivider(leadingInset: 16)
                            Text(testResult)
                                .font(.system(size: 13))
                                .lineSpacing(3.5)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                        }

                        if config.kind != .llm && config.hasAPIKey {
                            UnifiedRowDivider()
                            Button(role: .destructive) {
                                AppTheme.hideKeyboard()
                                AppHaptics.impactLight()
                                KeychainStore.delete(account: config.kind.keychainAccount)
                                store.objectWillChange.send()
                                AppDiagnostics.logger.log(
                                    .info,
                                    module: "settings",
                                    event: "translator_auth_cleared",
                                    fields: ["engine": .string(config.kind.rawValue)]
                                )
                                testResult = "已清除密钥"
                            } label: {
                                UnifiedActionRow(icon: "trash", title: "清除已存密钥", isDestructive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                .padding(.top, 14)
                .padding(.bottom, 40)
            }
            .compatibleScrollDismissesKeyboard()
        }
        .compatibleInlineNavigationTitle(config.kind.shortName)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { AppTheme.hideKeyboard() }
            }
        }
        .onDisappear {
            let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                KeychainStore.save(trimmedKey, account: config.kind.keychainAccount)
                apiKeyInput = ""
            }
            store.saveTranslationProviders()
        }
    }

    private func saveConfig() {
        if !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainStore.save(apiKeyInput, account: config.kind.keychainAccount)
            apiKeyInput = ""
        }
        store.saveTranslationProviders()
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "translator_saved",
            fields: [
                "engine": .string(config.kind.rawValue),
                "endpoint_kind": .string(AppDiagnostics.endpointKind(config.baseURL)),
                "enabled": .bool(config.enabled),
                "use_context": .bool(config.useContextParam),
                "auth_configured": .bool(config.hasAPIKey),
            ]
        )
        AppHaptics.success()
        testResult = "已保存"
    }

    private func runTest() {
        if !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainStore.save(apiKeyInput, account: config.kind.keychainAccount)
            apiKeyInput = ""
        }
        store.saveTranslationProviders()
        isTesting = true
        testResult = ""
        let currentCfg = config
        let activeLLM = store.activeLLMProvider
        Task {
            do {
                testResult = try await TranslationService.shared.testConnection(config: currentCfg, activeLLM: activeLLM)
                AppHaptics.success()
            } catch {
                testResult = error.localizedDescription
            }
            isTesting = false
        }
    }
}

// MARK: - Level 2 & 3: LLM Providers List, Preset Picker & Detail

public struct LLMProvidersSettingsView: View {
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var showAddPresetSheet: Bool = false

    public var body: some View {
        ZStack {
            AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        UnifiedGroupSection("AI Provider") {
                            ForEach(Array(store.llmProviders.indices), id: \.self) { idx in
                                if idx > 0 { UnifiedRowDivider() }
                                let provider = store.llmProviders[idx]
                                let isPrimary = store.preferences.activeLLMProviderId == provider.id
                                NavigationLink {
                                    LLMProviderDetailView(provider: $store.llmProviders[idx])
                                } label: {
                                    UnifiedRowLabel(
                                        icon: isPrimary ? "sparkles" : "cpu",
                                        title: provider.name,
                                        value: isPrimary ? "主力" : (provider.hasAPIKey ? "就绪" : "未配置")
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.llm.\(provider.id)")
                                .contextMenu {
                                    Button(role: .destructive) {
                                        store.removeLLMProvider(id: provider.id)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }

                        Text("点击进入配置模型与密钥；长按可删除，右上角 + 可添加厂商预设。")
                            .font(.system(size: 12.5))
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
        .compatibleInlineNavigationTitle("AI 精讲模型")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showAddPresetSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("添加模型预设")
                .accessibilityIdentifier("settings.llm.addButton")
            }
        }
        .sheet(isPresented: $showAddPresetSheet) {
            AddLLMPresetSheet()
        }
        .onChange(of: store.activeSessionResetToken) { _ in
            showAddPresetSheet = false
        }
        .onDisappear { store.saveLLMProviders() }
    }
}

private struct LLMProviderDetailView: View {
    @Binding var provider: LLMProviderConfig
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var apiKeyInput: String = ""
    @State private var fetchedModels: [String] = []
    @State private var isLoadingModels: Bool = false
    @State private var isTesting: Bool = false
    @State private var statusText: String = ""

    private var presetSuggestions: [String] {
        LLMProviderPreset.all.first(where: { $0.id == provider.presetId })?.suggestedModels ?? []
    }

    var body: some View {
        ZStack {
            AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    // Section 1: Status & Default (symmetric with Translation Detail)
                    UnifiedGroupSection("状态与默认") {
                        Button {
                            AppTheme.hideKeyboard()
                            AppHaptics.selection()
                            store.preferences.activeLLMProviderId = provider.id
                            store.savePreferences()
                            store.saveLLMProviders()
                            AppDiagnostics.logger.log(
                                .info,
                                module: "settings",
                                event: "active_llm_changed",
                                fields: [
                                    "preset": .string(AppDiagnostics.safeLabel(provider.presetId)),
                                    "protocol": .string(provider.protocolKind.rawValue),
                                    "model": .string(AppDiagnostics.safeLabel(provider.model)),
                                ]
                            )
                        } label: {
                            UnifiedActionRow(
                                icon: "sparkles",
                                title: "设为主力精讲模型",
                                isSelected: store.preferences.activeLLMProviderId == provider.id
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    // Section 2: Clean Inline Labeled Config & Keychain Credentials
                    VStack(alignment: .leading, spacing: 8) {
                        UnifiedGroupSection("接口与凭据") {
                            UnifiedLabeledFieldRow(label: "名称", placeholder: "Provider 名称", text: $provider.name)

                            UnifiedRowDivider(leadingInset: 16)

                            Menu {
                                ForEach(LLMProtocolKind.allCases) { proto in
                                    Button {
                                        AppHaptics.selection()
                                        provider.protocolKind = proto
                                        store.saveLLMProviders()
                                    } label: {
                                        if provider.protocolKind == proto {
                                            Label(proto.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(proto.displayName)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Text("协议")
                                        .font(AppFont.rowTitle)
                                        .foregroundStyle(.primary)
                                        .frame(width: 72, alignment: .leading)
                                    Text(provider.protocolKind.displayName)
                                        .font(AppFont.rowValue)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 50)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            UnifiedRowDivider(leadingInset: 16)

                            UnifiedLabeledFieldRow(
                                label: "Base URL",
                                placeholder: "https://api.openai.com/v1",
                                text: $provider.baseURL,
                                isURL: true,
                                isCode: true
                            )

                            UnifiedRowDivider(leadingInset: 16)

                            UnifiedLabeledFieldRow(
                                label: "模型 ID",
                                placeholder: "如 gpt-5-mini",
                                text: $provider.model,
                                isCode: true
                            )

                            UnifiedRowDivider(leadingInset: 16)

                            UnifiedLabeledFieldRow(
                                label: "API Key",
                                placeholder: provider.hasAPIKey ? "已保存在 Keychain（输入可更新）" : "粘贴 API Key",
                                text: $apiKeyInput,
                                isSecure: true
                            )
                        }

                        Text(provider.hasAPIKey ? "API Key 仅保存在本机 Keychain，安全隔离不上传。" : "填写地址与 API Key 后可拉取模型列表或测试连通性。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }

                    // Section 3: Recommended / Fetched Models (dedicated clean card)
                    let modelPool = fetchedModels.isEmpty ? presetSuggestions : fetchedModels
                    if !modelPool.isEmpty {
                        UnifiedGroupSection(fetchedModels.isEmpty ? "快捷模型预设" : "已拉取模型 (\(fetchedModels.count))") {
                            AdaptiveTagFlow(spacing: 7) {
                                ForEach(modelPool.prefix(18), id: \.self) { m in
                                    let active = provider.model == m
                                    Button {
                                        AppHaptics.selection()
                                        provider.model = m
                                        store.saveLLMProviders()
                                    } label: {
                                        Text(m)
                                            .font(.system(size: 12.5, weight: active ? .semibold : .regular, design: .monospaced))
                                            .padding(.horizontal, 11)
                                            .frame(height: 32)
                                            .background(
                                                Capsule(style: .continuous).fill(
                                                    active
                                                        ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                                        : AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                                )
                                            )
                                            .foregroundStyle(
                                                active
                                                    ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                                    : .primary
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                    }

                    // Section 4: Clean Row-Based Actions & Diagnostics
                    UnifiedGroupSection("操作与测试") {
                        Button {
                            AppTheme.hideKeyboard()
                            saveConfig()
                        } label: {
                            UnifiedActionRow(icon: "checkmark.circle", title: "保存配置")
                        }
                        .buttonStyle(.plain)

                        if provider.protocolKind == .openAICompatible {
                            UnifiedRowDivider()
                            Button {
                                AppTheme.hideKeyboard()
                                pullModels()
                            } label: {
                                UnifiedActionRow(icon: "arrow.triangle.2.circlepath", title: "拉取可用模型", isLoading: isLoadingModels)
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoadingModels)
                        }

                        UnifiedRowDivider()

                        Button {
                            AppTheme.hideKeyboard()
                            testProvider()
                        } label: {
                            UnifiedActionRow(icon: "bolt", title: "测试连通性", isLoading: isTesting)
                        }
                        .buttonStyle(.plain)
                        .disabled(isTesting)

                        if !statusText.isEmpty {
                            UnifiedRowDivider(leadingInset: 16)
                            Text(statusText)
                                .font(.system(size: 13))
                                .lineSpacing(3.5)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                        }

                        if provider.hasAPIKey {
                            UnifiedRowDivider()
                            Button(role: .destructive) {
                                AppTheme.hideKeyboard()
                                AppHaptics.impactLight()
                                KeychainStore.delete(account: provider.keychainAccount)
                                store.objectWillChange.send()
                                AppDiagnostics.logger.log(
                                    .info,
                                    module: "settings",
                                    event: "llm_auth_cleared",
                                    fields: ["preset": .string(AppDiagnostics.safeLabel(provider.presetId))]
                                )
                                statusText = "已清除密钥"
                            } label: {
                                UnifiedActionRow(icon: "trash", title: "清除已存密钥", isDestructive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                .padding(.top, 14)
                .padding(.bottom, 40)
            }
            .compatibleScrollDismissesKeyboard()
        }
        .compatibleInlineNavigationTitle(provider.name)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { AppTheme.hideKeyboard() }
            }
        }
        .onDisappear {
            let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                KeychainStore.save(trimmedKey, account: provider.keychainAccount)
                apiKeyInput = ""
            }
            store.saveLLMProviders()
        }
    }

    private func saveConfig() {
        if !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainStore.save(apiKeyInput, account: provider.keychainAccount)
            apiKeyInput = ""
        }
        store.saveLLMProviders()
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "llm_saved",
            fields: [
                "preset": .string(AppDiagnostics.safeLabel(provider.presetId)),
                "protocol": .string(provider.protocolKind.rawValue),
                "model": .string(AppDiagnostics.safeLabel(provider.model)),
                "endpoint_kind": .string(AppDiagnostics.endpointKind(provider.baseURL)),
                "auth_configured": .bool(provider.hasAPIKey),
            ]
        )
        AppHaptics.success()
        statusText = "已保存"
    }

    private func pullModels() {
        if !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainStore.save(apiKeyInput, account: provider.keychainAccount)
            apiKeyInput = ""
        }
        store.saveLLMProviders()
        isLoadingModels = true
        statusText = ""
        let p = provider
        Task {
            do {
                let list = try await LLMExplainService.shared.fetchModels(provider: p)
                fetchedModels = list
                statusText = "已获取 \(list.count) 个模型"
                AppHaptics.success()
            } catch {
                statusText = error.localizedDescription
            }
            isLoadingModels = false
        }
    }

    private func testProvider() {
        if !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainStore.save(apiKeyInput, account: provider.keychainAccount)
            apiKeyInput = ""
        }
        store.saveLLMProviders()
        isTesting = true
        statusText = ""
        let p = provider
        Task {
            do {
                statusText = try await LLMExplainService.shared.testConnection(provider: p)
                AppHaptics.success()
            } catch {
                statusText = error.localizedDescription
            }
            isTesting = false
        }
    }
}

private struct AddLLMPresetSheet: View {
    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private let groupOrder = ["自有与中转", "海外一线", "国内一线", "聚合网关"]

    private var groupedPresets: [(group: String, items: [LLMProviderPreset])] {
        groupOrder.compactMap { g in
            let items = LLMProviderPreset.all.filter { $0.group == g }
            return items.isEmpty ? nil : (g, items)
        }
    }

    var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 22) {
                        ForEach(groupedPresets, id: \.group) { section in
                            UnifiedGroupSection(section.group) {
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { idx, preset in
                                    if idx > 0 { UnifiedRowDivider() }
                                    Button {
                                        AppHaptics.selection()
                                        let cfg = LLMProviderConfig(
                                            id: "\(preset.id)_\(UUID().uuidString.prefix(6))",
                                            presetId: preset.id,
                                            name: preset.name,
                                            protocolKind: preset.protocolKind,
                                            baseURL: preset.defaultBaseURL,
                                            model: preset.defaultModel
                                        )
                                        store.addLLMProvider(cfg)
                                        dismiss()
                                    } label: {
                                        HStack(spacing: 13) {
                                            Image(systemName: preset.group == "自有与中转" ? "server.rack" : "cpu")
                                                .font(.system(size: 17, weight: .regular))
                                                .foregroundStyle(.primary)
                                                .frame(width: 24, alignment: .center)

                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(preset.name)
                                                    .font(AppFont.rowTitle)
                                                    .foregroundStyle(.primary)
                                                Text(preset.defaultModel)
                                                    .font(.system(size: 12, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }

                                            Spacer(minLength: 8)

                                            Image(systemName: "plus.circle")
                                                .font(.system(size: 17, weight: .regular))
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 54)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 700, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                    .padding(.top, 14)
                    .padding(.bottom, 40)
                }
            }
            .compatibleInlineNavigationTitle("添加 AI 模型")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
