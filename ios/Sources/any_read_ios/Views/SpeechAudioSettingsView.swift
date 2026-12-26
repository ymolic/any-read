import AnyDiagnostics
import SwiftUI
import UIKit

/// Level-2 Settings Page: Speech & Neural Audio Track Configuration (`Settings -> 查词与 AI -> 语音与音轨`).
/// Requires at most two keys (Groq + Deepgram) stored exclusively in iOS Keychain (`KeychainStore`),
/// strictly adhering to the monochrome Apple HIG card system.
public struct SpeechAudioSettingsView: View {
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var trackPlayer = AudioTrackPlayer.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var groqKeyInput: String = ""
    @State private var deepgramKeyInput: String = ""
    @State private var groqStatusText: String = ""
    @State private var deepgramStatusText: String = ""
    @State private var isTestingGroq: Bool = false
    @State private var isTestingDeepgram: Bool = false
    @State private var isPreviewingVoice: Bool = false
    @State private var showAdvancedEndpoints: Bool = false
    @State private var cacheStats: AudioCacheStats = AudioDiskCache.shared.stats()
    @State private var cacheActionMessage: String = ""
    @State private var isSyncingCloudSpeech: Bool = false
    @State private var cloudSpeechStatusText: String = ""

    public init() {}

    public var body: some View {
        ZStack {
            AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    groqSection
                    deepgramSection
                    cloudMcpSyncSection
                    offlineCacheSection
                }
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                .padding(.top, 14)
                .padding(.bottom, 40)
            }
            .compatibleScrollDismissesKeyboard()
        }
        .compatibleInlineNavigationTitle("语音与音轨")
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { AppTheme.hideKeyboard() }
            }
        }
        .onAppear {
            cacheStats = AudioDiskCache.shared.stats()
            Task { await store.refreshServerSpeechCapabilities() }
        }
        .onDisappear {
            trackPlayer.stopPreviewAudio()
            let trimmedGroq = groqKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedGroq.isEmpty {
                KeychainStore.save(trimmedGroq, account: SpeechAudioConfig.groqKeychainAccount)
                groqKeyInput = ""
            }
            let trimmedDeepgram = deepgramKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDeepgram.isEmpty {
                KeychainStore.save(trimmedDeepgram, account: SpeechAudioConfig.deepgramKeychainAccount)
                deepgramKeyInput = ""
            }
            persistNonSecretConfig()
        }
    }

    // MARK: - 1. Groq (Primary Word-Level Forced Alignment Engine)

    private var groqSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            UnifiedGroupSection("Groq · 词级对齐主引擎") {
                UnifiedToggleRow(
                    icon: "waveform.badge.magnifyingglass",
                    title: "启用 Groq 语音对齐",
                    isOn: $store.speechAudioConfig.groqEnabled,
                    accessibilityId: "settings.speech.groqToggle"
                )
                .onChange(of: store.speechAudioConfig.groqEnabled) { _ in persistNonSecretConfig() }

                UnifiedRowDivider(leadingInset: 16)

                UnifiedLabeledFieldRow(
                    label: "API Key",
                    placeholder: store.speechAudioConfig.hasGroqKey ? "已保存在 Keychain（输入可更新）" : "粘贴 Groq API Key (gsk_...)",
                    text: $groqKeyInput,
                    isSecure: true,
                    accessibilityId: "settings.speech.groqKeyField",
                    onSubmit: { saveGroqConfig() }
                )

                UnifiedRowDivider(leadingInset: 16)

                UnifiedLabeledFieldRow(
                    label: "模型",
                    placeholder: SpeechAudioConfig.defaultGroqModel,
                    text: $store.speechAudioConfig.groqModel,
                    isCode: true,
                    accessibilityId: "settings.speech.groqModelField",
                    onSubmit: { persistNonSecretConfig() }
                )

                if showAdvancedEndpoints {
                    UnifiedRowDivider(leadingInset: 16)
                    UnifiedLabeledFieldRow(
                        label: "端点",
                        placeholder: SpeechAudioConfig.defaultGroqEndpoint,
                        text: $store.speechAudioConfig.groqEndpoint,
                        isURL: true,
                        isCode: true
                    )
                }

                UnifiedRowDivider()

                Button {
                    AppTheme.hideKeyboard()
                    saveGroqConfig()
                } label: {
                    UnifiedActionRow(icon: "checkmark.circle", title: "保存 Groq 配置")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.speech.groqSaveButton")

                UnifiedRowDivider()

                Button {
                    AppTheme.hideKeyboard()
                    runGroqTest()
                } label: {
                    UnifiedActionRow(icon: "bolt", title: "测试 Groq 连通性", isLoading: isTestingGroq)
                }
                .buttonStyle(.plain)
                .disabled(isTestingGroq)
                .accessibilityIdentifier("settings.speech.groqTestButton")

                if !groqStatusText.isEmpty {
                    UnifiedRowDivider(leadingInset: 16)
                    Text(groqStatusText)
                        .font(.system(size: 13))
                        .lineSpacing(3.5)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }

                if store.speechAudioConfig.hasGroqKey {
                    UnifiedRowDivider()
                    Button(role: .destructive) {
                        AppTheme.hideKeyboard()
                        AppHaptics.impactLight()
                        KeychainStore.delete(account: SpeechAudioConfig.groqKeychainAccount)
                        store.objectWillChange.send()
                        AppDiagnostics.logger.log(
                            .info,
                            module: "settings",
                            event: "speech_auth_cleared",
                            fields: ["provider": .string("groq")]
                        )
                        groqStatusText = "已清除本机 Groq 密钥"
                        if store.hasServerToken && store.isCurrentOriginSpeechSyncAuthorized {
                            Task { await store.syncSpeechConfigToServer(clearGroqKey: true) }
                        }
                    } label: {
                        UnifiedActionRow(icon: "trash", title: "清除 Groq 密钥", isDestructive: true)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("默认使用 whisper-large-v3-turbo，毫秒级提取原声与拟真音轨词级时间轴。")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
        }
    }

    // MARK: - 2. Deepgram (Aura-2 Neural TTS + Nova-3 Backup ASR with Single Shared Key)

    private var deepgramSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            UnifiedGroupSection("Deepgram · 拟真语音合成与备选对齐") {
                UnifiedToggleRow(
                    icon: "speaker.wave.3",
                    title: "启用 Deepgram 音轨引擎",
                    isOn: $store.speechAudioConfig.deepgramEnabled,
                    accessibilityId: "settings.speech.deepgramToggle"
                )
                .onChange(of: store.speechAudioConfig.deepgramEnabled) { _ in persistNonSecretConfig() }

                UnifiedRowDivider(leadingInset: 16)

                UnifiedLabeledFieldRow(
                    label: "API Key",
                    placeholder: store.speechAudioConfig.hasDeepgramKey ? "已保存在 Keychain（同一 Key 复用）" : "粘贴 Deepgram API Key",
                    text: $deepgramKeyInput,
                    isSecure: true,
                    accessibilityId: "settings.speech.deepgramKeyField",
                    onSubmit: { saveDeepgramConfig() }
                )

                UnifiedRowDivider(leadingInset: 16)

                Menu {
                    ForEach(SpeechAlignmentPriority.allCases) { prio in
                        Button {
                            AppHaptics.selection()
                            store.speechAudioConfig.alignmentPriority = prio
                            persistNonSecretConfig()
                        } label: {
                            if store.speechAudioConfig.alignmentPriority == prio {
                                Label(prio.displayName, systemImage: "checkmark")
                            } else {
                                Text(prio.displayName)
                            }
                        }
                    }
                } label: {
                    UnifiedRowLabel(
                        icon: "arrow.left.arrow.right",
                        title: "对齐优先顺序",
                        value: store.speechAudioConfig.alignmentPriority.shortName
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.speech.priorityMenu")

                UnifiedRowDivider(leadingInset: 16)

                UnifiedLabeledFieldRow(
                    label: "音色 ID",
                    placeholder: DeepgramVoicePreset.defaultVoiceId,
                    text: $store.speechAudioConfig.deepgramVoiceId,
                    isCode: true,
                    accessibilityId: "settings.speech.voiceIdField",
                    onSubmit: {
                        store.speechAudioConfig.deepgramVoiceId = SpeechAudioConfig.sanitizedVoiceId(store.speechAudioConfig.deepgramVoiceId)
                        persistNonSecretConfig()
                    }
                )

                UnifiedRowDivider(leadingInset: 16)

                voicePresetGrid

                if showAdvancedEndpoints {
                    UnifiedRowDivider(leadingInset: 16)
                    UnifiedLabeledFieldRow(
                        label: "TTS 端点",
                        placeholder: SpeechAudioConfig.defaultDeepgramSpeakEndpoint,
                        text: $store.speechAudioConfig.deepgramSpeakEndpoint,
                        isURL: true,
                        isCode: true
                    )
                    UnifiedRowDivider(leadingInset: 16)
                    UnifiedLabeledFieldRow(
                        label: "ASR 端点",
                        placeholder: SpeechAudioConfig.defaultDeepgramListenEndpoint,
                        text: $store.speechAudioConfig.deepgramListenEndpoint,
                        isURL: true,
                        isCode: true
                    )
                }

                UnifiedRowDivider()

                Button {
                    AppTheme.hideKeyboard()
                    saveDeepgramConfig()
                } label: {
                    UnifiedActionRow(icon: "checkmark.circle", title: "保存 Deepgram 配置")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.speech.deepgramSaveButton")

                UnifiedRowDivider()

                Button {
                    AppTheme.hideKeyboard()
                    previewSelectedAuraVoice()
                } label: {
                    UnifiedActionRow(
                        icon: "play.circle",
                        title: "试听当前 Aura-2 音色",
                        value: selectedVoiceShortTitle,
                        isLoading: isPreviewingVoice
                    )
                }
                .buttonStyle(.plain)
                .disabled(isPreviewingVoice)
                .accessibilityIdentifier("settings.speech.previewVoiceButton")

                UnifiedRowDivider()

                Button {
                    AppTheme.hideKeyboard()
                    runDeepgramTest()
                } label: {
                    UnifiedActionRow(icon: "bolt", title: "测试 Deepgram 连通性", isLoading: isTestingDeepgram)
                }
                .buttonStyle(.plain)
                .disabled(isTestingDeepgram)
                .accessibilityIdentifier("settings.speech.deepgramTestButton")

                UnifiedRowDivider()

                Button {
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                        showAdvancedEndpoints.toggle()
                    }
                } label: {
                    UnifiedRowLabel(
                        icon: "slider.horizontal.below.rectangle",
                        title: "自定义接口端点",
                        value: showAdvancedEndpoints ? "收起" : "默认官方"
                    )
                }
                .buttonStyle(.plain)

                if !deepgramStatusText.isEmpty {
                    UnifiedRowDivider(leadingInset: 16)
                    Text(deepgramStatusText)
                        .font(.system(size: 13))
                        .lineSpacing(3.5)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }

                if store.speechAudioConfig.hasDeepgramKey {
                    UnifiedRowDivider()
                    Button(role: .destructive) {
                        AppTheme.hideKeyboard()
                        AppHaptics.impactLight()
                        KeychainStore.delete(account: SpeechAudioConfig.deepgramKeychainAccount)
                        store.objectWillChange.send()
                        AppDiagnostics.logger.log(
                            .info,
                            module: "settings",
                            event: "speech_auth_cleared",
                            fields: ["provider": .string("deepgram")]
                        )
                        deepgramStatusText = "已清除本机 Deepgram 密钥"
                        if store.hasServerToken && store.isCurrentOriginSpeechSyncAuthorized {
                            Task { await store.syncSpeechConfigToServer(clearDeepgramKey: true) }
                        }
                    } label: {
                        UnifiedActionRow(icon: "trash", title: "清除 Deepgram 密钥", isDestructive: true)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("同一把 Deepgram Key 同时驱动 Aura-2 拟真语音合成与 Nova-3 词级对齐备选（Groq 超 24 MB 或限流时自动无缝接管）。密钥仅保存在本机 Keychain。")
                .font(.system(size: 12.5))
                .lineSpacing(3)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
        }
    }

    private var selectedVoiceShortTitle: String {
        let cur = store.speechAudioConfig.deepgramVoiceId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let hit = DeepgramVoicePreset.curated.first(where: { $0.id == cur }) {
            return "\(hit.name) · \(hit.genderAndAccent)"
        }
        return cur
    }

    private var voicePresetGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("精选 Aura-2 英文音色")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 8)], spacing: 8) {
                ForEach(DeepgramVoicePreset.curated) { preset in
                    let active = store.speechAudioConfig.deepgramVoiceId.lowercased() == preset.id
                    Button {
                        AppHaptics.selection()
                        store.speechAudioConfig.deepgramVoiceId = preset.id
                        persistNonSecretConfig()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(preset.name)
                                    .font(.system(size: 13.5, weight: .semibold))
                                Spacer(minLength: 4)
                                Text(preset.genderAndAccent)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .opacity(active ? 0.86 : 0.68)
                            }
                            Text(preset.styleNote)
                                .font(.system(size: 11))
                                .opacity(active ? 0.86 : 0.68)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(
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
                    .accessibilityIdentifier("settings.speech.voice.\(preset.id)")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - 2b. Cloud MCP Speech Pipeline Sync (Owner-Only Write-Only AES-256-GCM)

    private var cloudMcpStatusLabel: String {
        guard store.hasServerToken else { return "未登录账号" }
        if !store.isCurrentOriginSpeechSyncAuthorized {
            if let caps = store.serverSpeechCapabilities, (caps.groqConfigured || caps.deepgramConfigured) {
                return "云端已配（未授权本机自动覆盖）"
            }
            return "未授权当前服务端"
        }
        guard let caps = store.serverSpeechCapabilities else { return "待检测" }
        if caps.groqConfigured && caps.deepgramConfigured {
            return "已同步就绪"
        }
        if caps.groqConfigured || caps.deepgramConfigured {
            return "部分就绪"
        }
        return "尚未配置"
    }

    private var currentOriginSyncBinding: Binding<Bool> {
        Binding(
            get: { store.isCurrentOriginSpeechSyncAuthorized },
            set: { enabled in
                AppHaptics.selection()
                store.setSpeechSyncAuthorizedForCurrentOrigin(enabled)
                if enabled {
                    syncSpeechToCloudNow()
                } else {
                    cloudSpeechStatusText = "已关闭向当前服务端自动同步语音密钥"
                }
            }
        )
    }

    private var cloudMcpSyncSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            UnifiedGroupSection("云端 MCP 音轨引擎") {
                UnifiedRowLabel(
                    icon: "icloud.and.arrow.up",
                    title: "Agent 抽轨与拟真合成",
                    value: cloudMcpStatusLabel,
                    showChevron: false
                )

                if store.hasServerToken {
                    UnifiedRowDivider(leadingInset: 16)
                    UnifiedToggleRow(
                        icon: "lock.shield",
                        title: "允许同步密钥至当前服务端",
                        isOn: currentOriginSyncBinding,
                        accessibilityId: "settings.speech.originSyncConsentToggle"
                    )

                    UnifiedRowDivider()
                    Button {
                        AppTheme.hideKeyboard()
                        syncSpeechToCloudNow()
                    } label: {
                        UnifiedActionRow(
                            icon: "arrow.triangle.2.circlepath",
                            title: store.isCurrentOriginSpeechSyncAuthorized ? "立即同步密钥至云端 MCP" : "授权并同步密钥至当前服务端",
                            isLoading: isSyncingCloudSpeech
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isSyncingCloudSpeech)
                    .accessibilityIdentifier("settings.speech.syncCloudButton")
                }

                if !cloudSpeechStatusText.isEmpty {
                    UnifiedRowDivider(leadingInset: 16)
                    Text(cloudSpeechStatusText)
                        .font(.system(size: 13))
                        .lineSpacing(3.5)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
            }

            Text("按服务器 Origin 独立管理密钥同步授权：首次登录新服务器默认不会上传 Groq/Deepgram 密钥；显式开启授权后，以 AES-256-GCM 单向同步至该服务端（Agent 无法读取明文）。")
                .font(.system(size: 12.5))
                .lineSpacing(3)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
        }
    }

    // MARK: - 3. Offline Audio Cache Management (500 MiB LRU, Active-Track Protected)

    private var offlineCacheSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            UnifiedGroupSection("离线音轨缓存") {
                UnifiedRowLabel(
                    icon: "internaldrive",
                    title: "已缓存音轨",
                    value: "\(cacheStats.formattedSummary) / 500 MB",
                    showChevron: false
                )

                if cacheStats.fileCount > 0 {
                    UnifiedRowDivider()
                    Button(role: .destructive) {
                        AppHaptics.impactLight()
                        let protected = trackPlayer.activeCacheKey.map { Set([$0]) } ?? []
                        cacheStats = AudioDiskCache.shared.clearAll(protectedArticleIds: protected)
                        cacheActionMessage = protected.isEmpty || cacheStats.fileCount == 0
                            ? "已清空本机离线音轨缓存"
                            : "已清理其余缓存（当前正在播放的音轨已保留）"
                    } label: {
                        UnifiedActionRow(icon: "trash", title: "一键清理离线音轨缓存", isDestructive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.speech.clearCacheButton")
                }

                if !cacheActionMessage.isEmpty {
                    UnifiedRowDivider(leadingInset: 16)
                    Text(cacheActionMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
            }

            Text("播放文章音轨时自动缓存至本机（不占用 iCloud 备份），二次播放与断网通勤零流量秒开。")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
        }
    }

    // MARK: - Actions

    private func persistNonSecretConfig() {
        store.speechAudioConfig.deepgramVoiceId = SpeechAudioConfig.sanitizedVoiceId(store.speechAudioConfig.deepgramVoiceId)
        store.saveSpeechAudioConfig()
        if store.hasServerToken && store.isCurrentOriginSpeechSyncAuthorized {
            Task { await store.syncSpeechConfigToServer() }
        }
    }

    private func syncSpeechToCloudNow() {
        isSyncingCloudSpeech = true
        cloudSpeechStatusText = ""
        Task {
            let ok = await store.syncSpeechConfigToServer(authorizeCurrentOrigin: true)
            isSyncingCloudSpeech = false
            if ok {
                AppHaptics.success()
                cloudSpeechStatusText = "已同步至云端 MCP 引擎"
            } else {
                cloudSpeechStatusText = "同步失败，请检查网络连接或服务端登录状态"
            }
        }
    }

    private func saveGroqConfig() {
        let trimmed = groqKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            KeychainStore.save(trimmed, account: SpeechAudioConfig.groqKeychainAccount)
            groqKeyInput = ""
        }
        persistNonSecretConfig()
        store.objectWillChange.send()
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "speech_config_saved",
            fields: [
                "provider": .string("groq"),
                "enabled": .bool(store.speechAudioConfig.groqEnabled),
                "model": .string(AppDiagnostics.safeLabel(store.speechAudioConfig.groqModel)),
                "endpoint_kind": .string(AppDiagnostics.endpointKind(store.speechAudioConfig.groqEndpoint)),
                "auth_configured": .bool(store.speechAudioConfig.hasGroqKey),
            ]
        )
        AppHaptics.success()
        groqStatusText = "已保存 Groq 配置"
    }

    private func saveDeepgramConfig() {
        let trimmed = deepgramKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            KeychainStore.save(trimmed, account: SpeechAudioConfig.deepgramKeychainAccount)
            deepgramKeyInput = ""
        }
        persistNonSecretConfig()
        store.objectWillChange.send()
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "speech_config_saved",
            fields: [
                "provider": .string("deepgram"),
                "enabled": .bool(store.speechAudioConfig.deepgramEnabled),
                "voice": .string(AppDiagnostics.safeLabel(store.speechAudioConfig.deepgramVoiceId)),
                "priority": .string(store.speechAudioConfig.alignmentPriority.rawValue),
                "endpoint_kind": .string(AppDiagnostics.endpointKind(store.speechAudioConfig.deepgramSpeakEndpoint)),
                "auth_configured": .bool(store.speechAudioConfig.hasDeepgramKey),
            ]
        )
        AppHaptics.success()
        deepgramStatusText = "已保存 Deepgram 配置"
    }

    private func runGroqTest() {
        saveGroqConfig()
        isTestingGroq = true
        groqStatusText = ""
        let cfg = store.speechAudioConfig
        Task {
            do {
                groqStatusText = try await SpeechASRClient.testGroqConnectivity(config: cfg)
                AppHaptics.success()
            } catch {
                groqStatusText = error.localizedDescription
            }
            isTestingGroq = false
        }
    }

    private func runDeepgramTest() {
        saveDeepgramConfig()
        isTestingDeepgram = true
        deepgramStatusText = ""
        let cfg = store.speechAudioConfig
        Task {
            do {
                deepgramStatusText = try await SpeechASRClient.testDeepgramConnectivity(config: cfg)
                AppHaptics.success()
            } catch {
                deepgramStatusText = error.localizedDescription
            }
            isTestingDeepgram = false
        }
    }

    private func previewSelectedAuraVoice() {
        saveDeepgramConfig()
        let key = (KeychainStore.load(account: SpeechAudioConfig.deepgramKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            deepgramStatusText = SpeechPipelineError.missingDeepgramKey.localizedDescription
            return
        }
        isPreviewingVoice = true
        deepgramStatusText = ""
        let cfg = store.speechAudioConfig
        let voice = SpeechAudioConfig.sanitizedVoiceId(cfg.deepgramVoiceId)
        let start = AppDiagnostics.nowMonotonic()

        Task {
            do {
                let sample = "Small daily sessions in English pay off in the long run."
                let mp3Data = try await DeepgramAuraTTSProvider().synthesizeChunk(
                    text: sample,
                    voiceId: voice,
                    endpoint: cfg.deepgramSpeakEndpoint,
                    apiKey: key
                )
                try trackPlayer.playPreviewAudioData(mp3Data)
                let elapsed = AppDiagnostics.elapsedMS(since: start)
                AppDiagnostics.logger.log(
                    .info,
                    module: "speech",
                    event: "tts_preview",
                    fields: [
                        "voice": .string(AppDiagnostics.safeLabel(voice)),
                        "audio_bytes": .integer(Int64(mp3Data.count)),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
                deepgramStatusText = "正在试听 \(voice)（\(elapsed) ms）"
                AppHaptics.success()
            } catch {
                deepgramStatusText = error.localizedDescription
            }
            isPreviewingVoice = false
        }
    }
}
