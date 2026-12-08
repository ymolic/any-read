import AnyDiagnostics
import Foundation
import NaturalLanguage
import SwiftUI
import UIKit

public struct ReaderPreferences: Codable, Equatable, Sendable {
    public static var defaultConfiguredServerBaseURL: String {
        let raw = Bundle.main.infoDictionary?["AnyReadDefaultServerBaseURL"] as? String ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var serverBaseURL: String = ReaderPreferences.defaultConfiguredServerBaseURL
    public var loggedInUsername: String = ""
    public var serverTokenOrigin: String = ""
    public var loggedInUsernamesByOrigin: [String: String] = [:]
    public var colorTheme: ReaderColorTheme = .system
    public var fontSize: Double = 19.0
    public var lineSpacing: Double = 10.0
    public var useSerifFont: Bool = false
    public var showBilingualDefault: Bool = false
    public var highlightVocab: Bool = true
    public var highlightPhrases: Bool = true
    public var autoTranslateSelection: Bool = true
    public var speechAccent: SpeechAccent = .us
    public var speechRate: Float = 0.48
    public var audioTrackSpeed: Float = 1.0
    public var primaryTranslationEngine: TranslationEngineKind = .deepl
    public var activeLLMProviderId: String = "openai"
    public var reviewCheckInDates: [String] = []
    public var reviewRecallMode: String = "recognition"
    public var dismissedStarterArticleIds: Set<String> = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawBase = (try? c.decode(String.self, forKey: .serverBaseURL)) ?? Self.defaultConfiguredServerBaseURL
        self.serverBaseURL = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
        self.loggedInUsername = (try? c.decode(String.self, forKey: .loggedInUsername)) ?? ""
        self.serverTokenOrigin = (try? c.decode(String.self, forKey: .serverTokenOrigin)) ?? ""
        self.loggedInUsernamesByOrigin = (try? c.decode([String: String].self, forKey: .loggedInUsernamesByOrigin)) ?? [:]
        self.colorTheme = (try? c.decode(ReaderColorTheme.self, forKey: .colorTheme)) ?? .system
        self.fontSize = (try? c.decode(Double.self, forKey: .fontSize)) ?? 19.0
        self.lineSpacing = (try? c.decode(Double.self, forKey: .lineSpacing)) ?? 10.0
        self.useSerifFont = (try? c.decode(Bool.self, forKey: .useSerifFont)) ?? false
        self.showBilingualDefault = (try? c.decode(Bool.self, forKey: .showBilingualDefault)) ?? false
        self.highlightVocab = (try? c.decode(Bool.self, forKey: .highlightVocab)) ?? true
        self.highlightPhrases = (try? c.decode(Bool.self, forKey: .highlightPhrases)) ?? true
        self.autoTranslateSelection = (try? c.decode(Bool.self, forKey: .autoTranslateSelection)) ?? true
        self.speechAccent = (try? c.decode(SpeechAccent.self, forKey: .speechAccent)) ?? .us
        self.speechRate = (try? c.decode(Float.self, forKey: .speechRate)) ?? 0.48
        self.audioTrackSpeed = (try? c.decode(Float.self, forKey: .audioTrackSpeed)) ?? 1.0
        self.primaryTranslationEngine = (try? c.decode(TranslationEngineKind.self, forKey: .primaryTranslationEngine)) ?? .deepl
        self.activeLLMProviderId = (try? c.decode(String.self, forKey: .activeLLMProviderId)) ?? "openai"
        self.reviewCheckInDates = (try? c.decode([String].self, forKey: .reviewCheckInDates)) ?? []
        let rawRecallMode = (try? c.decode(String.self, forKey: .reviewRecallMode)) ?? "recognition"
        self.reviewRecallMode = ReviewRecallMode(storedValue: rawRecallMode).rawValue
        self.dismissedStarterArticleIds = (try? c.decode(Set<String>.self, forKey: .dismissedStarterArticleIds)) ?? []
    }
}

@MainActor
public final class ReadLibraryStore: ObservableObject {
    public static let shared = ReadLibraryStore()
    public static let serverTokenKeychainAccount = ServerOriginGuard.legacyKeychainAccount

    @Published public var articles: [ReadArticle] = []
    @Published public var vocabItems: [VocabItem] = [] {
        didSet {
            rebuildVocabLookupMapsImmediatelyAndScheduleExpansion()
            scheduleWidgetSnapshotWrite()
        }
    }
    /// Cached O(1) active (unmastered) surface + inflected vocabulary forms for zero-hitch 120Hz TextKit highlighting.
    @Published public private(set) var activeVocabTerms: Set<String> = []
    /// Cached O(1) surface/inflection -> normalizedTerm lookup map so tapping `resonated` links to saved `resonate`.
    private var normalizedVocabBySurfaceForm: [String: String] = [:]
    private var cachedInflectionFamilies: [String: Set<String>] = [:]
    private var lemmaExpansionGeneration: UInt64 = 0
    private var widgetSnapshotTask: Task<Void, Never>? = nil
    private var pendingArticleDeletes = ScopedPendingArticleDeletes()
    private var articleDeletesURL: URL { storeDir.appendingPathComponent("pending_article_deletes.json") }
    private var pendingVocabSync = ScopedPendingVocabSyncLedger()

    public private(set) var sessionEpoch: UInt64 = 1
    private var activeLoadedOrigin: String? = nil
    private var diskWriteSequence: UInt64 = 1
    private var isLoadingFromDisk: Bool = false
    private var isAdjustingPreferencesInternally: Bool = false

    @Published public var preferences: ReaderPreferences = ReaderPreferences() {
        didSet {
            guard !isLoadingFromDisk, !isAdjustingPreferencesInternally else { return }
            if oldValue.serverBaseURL != preferences.serverBaseURL {
                handleServerBaseURLChanged(from: oldValue.serverBaseURL, to: preferences.serverBaseURL)
            }
        }
    }
    @Published public var translationProviders: [TranslationProviderConfig] = TranslationProviderConfig.defaults()
    @Published public var llmProviders: [LLMProviderConfig] = LLMProviderConfig.defaults()
    @Published public var speechAudioConfig: SpeechAudioConfig = SpeechAudioConfig()
    @Published public private(set) var serverSpeechCapabilities: ServerSpeechCapabilities? = nil

    @Published public var isSyncing: Bool = false
    @Published public var syncStatusMessage: String = ""
    @Published public var lastSyncError: String? = nil

    private let storeDir: URL
    private let diskQueue = DispatchQueue(label: "app.anyread.ios.disk-io", qos: .utility)
    private var articlesURL: URL { storeDir.appendingPathComponent("articles.json") }
    private var vocabURL: URL { storeDir.appendingPathComponent("vocab.json") }
    private var pendingVocabURL: URL { storeDir.appendingPathComponent("pending_vocab_sync.json") }
    private var prefsURL: URL { storeDir.appendingPathComponent("preferences.json") }
    private var translatorsURL: URL { storeDir.appendingPathComponent("translators.json") }
    private var llmProvidersURL: URL { storeDir.appendingPathComponent("llm_providers.json") }
    private var speechAudioURL: URL { storeDir.appendingPathComponent("speech_audio.json") }

    private var startupElapsedMS: Int64 = 0
    private var didMigrateLegacyEndpoint: Bool = false
    private var startupReadFailures: [[String: DiagnosticValue]] = []
    private var didEmitStartupLog: Bool = false

    private init() {
        let start = AppDiagnostics.nowMonotonic()
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.storeDir = appSupport.appendingPathComponent("AnyReadStore", isDirectory: true)
        try? FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        loadFromDisk()
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANYREAD_DEBUG_QA_SEED"] == "1" {
            injectDebugQASeedData()
            persistActiveLibraryState(synchronously: true)
        }
        #endif
        self.startupElapsedMS = AppDiagnostics.elapsedMS(since: start)
    }

    public func emitStartupDiagnostics() {
        guard !didEmitStartupLog else { return }
        didEmitStartupLog = true

        if didMigrateLegacyEndpoint {
            AppDiagnostics.logger.log(
                .info,
                module: "store",
                event: "endpoint_migrated",
                fields: ["endpoint_kind": .string(AppDiagnostics.endpointKind(preferences.serverBaseURL))]
            )
        }
        for failure in startupReadFailures {
            AppDiagnostics.logger.log(.error, module: "store", event: "disk_read_failed", fields: failure)
        }
        startupReadFailures.removeAll()

        let remoteArticleCount = articles.filter { !$0.id.hasPrefix("local_") }.count
        AppDiagnostics.logger.log(
            .info,
            module: "store",
            event: "loaded",
            fields: [
                "article_count": .integer(Int64(articles.count)),
                "remote_article_count": .integer(Int64(remoteArticleCount)),
                "vocab_count": .integer(Int64(vocabItems.count)),
                "active_vocab_count": .integer(Int64(activeVocabTerms.count)),
                "has_session": .bool(hasServerToken),
                "endpoint_kind": .string(AppDiagnostics.endpointKind(preferences.serverBaseURL)),
                "primary_translator": .string(preferences.primaryTranslationEngine.rawValue),
                "llm_preset": .string(AppDiagnostics.safeLabel(activeLLMProvider?.presetId ?? "none")),
                "elapsed_ms": .integer(startupElapsedMS),
            ]
        )
    }

    // MARK: - Computed Helpers & Origin-Bound Session Guard

    public var currentServerOrigin: String? {
        let raw = preferences.serverBaseURL
        guard ServerOriginGuard.isTransportAllowed(for: raw) else { return nil }
        return ServerOriginGuard.canonicalOrigin(for: raw)
    }

    private var activeSyncBucketKey: String {
        currentServerOrigin ?? ServerOriginGuard.localUnboundBucketKey
    }

    public var hasServerToken: Bool {
        guard let origin = currentServerOrigin else { return false }
        return KeychainStore.hasValue(account: ServerOriginGuard.keychainAccount(forOrigin: origin))
    }

    public var serverToken: String {
        guard let origin = currentServerOrigin else { return "" }
        return KeychainStore.load(account: ServerOriginGuard.keychainAccount(forOrigin: origin)) ?? ""
    }

    public func captureBoundSession() -> BoundServerSession? {
        let rawBase = preferences.serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let origin = currentServerOrigin else { return nil }
        let tok = KeychainStore.load(account: ServerOriginGuard.keychainAccount(forOrigin: origin)) ?? ""
        guard !tok.isEmpty else { return nil }
        AnyReadAPIClient.shared.bindToken(tok, toOrigin: origin)
        return BoundServerSession(epoch: sessionEpoch, origin: origin, baseURL: rawBase, token: tok)
    }

    public func isBoundSessionCurrent(_ session: BoundServerSession) -> Bool {
        session.matches(currentEpoch: sessionEpoch, currentOrigin: currentServerOrigin)
    }

    public var isCurrentOriginSpeechSyncAuthorized: Bool {
        speechAudioConfig.isCloudSyncAuthorized(forOrigin: currentServerOrigin)
    }

    public func setSpeechSyncAuthorizedForCurrentOrigin(_ authorized: Bool) {
        guard let origin = currentServerOrigin else { return }
        if speechAudioConfig.setCloudSyncAuthorized(authorized, forOrigin: origin) {
            saveSpeechAudioConfig()
            objectWillChange.send()
        }
    }

    private func allocateDiskWriteSequence() -> UInt64 {
        let seq = diskWriteSequence
        diskWriteSequence &+= 1
        return seq
    }

    public func flushPendingDiskWrites() {
        diskQueue.sync {}
    }

    private func persistActiveLibraryState(synchronously: Bool = false) {
        let ownerKey = OriginLibraryDiskStore.normalizeBucketOrigin(activeLoadedOrigin ?? currentServerOrigin)
        let articlesSnap = articles
        let vocabSnap = vocabItems
        let seq = allocateDiskWriteSequence()
        let dir = storeDir
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        let block: @Sendable () -> Void = {
            do {
                _ = try OriginLibraryDiskStore.persistStateSynchronously(
                    storeDir: dir,
                    ownerOriginKey: ownerKey,
                    articles: articlesSnap,
                    vocabItems: vocabSnap,
                    sequence: seq,
                    nowMs: nowMs
                )
            } catch {
                AppDiagnostics.logger.log(
                    .error,
                    module: "store",
                    event: "disk_write_failed",
                    fields: AppDiagnostics.errorFields(error, extra: ["target": .string("origin_library"), "async_io": .bool(!synchronously)])
                )
            }
        }
        if synchronously {
            diskQueue.sync(execute: block)
        } else {
            diskQueue.async(execute: block)
        }
    }

    public func applyServerBaseURL(_ newBaseURL: String) {
        let trimmed = newBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if preferences.serverBaseURL != trimmed {
            preferences.serverBaseURL = trimmed
        } else {
            savePreferences()
        }
    }

    private func handleServerBaseURLChanged(from oldBase: String, to newBase: String) {
        let oldCanonical = ServerOriginGuard.canonicalOrigin(for: oldBase)
        let newCanonical = currentServerOrigin
        guard oldCanonical != newCanonical else {
            savePreferences()
            return
        }

        sessionEpoch &+= 1
        isSyncing = false
        syncStatusMessage = ""
        lastSyncError = nil
        serverSpeechCapabilities = nil

        if let activeId = AudioTrackPlayer.shared.activeArticleId, !activeId.hasPrefix("local_") {
            AudioTrackPlayer.shared.stop()
        }

        isAdjustingPreferencesInternally = true
        if let nextOrigin = newCanonical {
            let existingTok = KeychainStore.load(account: ServerOriginGuard.keychainAccount(forOrigin: nextOrigin)) ?? ""
            if !existingTok.isEmpty {
                AnyReadAPIClient.shared.bindToken(existingTok, toOrigin: nextOrigin)
                preferences.serverTokenOrigin = nextOrigin
                preferences.loggedInUsername = preferences.loggedInUsernamesByOrigin[nextOrigin] ?? ""
            } else {
                preferences.loggedInUsername = ""
            }
        } else {
            preferences.loggedInUsername = ""
        }
        isAdjustingPreferencesInternally = false

        let prevOriginForSwitch = activeLoadedOrigin ?? oldCanonical ?? ServerOriginGuard.localUnboundBucketKey
        let currentArticlesSnap = articles
        let currentVocabSnap = vocabItems
        let pendingDel = pendingArticleDeletes.ids(for: newCanonical)
        let dir = storeDir
        let prefsSnap = preferences
        let dismissedStarterIds = preferences.dismissedStarterArticleIds
        let prefsTargetURL = prefsURL

        let switched: (ownerOriginKey: String, articles: [ReadArticle], vocabItems: [VocabItem]) = diskQueue.sync {
            let res = OriginLibraryDiskStore.switchOriginSynchronously(
                storeDir: dir,
                fromOriginKey: prevOriginForSwitch,
                currentArticles: currentArticlesSnap,
                currentVocabItems: currentVocabSnap,
                toOriginKey: newCanonical,
                pendingDeletedIdsForTarget: pendingDel,
                starterArticlesProvider: { Self.filteredStarterArticles(dismissedIds: dismissedStarterIds) },
                allocateSequence: {
                    let s = self.diskWriteSequence
                    self.diskWriteSequence &+= 1
                    return s
                }
            )
            // Persist preferences.json ONLY AFTER outgoing & incoming origin snapshots + global manifest are on disk!
            if let prefsData = try? JSONEncoder().encode(prefsSnap) {
                try? prefsData.write(to: prefsTargetURL, options: .atomic)
            }
            return res
        }

        activeLoadedOrigin = (switched.ownerOriginKey == ServerOriginGuard.localUnboundBucketKey) ? nil : switched.ownerOriginKey
        articles = switched.articles
        vocabItems = switched.vocabItems

        AppDiagnostics.lifecycle.refreshIdentity()
        AppDiagnostics.logger.log(
            .info,
            module: "auth",
            event: "origin_switched",
            fields: [
                "endpoint_kind": .string(AppDiagnostics.endpointKind(newBase)),
                "has_session": .bool(hasServerToken),
            ]
        )
        objectWillChange.send()
    }

    public var remoteMcpURL: String {
        let base = preferences.serverBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !base.isEmpty else {
            return "https://read.example.com/mcp"
        }
        if base.hasSuffix("/read/v1") {
            return String(base.dropLast("/read/v1".count)) + "/mcp"
        }
        if base.hasSuffix("/v1") {
            return String(base.dropLast("/v1".count)) + "/mcp"
        }
        return base + "/mcp"
    }

    public var webConsoleURL: String {
        let base = preferences.serverBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !base.isEmpty else {
            return ""
        }
        if base.hasSuffix("/read/v1") {
            return String(base.dropLast("/read/v1".count)) + "/console"
        }
        if base.hasSuffix("/v1") {
            return String(base.dropLast("/v1".count)) + "/console"
        }
        return base + "/console"
    }

    public func saveServerToken(_ token: String, forOrigin explicitOrigin: String? = nil) {
        guard let origin = explicitOrigin ?? currentServerOrigin, !origin.isEmpty else { return }
        KeychainStore.save(token, account: ServerOriginGuard.keychainAccount(forOrigin: origin))
        AnyReadAPIClient.shared.bindToken(token, toOrigin: origin)
        objectWillChange.send()
    }

    public func signInAccount(
        username: String,
        password: String,
        isRegister: Bool,
        setupToken: String? = nil
    ) async throws {
        let trace = AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let mode = isRegister ? "register" : "login"
        let targetBaseURL = preferences.serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetBaseURL.isEmpty else { throw AnyReadAPIError.notConfigured }
        guard let targetOrigin = ServerOriginGuard.canonicalOrigin(for: targetBaseURL) else {
            throw AnyReadAPIError.invalidURL(targetBaseURL)
        }
        guard ServerOriginGuard.isTransportAllowed(for: targetBaseURL) else {
            throw AnyReadAPIError.insecurePlaintextHTTP
        }
        let epKind = AppDiagnostics.endpointKind(targetBaseURL)
        sessionEpoch &+= 1
        let authEpoch = sessionEpoch
        savePreferences()

        AppDiagnostics.logger.log(
            .info,
            module: "auth",
            event: "login_started",
            traceId: trace,
            fields: ["mode": .string(mode), "endpoint_kind": .string(epKind)]
        )

        let deviceName = UIDevice.current.name
        do {
            let session: ServerAuthSession
            if isRegister {
                session = try await AnyReadAPIClient.shared.register(
                    baseURL: targetBaseURL,
                    username: username,
                    password: password,
                    deviceName: deviceName,
                    setupToken: setupToken,
                    traceId: trace
                )
            } else {
                session = try await AnyReadAPIClient.shared.login(
                    baseURL: targetBaseURL,
                    username: username,
                    password: password,
                    deviceName: deviceName,
                    traceId: trace
                )
            }
            guard self.sessionEpoch == authEpoch, self.currentServerOrigin == targetOrigin else {
                AnyReadAPIClient.shared.unbindToken(session.token)
                throw AnyReadAPIError.originMismatch
            }
            AnyReadAPIClient.shared.bindToken(session.token, toOrigin: targetOrigin)
            KeychainStore.save(session.token, account: ServerOriginGuard.keychainAccount(forOrigin: targetOrigin))
            isAdjustingPreferencesInternally = true
            preferences.serverTokenOrigin = targetOrigin
            preferences.loggedInUsernamesByOrigin[targetOrigin] = session.user.username
            preferences.loggedInUsername = session.user.username
            isAdjustingPreferencesInternally = false
            activeLoadedOrigin = targetOrigin
            let unboundUpsertTerms = pendingVocabSync.bucket(for: ServerOriginGuard.localUnboundBucketKey).pendingUpsertTerms
            if pendingVocabSync.promoteLocalUnboundUpserts(to: targetOrigin) {
                let dir = storeDir
                let promotedItems: [VocabItem] = diskQueue.sync {
                    OriginLibraryDiskStore.consumePromotedLocalUnboundVocab(
                        normalizedTerms: unboundUpsertTerms,
                        in: dir,
                        allocateSequence: {
                            let s = self.diskWriteSequence
                            self.diskWriteSequence &+= 1
                            return s
                        }
                    )
                }
                if !promotedItems.isEmpty {
                    var combined = vocabItems
                    for item in promotedItems {
                        if let idx = combined.firstIndex(where: { $0.normalizedTerm == item.normalizedTerm }) {
                            combined[idx] = Self.mergeVocabPair(local: item, remote: combined[idx])
                        } else {
                            combined.append(item)
                        }
                    }
                    vocabItems = combined.sorted { $0.updatedAt > $1.updatedAt }
                    persistActiveLibraryState(synchronously: true)
                }
                savePendingVocabSync()
            }
            AppDiagnostics.lifecycle.refreshIdentity()
            AppDiagnostics.logger.log(
                .info,
                module: "auth",
                event: "login_success",
                traceId: trace,
                fields: [
                    "mode": .string(mode),
                    "endpoint_kind": .string(epKind),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            savePreferences()
            objectWillChange.send()
            await syncAllFromServer(traceId: trace, trigger: "post_login")
            // Never auto-upload Groq/Deepgram keys on first login to a new server without per-origin user consent.
            if speechAudioConfig.isCloudSyncAuthorized(forOrigin: targetOrigin),
               (speechAudioConfig.hasGroqKey || speechAudioConfig.hasDeepgramKey) {
                await syncSpeechConfigToServer(traceId: trace)
            } else {
                await refreshServerSpeechCapabilities(traceId: trace)
            }
        } catch {
            AppDiagnostics.logger.log(
                .warning,
                module: "auth",
                event: "login_failed",
                traceId: trace,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "mode": .string(mode),
                    "endpoint_kind": .string(epKind),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
            throw error
        }
    }

    public func signOutAccount() async {
        let trace = AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let captured = captureBoundSession()
        let epKind = AppDiagnostics.endpointKind(captured?.baseURL ?? preferences.serverBaseURL)
        sessionEpoch &+= 1
        let logoutEpoch = sessionEpoch
        isSyncing = false
        serverSpeechCapabilities = nil

        AppDiagnostics.logger.log(
            .info,
            module: "auth",
            event: "logout_started",
            traceId: trace,
            fields: ["has_session": .bool(captured != nil), "endpoint_kind": .string(epKind)]
        )
        if let captured {
            KeychainStore.delete(account: ServerOriginGuard.keychainAccount(forOrigin: captured.origin))
            isAdjustingPreferencesInternally = true
            preferences.loggedInUsernamesByOrigin.removeValue(forKey: captured.origin)
            preferences.loggedInUsername = ""
            isAdjustingPreferencesInternally = false
            do {
                try await AnyReadAPIClient.shared.logout(baseURL: captured.baseURL, token: captured.token, traceId: trace)
            } catch {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "auth",
                    event: "remote_logout_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: ["endpoint_kind": .string(epKind)])
                )
            }
            AnyReadAPIClient.shared.unbindToken(captured.token)
        } else {
            isAdjustingPreferencesInternally = true
            preferences.loggedInUsername = ""
            isAdjustingPreferencesInternally = false
        }
        KeychainStore.delete(account: ServerOriginGuard.legacyKeychainAccount)
        guard self.sessionEpoch == logoutEpoch else { return }
        AppDiagnostics.lifecycle.refreshIdentity()
        savePreferences()
        syncStatusMessage = ""
        objectWillChange.send()
        AppDiagnostics.logger.log(
            .info,
            module: "auth",
            event: "logout_completed",
            traceId: trace,
            fields: ["elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start))]
        )
    }

    public var activeLLMProvider: LLMProviderConfig? {
        if let exact = llmProviders.first(where: { $0.id == preferences.activeLLMProviderId }) {
            return exact
        }
        return llmProviders.first(where: { $0.hasAPIKey }) ?? llmProviders.first
    }

    public var primaryTranslationConfig: TranslationProviderConfig {
        if let exact = translationProviders.first(where: { $0.kind == preferences.primaryTranslationEngine }) {
            return exact
        }
        return translationProviders.first ?? TranslationProviderConfig(kind: .deepl, enabled: true)
    }

    public var enabledTranslationConfigs: [TranslationProviderConfig] {
        translationProviders.filter { $0.enabled }
    }

    public func isTermSaved(_ term: String) -> VocabItem? {
        matchingSavedVocab(for: term, lemmaHint: nil)
    }

    /// O(1) lemma-aware vocabulary lookup: matches exact normalized term, inflected surface form, or dictionary lemma hint.
    public func matchingSavedVocab(for rawTerm: String, lemmaHint: String? = nil) -> VocabItem? {
        let norm = Self.normalizeLookupTerm(rawTerm)
        guard !norm.isEmpty else { return nil }
        if let exact = vocabItems.first(where: { $0.normalizedTerm == norm }) {
            return exact
        }
        if let mappedNorm = normalizedVocabBySurfaceForm[norm],
           let hit = vocabItems.first(where: { $0.normalizedTerm == mappedNorm }) {
            return hit
        }
        if let hint = lemmaHint {
            let normHint = Self.normalizeLookupTerm(hint)
            if !normHint.isEmpty {
                if let exact = vocabItems.first(where: { $0.normalizedTerm == normHint }) {
                    return exact
                }
                if let mappedNorm = normalizedVocabBySurfaceForm[normHint],
                   let hit = vocabItems.first(where: { $0.normalizedTerm == mappedNorm }) {
                    return hit
                }
            }
        }
        return nil
    }

    public static func normalizeLookupTerm(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'-’ ")).inverted)
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var streakDays: Int {
        FSRSEngine.computeStreakDays(
            checkInDates: preferences.reviewCheckInDates,
            today: Self.todayCalendarString()
        )
    }

    private static func todayCalendarString() -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone.current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: Date())
    }

    private func recordTodayReviewCheckIn() {
        let today = Self.todayCalendarString()
        if !preferences.reviewCheckInDates.contains(today) {
            preferences.reviewCheckInDates.append(today)
            if preferences.reviewCheckInDates.count > 180 {
                preferences.reviewCheckInDates = Array(preferences.reviewCheckInDates.suffix(180))
            }
            savePreferences()
        }
    }

    private func rebuildVocabLookupMapsImmediatelyAndScheduleExpansion() {
        var activeSet: Set<String> = []
        var surfaceMap: [String: String] = [:]
        var missingTerms: [String] = []

        for item in vocabItems {
            let norm = item.normalizedTerm
            guard !norm.isEmpty else { continue }
            let forms: Set<String>
            if let cached = cachedInflectionFamilies[norm] {
                forms = cached
            } else {
                forms = [norm]
                missingTerms.append(norm)
            }
            surfaceMap[norm] = norm
            for f in forms {
                if surfaceMap[f] == nil {
                    surfaceMap[f] = norm
                }
                if item.status != .mastered {
                    activeSet.insert(f)
                }
            }
        }

        if activeVocabTerms != activeSet {
            activeVocabTerms = activeSet
        }
        normalizedVocabBySurfaceForm = surfaceMap

        guard !missingTerms.isEmpty else { return }
        lemmaExpansionGeneration &+= 1
        let expectedGen = lemmaExpansionGeneration
        let uniqueMissing = Array(Set(missingTerms))
        let start = AppDiagnostics.nowMonotonic()

        Task.detached(priority: .utility) {
            let expanded = LocalDictionaryEngine.shared.expandInflectionFamilies(for: uniqueMissing)
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (k, v) in expanded {
                    self.cachedInflectionFamilies[k] = v
                }
                guard self.lemmaExpansionGeneration == expectedGen else { return }
                var nextActive: Set<String> = []
                var nextSurface: [String: String] = [:]
                for item in self.vocabItems {
                    let norm = item.normalizedTerm
                    guard !norm.isEmpty else { continue }
                    let forms = self.cachedInflectionFamilies[norm] ?? [norm]
                    nextSurface[norm] = norm
                    for f in forms {
                        if nextSurface[f] == nil {
                            nextSurface[f] = norm
                        }
                        if item.status != .mastered {
                            nextActive.insert(f)
                        }
                    }
                }
                self.normalizedVocabBySurfaceForm = nextSurface
                if self.activeVocabTerms != nextActive {
                    self.activeVocabTerms = nextActive
                }
                AppDiagnostics.logger.log(
                    .debug,
                    module: "dict",
                    event: "vocab_surface_expanded",
                    fields: [
                        "expanded_terms": .integer(Int64(uniqueMissing.count)),
                        "active_surfaces": .integer(Int64(nextActive.count)),
                        "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    ]
                )
            }
        }
    }

    private func scheduleWidgetSnapshotWrite() {
        widgetSnapshotTask?.cancel()
        let itemsSnapshot = vocabItems
        let streak = streakDays
        let dir = storeDir
        widgetSnapshotTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            let snapshot = WidgetSnapshotStore.buildSnapshot(vocabItems: itemsSnapshot, streakDays: streak)
            let res = WidgetSnapshotStore.writeSnapshot(snapshot, fallbackDirectory: dir)
            AppDiagnostics.logger.log(
                .debug,
                module: "vocab",
                event: "widget_snapshot_synced",
                fields: [
                    "due_count": .integer(Int64(snapshot.dueCount)),
                    "new_count": .integer(Int64(snapshot.newCount)),
                    "top_count": .integer(Int64(snapshot.topItems.count)),
                    "app_group_ok": .bool(res.wroteAppGroup),
                    "local_ok": .bool(res.wroteFallback),
                ]
            )
        }
    }

    // MARK: - Cloud Sync

    public func syncAllFromServer(traceId: String? = nil, trigger: String = "manual") async {
        let safeTrigger = AppDiagnostics.safeLabel(trigger)
        guard let ctx = captureBoundSession() else {
            syncStatusMessage = "离线模式（未登录当前服务端）"
            AppDiagnostics.logger.log(
                .debug,
                module: "sync",
                event: "skipped_no_session",
                traceId: traceId,
                fields: ["trigger": .string(safeTrigger)]
            )
            return
        }
        guard !isSyncing else {
            AppDiagnostics.logger.log(
                .debug,
                module: "sync",
                event: "coalesced_inflight",
                traceId: traceId,
                fields: ["trigger": .string(safeTrigger)]
            )
            return
        }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let epKind = AppDiagnostics.endpointKind(ctx.baseURL)
        let syncEpoch = ctx.epoch

        isSyncing = true
        lastSyncError = nil
        defer {
            if self.sessionEpoch == syncEpoch {
                self.isSyncing = false
            }
        }

        AppDiagnostics.logger.log(
            .debug,
            module: "sync",
            event: "started",
            traceId: trace,
            fields: [
                "trigger": .string(safeTrigger),
                "endpoint_kind": .string(epKind),
                "local_articles": .integer(Int64(articles.count)),
                "local_vocab": .integer(Int64(vocabItems.count)),
            ]
        )

        do {
            AnyReadAPIClient.shared.bindToken(ctx.token, toOrigin: ctx.origin)
            var confirmedDeletes: Set<String> = []
            for id in Array(pendingArticleDeletes.ids(for: ctx.origin)) {
                guard isBoundSessionCurrent(ctx) else { return }
                if await sendArticleDeletion(id, session: ctx, trace: trace) { confirmedDeletes.insert(id) }
            }
            guard isBoundSessionCurrent(ctx) else { return }

            // Flush any offline pending vocab deletes & upserts scoped strictly to ctx.origin
            let originBucket = pendingVocabSync.bucket(for: ctx.origin)
            if !originBucket.pendingDeleteIds.isEmpty {
                let idsToDelete = Array(originBucket.pendingDeleteIds)
                for delId in idsToDelete {
                    guard isBoundSessionCurrent(ctx) else { return }
                    do {
                        try await AnyReadAPIClient.shared.deleteVocab(
                            id: delId,
                            baseURL: ctx.baseURL,
                            token: ctx.token,
                            traceId: trace
                        )
                        if isBoundSessionCurrent(ctx) {
                            pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingDeleteIds.remove(delId) }
                        }
                    } catch {
                        if case AnyReadAPIError.httpError(404, _) = error, isBoundSessionCurrent(ctx) {
                            pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingDeleteIds.remove(delId) }
                        }
                    }
                }
                if isBoundSessionCurrent(ctx) {
                    savePendingVocabSync()
                }
            }

            let refreshedBucket = pendingVocabSync.bucket(for: ctx.origin)
            if !refreshedBucket.pendingUpsertTerms.isEmpty {
                let pendingTerms = Array(refreshedBucket.pendingUpsertTerms)
                for normTerm in pendingTerms {
                    guard isBoundSessionCurrent(ctx) else { return }
                    guard let localItem = vocabItems.first(where: { $0.normalizedTerm == normTerm }) else {
                        pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingUpsertTerms.remove(normTerm) }
                        continue
                    }
                    let pushStamp = localItem.updatedAt
                    if let synced = try? await AnyReadAPIClient.shared.upsertVocab(
                        localItem,
                        baseURL: ctx.baseURL,
                        token: ctx.token,
                        traceId: trace
                    ) {
                        guard isBoundSessionCurrent(ctx) else { return }
                        if let curIdx = vocabItems.firstIndex(where: { $0.normalizedTerm == normTerm }),
                           vocabItems[curIdx].updatedAt <= pushStamp {
                            vocabItems[curIdx] = Self.mergeVocabPair(local: vocabItems[curIdx], remote: synced)
                            pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingUpsertTerms.remove(normTerm) }
                        }
                    }
                }
                if isBoundSessionCurrent(ctx) {
                    savePendingVocabSync()
                }
            }

            guard isBoundSessionCurrent(ctx) else { return }
            async let remoteArticlesTask = AnyReadAPIClient.shared.fetchArticles(
                baseURL: ctx.baseURL,
                token: ctx.token,
                traceId: trace
            )
            async let remoteVocabTask = AnyReadAPIClient.shared.fetchVocab(
                baseURL: ctx.baseURL,
                token: ctx.token,
                traceId: trace
            )
            let (remoteSummaries, remoteVocab) = try await (remoteArticlesTask, remoteVocabTask)
            guard isBoundSessionCurrent(ctx) else { return }

            let activePendingDeletes = pendingArticleDeletes.ids(for: ctx.origin)
            // Merge while preserving locally loaded paragraphs & annotations when updatedAt matches
            let localById = Dictionary(uniqueKeysWithValues: articles.map { ($0.id, $0) })
            var merged: [ReadArticle] = []
            var preservedDetails = 0
            for var summary in remoteSummaries where !activePendingDeletes.contains(summary.id) {
                if let local = localById[summary.id] {
                    if local.readProgress > summary.readProgress {
                        summary.readProgress = local.readProgress
                        summary.lastParagraphIndex = max(summary.lastParagraphIndex, local.lastParagraphIndex)
                    }
                    if local.updatedAt >= summary.updatedAt, local.hasBodyLoaded {
                        summary.paragraphs = local.paragraphs
                        preservedDetails += 1
                    }
                    if !local.annotations.isEmpty {
                        summary.annotations = Self.mergeAnnotationsPreservingLocal(
                            local: local.annotations,
                            remote: summary.annotations
                        )
                    }
                }
                merged.append(summary)
            }
            // Keep only user-created local offline articles; drop starter demo placeholders once server articles arrive
            var localOnlyArticles = 0
            for local in articles where local.id.hasPrefix("local_") && !local.id.hasPrefix("local_demo_") {
                if !merged.contains(where: { $0.id == local.id }) {
                    merged.append(local)
                    localOnlyArticles += 1
                }
            }
            if merged.isEmpty {
                merged = Self.filteredStarterArticles(dismissedIds: preferences.dismissedStarterArticleIds)
            }
            pendingArticleDeletes.subtract(confirmedDeletes.subtracting(Set(remoteSummaries.map(\.id))), for: ctx.origin)
            savePendingArticleDeletes()
            if let activeId = AudioTrackPlayer.shared.activeArticleId,
               let fresh = merged.first(where: { $0.id == activeId }),
               AudioDiskCache.scopedCacheKey(for: fresh.audioCacheKey, origin: ctx.origin) != AudioTrackPlayer.shared.activeCacheKey {
                AudioTrackPlayer.shared.stop()
            }
            let currentVocabBucket = pendingVocabSync.bucket(for: ctx.origin)
            articles = merged
            vocabItems = Self.mergeVocabLists(
                localItems: vocabItems,
                remoteItems: remoteVocab,
                pendingUpserts: currentVocabBucket.pendingUpsertTerms,
                pendingDeletes: currentVocabBucket.pendingDeleteIds
            )
            activeLoadedOrigin = ctx.origin
            persistActiveLibraryState()
            let remainingDeletes = pendingArticleDeletes.ids(for: ctx.origin)
            syncStatusMessage = remainingDeletes.isEmpty ? "已同步 \(remoteSummaries.count) 篇" : "有 \(remainingDeletes.count) 篇文章等待同步删除"

            AppDiagnostics.logger.log(
                .info,
                module: "sync",
                event: "completed",
                traceId: trace,
                fields: [
                    "trigger": .string(safeTrigger),
                    "remote_articles": .integer(Int64(remoteSummaries.count)),
                    "remote_vocab": .integer(Int64(remoteVocab.count)),
                    "merged_articles": .integer(Int64(merged.count)),
                    "preserved_details": .integer(Int64(preservedDetails)),
                    "local_only_articles": .integer(Int64(localOnlyArticles)),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
        } catch {
            guard isBoundSessionCurrent(ctx) else { return }
            lastSyncError = error.localizedDescription
            syncStatusMessage = error.localizedDescription
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            if case AnyReadAPIError.httpError(401, _) = error {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "sync",
                    event: "auth_expired",
                    traceId: trace,
                    fields: ["trigger": .string(safeTrigger), "endpoint_kind": .string(epKind)]
                )
            }
            if !AppDiagnostics.isCancellation(error) {
                AppDiagnostics.logger.log(
                    .error,
                    module: "sync",
                    event: "failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "trigger": .string(safeTrigger),
                        "endpoint_kind": .string(epKind),
                        "elapsed_ms": .integer(elapsed),
                    ])
                )
            }
        }
    }

    public func loadArticleDetailIfNeeded(articleId: String, traceId: String? = nil) async -> ReadArticle? {
        guard let idx = articles.firstIndex(where: { $0.id == articleId }) else {
            AppDiagnostics.logger.log(
                .warning,
                module: "sync",
                event: "article_detail_missing_local",
                traceId: traceId,
                fields: ["article_ref": .string(AppDiagnostics.shortRef(articleId))]
            )
            return nil
        }
        if articles[idx].id.hasPrefix("local_") {
            return articles[idx]
        }
        guard let ctx = captureBoundSession() else {
            return articles[idx]
        }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let hadCached = articles[idx].hasBodyLoaded
        let ref = AppDiagnostics.shortRef(articleId)
        do {
            let full = try await AnyReadAPIClient.shared.fetchArticleDetail(
                id: articleId,
                baseURL: ctx.baseURL,
                token: ctx.token,
                traceId: trace
            )
            guard isBoundSessionCurrent(ctx), let currentIdx = articles.firstIndex(where: { $0.id == articleId }) else {
                return articles.first { $0.id == articleId }
            }
            let existingLocal = articles[currentIdx]
            var mergedFull = full
            if existingLocal.readProgress > mergedFull.readProgress {
                mergedFull.readProgress = existingLocal.readProgress
                mergedFull.lastParagraphIndex = max(mergedFull.lastParagraphIndex, existingLocal.lastParagraphIndex)
            }
            if !existingLocal.annotations.isEmpty {
                mergedFull.annotations = Self.mergeAnnotationsPreservingLocal(
                    local: existingLocal.annotations,
                    remote: mergedFull.annotations
                )
            }
            articles[currentIdx] = mergedFull
            saveArticlesToDisk()
            AppDiagnostics.logger.log(
                .debug,
                module: "sync",
                event: "article_detail_loaded",
                traceId: trace,
                fields: [
                    "article_ref": .string(ref),
                    "had_cached_detail": .bool(hadCached),
                    "para_count": .integer(Int64(mergedFull.paragraphs.count)),
                    "sentence_count": .integer(Int64(mergedFull.sentenceCount)),
                    "annotation_count": .integer(Int64(mergedFull.annotations.count)),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            return mergedFull
        } catch {
            AppDiagnostics.logger.log(
                .error,
                module: "sync",
                event: "article_detail_failed",
                traceId: trace,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "article_ref": .string(ref),
                    "fallback_has_detail": .bool(hadCached),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
            return articles.first { $0.id == articleId }
        }
    }

    public func createArticleLocallyOrRemote(
        title: String,
        titleZh: String,
        sourcePlatform: String,
        sourceAuthor: String,
        sourceUrl: String,
        publishedAt: String,
        submittedBy: String,
        summary: String,
        cefrLevel: String = "",
        tags: [String],
        rawText: String,
        structuredParagraphs: [ArticleParagraph]? = nil
    ) async throws -> ReadArticle {
        let trace = AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let remoteCtx = captureBoundSession()
        let mode = remoteCtx != nil ? "remote" : "offline"
        let platform = AppDiagnostics.safeLabel(sourcePlatform)
        let rawTrimmedAuthor = sourceAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAuthor = rawTrimmedAuthor.isEmpty ? "Unknown" : rawTrimmedAuthor
        let cleanCefr = cefrLevel.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        AppDiagnostics.logger.log(
            .info,
            module: "library",
            event: "import_started",
            traceId: trace,
            fields: [
                "mode": .string(mode),
                "platform": .string(platform),
                "raw_chars": .integer(Int64(rawText.count)),
                "tag_count": .integer(Int64(tags.count)),
                "structured": .bool(structuredParagraphs?.isEmpty == false),
            ]
        )

        if let ctx = remoteCtx {
            do {
                var payload: [String: Any] = [
                    "title": title,
                    "title_zh": titleZh,
                    "source_platform": sourcePlatform,
                    "source_author": cleanAuthor,
                    "source_url": sourceUrl,
                    "published_at": publishedAt,
                    "submitted_by": submittedBy.isEmpty ? "reader" : submittedBy,
                    "summary": summary,
                    "cefr_level": cleanCefr,
                    "tags": tags,
                ]
                if let structuredParagraphs, !structuredParagraphs.isEmpty {
                    payload["paragraphs"] = structuredParagraphs.map { p in
                        [
                            "zh": p.zh,
                            "sentences": p.sentences.map { s in
                                [
                                    "text": s.text,
                                    "zh": s.zh,
                                    "phrases": s.phrases.map { ph in
                                        [
                                            "text": ph.text,
                                            "zh": ph.zh,
                                            "note": ph.note,
                                        ]
                                    },
                                ]
                            },
                        ]
                    }
                } else {
                    payload["raw_text"] = rawText
                }
                let payloadData = try JSONSerialization.data(withJSONObject: payload)
                let created = try await AnyReadAPIClient.shared.uploadArticle(
                    payloadData: payloadData,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
                let full = try await AnyReadAPIClient.shared.fetchArticleDetail(
                    id: created.id,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
                if isBoundSessionCurrent(ctx) {
                    articles.removeAll { $0.id == full.id }
                    articles.insert(full, at: 0)
                    saveArticlesToDisk()
                }
                AppDiagnostics.logger.log(
                    .info,
                    module: "library",
                    event: "import_succeeded",
                    traceId: trace,
                    fields: [
                        "article_ref": .string(AppDiagnostics.shortRef(full.id)),
                        "mode": .string("remote"),
                        "platform": .string(platform),
                        "para_count": .integer(Int64(full.paragraphs.count)),
                        "sentence_count": .integer(Int64(full.sentenceCount)),
                        "word_count": .integer(Int64(full.wordCount)),
                        "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    ]
                )
                return full
            } catch {
                AppDiagnostics.logger.log(
                    .error,
                    module: "library",
                    event: "import_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "mode": .string("remote"),
                        "platform": .string(platform),
                        "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    ])
                )
                throw error
            }
        }

        // Offline local creation using structured AI paragraphs or Apple NaturalLanguage sentence tokenizer
        let paragraphs = (structuredParagraphs?.isEmpty == false)
            ? structuredParagraphs!
            : Self.splitPlainTextLocally(rawText)
        let sentCount = paragraphs.reduce(0) { $0 + $1.sentences.count }
        let wordCount = paragraphs.reduce(0) { acc, p in
            acc + p.sentences.reduce(0) { $0 + LocalDictionaryEngine.tokenizeWords($1.text).count }
        }
        let article = ReadArticle(
            id: "local_\(UUID().uuidString.prefix(12))",
            title: title,
            titleZh: titleZh,
            sourcePlatform: sourcePlatform,
            sourceAuthor: cleanAuthor,
            sourceUrl: sourceUrl,
            publishedAt: publishedAt,
            submittedBy: submittedBy.isEmpty ? "reader" : submittedBy,
            summary: summary,
            cefrLevel: cleanCefr,
            tags: tags,
            paragraphs: paragraphs,
            wordCount: wordCount,
            sentenceCount: sentCount
        )
        articles.insert(article, at: 0)
        saveArticlesToDisk()
        AppDiagnostics.logger.log(
            .info,
            module: "library",
            event: "import_succeeded",
            traceId: trace,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                "mode": .string("offline"),
                "platform": .string(platform),
                "para_count": .integer(Int64(paragraphs.count)),
                "sentence_count": .integer(Int64(sentCount)),
                "word_count": .integer(Int64(wordCount)),
                "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
            ]
        )
        return article
    }

    public func deleteArticle(id: String) async {
        let trace = AppDiagnostics.newTraceId()
        let ref = AppDiagnostics.shortRef(id)
        let ctx = captureBoundSession()
        let targetOrigin = ctx?.origin ?? currentServerOrigin ?? activeLoadedOrigin
        if AudioTrackPlayer.shared.isPlayingArticle(id) {
            AudioTrackPlayer.shared.stop()
        }
        if !id.hasPrefix("local_"), let targetOrigin, !targetOrigin.isEmpty {
            pendingArticleDeletes.insert(id, for: targetOrigin)
            savePendingArticleDeletes()
        }
        AudioDiskCache.shared.removeArticleVersions(id, origin: targetOrigin)
        if id.hasPrefix("local_demo_"), preferences.dismissedStarterArticleIds.insert(id).inserted {
            savePreferences()
        }
        articles.removeAll { $0.id == id }
        persistActiveLibraryState()
        AppDiagnostics.logger.log(
            .info,
            module: "library",
            event: "article_deleted",
            traceId: trace,
            fields: ["article_ref": .string(ref), "remote": .bool(!id.hasPrefix("local_") && ctx != nil)]
        )
        if !id.hasPrefix("local_"), let ctx {
            if await sendArticleDeletion(id, session: ctx, trace: trace) {
                if isBoundSessionCurrent(ctx) {
                    pendingArticleDeletes.subtract([id], for: ctx.origin)
                    savePendingArticleDeletes()
                }
            } else if isBoundSessionCurrent(ctx) {
                syncStatusMessage = "文章已从本机移除，待下次同步删除云端副本"
            }
        }
    }

    private func savePendingArticleDeletes() {
        writeJSON(pendingArticleDeletes, to: articleDeletesURL, target: "pending_articles")
    }

    private func sendArticleDeletion(_ id: String, session: BoundServerSession, trace: String) async -> Bool {
        do {
            try await AnyReadAPIClient.shared.deleteArticle(id: id, baseURL: session.baseURL, token: session.token, traceId: trace)
            return true
        } catch AnyReadAPIError.httpError(404, _) {
            return true
        } catch {
            AppDiagnostics.logger.log(
                .warning, module: "sync", event: "article_delete_failed", traceId: trace,
                fields: AppDiagnostics.errorFields(error, extra: ["article_ref": .string(AppDiagnostics.shortRef(id))])
            )
            return false
        }
    }

    public func toggleStar(articleId: String, traceId: String? = nil) async {
        guard let idx = articles.firstIndex(where: { $0.id == articleId }) else { return }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let ref = AppDiagnostics.shortRef(articleId)
        articles[idx].isStarred.toggle()
        let starred = articles[idx].isStarred
        let prog = articles[idx].readProgress
        let lastP = articles[idx].lastParagraphIndex
        saveArticlesToDisk()
        AppDiagnostics.logger.log(
            .debug,
            module: "library",
            event: "article_starred_toggled",
            traceId: trace,
            fields: ["article_ref": .string(ref), "starred": .bool(starred)]
        )
        if !articleId.hasPrefix("local_"), let ctx = captureBoundSession() {
            do {
                try await AnyReadAPIClient.shared.updateProgress(
                    articleId: articleId,
                    progress: prog,
                    lastParagraphIndex: lastP,
                    isStarred: starred,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
            } catch {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "sync",
                    event: "progress_push_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: ["article_ref": .string(ref)])
                )
            }
        }
    }

    public nonisolated static func computeUpdatedReadProgress(
        current: Double,
        incoming: Double,
        allowDecrease: Bool
    ) -> Double {
        let clamped = incoming.isFinite ? min(1.0, max(0.0, incoming)) : 0.0
        if allowDecrease {
            return clamped
        }
        let safeCurrent = current.isFinite ? min(1.0, max(0.0, current)) : 0.0
        return max(safeCurrent, clamped)
    }

    public func updateReadProgress(
        articleId: String,
        progress: Double,
        lastParagraphIndex: Int,
        allowDecrease: Bool = false,
        traceId: String? = nil
    ) {
        guard let idx = articles.firstIndex(where: { $0.id == articleId }) else { return }
        let nextProgress = Self.computeUpdatedReadProgress(
            current: articles[idx].readProgress,
            incoming: progress,
            allowDecrease: allowDecrease
        )
        articles[idx].readProgress = nextProgress
        let nextLastPara = max(0, lastParagraphIndex)
        articles[idx].lastParagraphIndex = nextLastPara
        saveArticlesToDisk()
        if !articleId.hasPrefix("local_"), let ctx = captureBoundSession() {
            let p = nextProgress
            let lp = nextLastPara
            let trace = traceId ?? AppDiagnostics.newTraceId()
            let ref = AppDiagnostics.shortRef(articleId)
            Task {
                guard self.isBoundSessionCurrent(ctx) else { return }
                do {
                    try await AnyReadAPIClient.shared.updateProgress(
                        articleId: articleId,
                        progress: p,
                        lastParagraphIndex: lp,
                        baseURL: ctx.baseURL,
                        token: ctx.token,
                        traceId: trace
                    )
                } catch {
                    AppDiagnostics.logger.log(
                        .warning,
                        module: "sync",
                        event: "progress_push_failed",
                        traceId: trace,
                        fields: AppDiagnostics.errorFields(error, extra: [
                            "article_ref": .string(ref),
                            "progress_pct": .integer(Int64((p * 100).rounded())),
                        ])
                    )
                }
            }
        }
    }

    // MARK: - Annotations Cache (Shared across devices)

    public func cachedAnnotation(
        articleId: String,
        scope: LookupScope,
        rangeKey: String,
        kind: String,
        engineId: String? = nil
    ) -> ReadAnnotation? {
        guard let article = articles.first(where: { $0.id == articleId }) else { return nil }
        return article.annotations.first { ann in
            ann.scopeType == scope.rawValue &&
            ann.rangeKey == rangeKey &&
            ann.kind == kind &&
            (engineId == nil || ann.engineId == engineId)
        }
    }

    public func saveAnnotation(
        articleId: String,
        scope: LookupScope,
        rangeKey: String,
        kind: String,
        engineId: String,
        sourceText: String,
        resultText: String,
        traceId: String? = nil
    ) {
        guard let idx = articles.firstIndex(where: { $0.id == articleId }) else { return }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let ref = AppDiagnostics.shortRef(articleId)
        let localAnn = ReadAnnotation(
            articleId: articleId,
            scopeType: scope.rawValue,
            rangeKey: rangeKey,
            kind: kind,
            engineId: engineId,
            sourceText: sourceText,
            resultText: resultText
        )
        articles[idx].annotations.removeAll {
            $0.scopeType == scope.rawValue && $0.rangeKey == rangeKey && $0.kind == kind && $0.engineId == engineId
        }
        articles[idx].annotations.insert(localAnn, at: 0)
        saveArticlesToDisk()

        if !articleId.hasPrefix("local_"), let ctx = captureBoundSession() {
            let safeEngine = AppDiagnostics.safeLabel(engineId)
            Task {
                guard self.isBoundSessionCurrent(ctx) else { return }
                do {
                    _ = try await AnyReadAPIClient.shared.saveAnnotation(
                        articleId: articleId,
                        scopeType: scope.rawValue,
                        rangeKey: rangeKey,
                        kind: kind,
                        engineId: engineId,
                        sourceText: sourceText,
                        resultText: resultText,
                        baseURL: ctx.baseURL,
                        token: ctx.token,
                        traceId: trace
                    )
                } catch {
                    AppDiagnostics.logger.log(
                        .warning,
                        module: "sync",
                        event: "annotation_push_failed",
                        traceId: trace,
                        fields: AppDiagnostics.errorFields(error, extra: [
                            "article_ref": .string(ref),
                            "kind": .string(AppDiagnostics.safeLabel(kind)),
                            "scope": .string(scope.rawValue),
                            "engine": .string(safeEngine),
                        ])
                    )
                }
            }
        }
    }

    // MARK: - Vocabulary Book, Multi-Article Encounters & FSRS Sync

    public static func mergeVocabPair(local: VocabItem, remote: VocabItem) -> VocabItem {
        let localStamp = max(local.lastReviewedAt ?? 0, local.updatedAt)
        let remoteStamp = max(remote.lastReviewedAt ?? 0, remote.updatedAt)
        var winner = (localStamp >= remoteStamp) ? local : remote
        let other = (localStamp >= remoteStamp) ? remote : local

        let localReview = local.lastReviewedAt ?? 0
        let remoteReview = remote.lastReviewedAt ?? 0
        let review: VocabItem
        if localReview != remoteReview {
            review = localReview > remoteReview ? local : remote
        } else if local.reps != remote.reps {
            review = local.reps > remote.reps ? local : remote
        } else {
            review = winner
        }

        // Always keep server's canonical UUID when remote exists, while uniting cross-article encounters & notes
        let mergedEncounters = VocabItem.deduplicateEncounters(remote.encounters + local.encounters)
        if winner.phonetic.isEmpty && !other.phonetic.isEmpty { winner.phonetic = other.phonetic }
        if winner.meaning.isEmpty && !other.meaning.isEmpty { winner.meaning = other.meaning }
        if winner.aiNote.isEmpty && !other.aiNote.isEmpty { winner.aiNote = other.aiNote }
        winner.encounters = mergedEncounters
        if winner.contextSentence.isEmpty, let first = mergedEncounters.first {
            winner.contextSentence = first.sentence
            if winner.sourceArticleId == nil { winner.sourceArticleId = first.articleId }
            if winner.sourceTitle.isEmpty { winner.sourceTitle = first.articleTitle }
            if winner.sourcePlatform.isEmpty { winner.sourcePlatform = first.sourcePlatform }
            if winner.sourceAuthor.isEmpty { winner.sourceAuthor = first.sourceAuthor }
        }
        return VocabItem(
            id: remote.id,
            term: winner.term,
            itemType: winner.itemType,
            phonetic: winner.phonetic,
            meaning: winner.meaning,
            aiNote: winner.aiNote,
            status: review.status,
            contextSentence: winner.contextSentence,
            sourceArticleId: winner.sourceArticleId,
            sourceTitle: winner.sourceTitle,
            sourcePlatform: winner.sourcePlatform,
            sourceAuthor: winner.sourceAuthor,
            encounters: winner.encounters,
            reviewCount: review.reviewCount,
            fsrsState: review.fsrsState,
            stability: review.stability,
            difficulty: review.difficulty,
            reps: review.reps,
            lapses: review.lapses,
            dueAt: review.dueAt,
            lastReviewedAt: review.lastReviewedAt,
            scheduledDays: review.scheduledDays,
            createdAt: min(local.createdAt > 0 ? local.createdAt : remote.createdAt, remote.createdAt > 0 ? remote.createdAt : local.createdAt),
            updatedAt: max(local.updatedAt, remote.updatedAt)
        )
    }

    private static func mergeVocabLists(
        localItems: [VocabItem],
        remoteItems: [VocabItem],
        pendingUpserts: Set<String>,
        pendingDeletes: Set<String>
    ) -> [VocabItem] {
        let localByNorm = Dictionary(localItems.map { ($0.normalizedTerm, $0) }, uniquingKeysWith: { a, _ in a })
        var merged: [VocabItem] = []
        var seenNorm: Set<String> = []

        for remote in remoteItems {
            if pendingDeletes.contains(remote.id) { continue }
            seenNorm.insert(remote.normalizedTerm)
            if let local = localByNorm[remote.normalizedTerm] {
                merged.append(mergeVocabPair(local: local, remote: remote))
            } else {
                merged.append(remote)
            }
        }
        for local in localItems where !seenNorm.contains(local.normalizedTerm) {
            if pendingUpserts.contains(local.normalizedTerm) && !pendingDeletes.contains(local.id) {
                merged.append(local)
            }
        }
        return merged.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func saveVocabItem(_ item: VocabItem, traceId: String? = nil) {
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let nowMs = FSRSEngine.currentEpochMS()
        let isUpdate: Bool
        let targetToPush: VocabItem

        if let idx = vocabItems.firstIndex(where: { $0.normalizedTerm == item.normalizedTerm }) {
            isUpdate = true
            var updated = vocabItems[idx]
            if !item.phonetic.isEmpty { updated.phonetic = item.phonetic }
            if !item.meaning.isEmpty { updated.meaning = item.meaning }
            if !item.aiNote.isEmpty { updated.aiNote = item.aiNote }
            for enc in item.encounters {
                updated.addOrMergeEncounter(enc)
            }
            if updated.contextSentence.isEmpty && !item.contextSentence.isEmpty {
                updated.contextSentence = item.contextSentence
            }
            updated.updatedAt = nowMs
            vocabItems[idx] = updated
            targetToPush = updated
        } else {
            isUpdate = false
            var fresh = item
            fresh.updatedAt = nowMs
            vocabItems.insert(fresh, at: 0)
            targetToPush = fresh
        }

        let bucketKey = activeSyncBucketKey
        pendingVocabSync.updateBucket(for: bucketKey) { $0.pendingUpsertTerms.insert(targetToPush.normalizedTerm) }
        saveVocabToDisk()
        savePendingVocabSync()

        AppDiagnostics.logger.log(
            .info,
            module: "vocab",
            event: isUpdate ? "updated" : "saved",
            traceId: trace,
            fields: [
                "item_ref": .string(AppDiagnostics.shortRef(targetToPush.id)),
                "item_type": .string(AppDiagnostics.safeLabel(targetToPush.itemType)),
                "has_ai_note": .bool(!targetToPush.aiNote.isEmpty),
                "encounter_count": .integer(Int64(targetToPush.encounters.count)),
                "total_vocab": .integer(Int64(vocabItems.count)),
            ]
        )

        pushVocabUpsertAsync(targetToPush, traceId: trace, actionLabel: "upsert")
    }

    @discardableResult
    public func appendVocabEncounter(vocabId: String, encounter: VocabEncounter, traceId: String? = nil) -> Bool {
        guard let idx = vocabItems.firstIndex(where: { $0.id == vocabId }) else { return false }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        var updated = vocabItems[idx]
        let addedNew = updated.addOrMergeEncounter(encounter)
        updated.updatedAt = FSRSEngine.currentEpochMS()
        vocabItems[idx] = updated

        let bucketKey = activeSyncBucketKey
        pendingVocabSync.updateBucket(for: bucketKey) { $0.pendingUpsertTerms.insert(updated.normalizedTerm) }
        saveVocabToDisk()
        savePendingVocabSync()

        AppDiagnostics.logger.log(
            .info,
            module: "vocab",
            event: "encounter_added",
            traceId: trace,
            fields: [
                "item_ref": .string(AppDiagnostics.shortRef(updated.id)),
                "article_ref": .string(AppDiagnostics.shortRef(encounter.articleId ?? "")),
                "encounter_count": .integer(Int64(updated.encounters.count)),
                "added_new": .bool(addedNew),
            ]
        )

        pushVocabUpsertAsync(updated, traceId: trace, actionLabel: "encounter")
        return addedNew
    }

    @discardableResult
    public func rateVocabFSRS(id: String, rating: FSRSRating, traceId: String? = nil) -> (VocabItem, FSRSScheduleOutcome)? {
        guard let idx = vocabItems.firstIndex(where: { $0.id == id }) else { return nil }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let prev = vocabItems[idx]
        let nowMs = FSRSEngine.currentEpochMS()
        let (updated, outcome) = FSRSEngine.apply(rating: rating, to: prev, at: nowMs)
        vocabItems[idx] = updated

        recordTodayReviewCheckIn()
        let bucketKey = activeSyncBucketKey
        pendingVocabSync.updateBucket(for: bucketKey) { $0.pendingUpsertTerms.insert(updated.normalizedTerm) }
        saveVocabToDisk()
        savePendingVocabSync()

        AppDiagnostics.logger.log(
            .info,
            module: "vocab",
            event: "fsrs_rated",
            traceId: trace,
            fields: [
                "item_ref": .string(AppDiagnostics.shortRef(id)),
                "rating": .string(rating.code),
                "prev_state": .string(prev.fsrsState.rawValue),
                "next_state": .string(outcome.state.rawValue),
                "next_status": .string(outcome.derivedStatus.rawValue),
                "interval_days": .number(outcome.scheduledDays),
                "stability_x100": .integer(Int64((outcome.stability * 100.0).rounded())),
                "reps": .integer(Int64(outcome.reps)),
                "lapses": .integer(Int64(outcome.lapses)),
            ]
        )

        pushVocabPatchOrUpsertAsync(updated, traceId: trace, actionLabel: "fsrs_rate")
        return (updated, outcome)
    }

    public func updateVocabStatus(id: String, status: VocabStatus, traceId: String? = nil) {
        guard let idx = vocabItems.firstIndex(where: { $0.id == id }) else { return }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let nowMs = FSRSEngine.currentEpochMS()
        var updated = vocabItems[idx]
        updated.status = status
        updated.reviewCount += 1
        updated.updatedAt = nowMs

        switch status {
        case .new:
            updated.fsrsState = .new
            updated.stability = 0
            updated.difficulty = 0
            updated.reps = 0
            updated.scheduledDays = 0
            updated.dueAt = nowMs
        case .learning:
            updated.fsrsState = .learning
            updated.stability = max(1.0, min(14.0, updated.stability > 0 ? updated.stability : 1.5))
            updated.difficulty = updated.difficulty > 0 ? updated.difficulty : 5.6
            updated.reps = max(1, updated.reps)
            updated.scheduledDays = 1.0
            updated.lastReviewedAt = nowMs
            updated.dueAt = nowMs + 86_400_000
        case .mastered:
            updated.fsrsState = .review
            updated.stability = max(30.0, updated.stability)
            updated.difficulty = updated.difficulty > 0 ? min(updated.difficulty, 4.5) : 4.2
            updated.reps = max(3, updated.reps)
            updated.scheduledDays = max(30.0, updated.scheduledDays)
            updated.lastReviewedAt = nowMs
            updated.dueAt = nowMs + Int64(updated.scheduledDays * 86_400_000.0)
        }

        vocabItems[idx] = updated
        let bucketKey = activeSyncBucketKey
        pendingVocabSync.updateBucket(for: bucketKey) { $0.pendingUpsertTerms.insert(updated.normalizedTerm) }
        saveVocabToDisk()
        savePendingVocabSync()

        AppDiagnostics.logger.log(
            .debug,
            module: "vocab",
            event: "status_updated",
            traceId: trace,
            fields: [
                "item_ref": .string(AppDiagnostics.shortRef(id)),
                "status": .string(status.rawValue),
                "fsrs_state": .string(updated.fsrsState.rawValue),
                "review_count": .integer(Int64(updated.reviewCount)),
            ]
        )

        pushVocabPatchOrUpsertAsync(updated, traceId: trace, actionLabel: "status")
    }

    public func deleteVocab(id: String, traceId: String? = nil) {
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let ctx = captureBoundSession()
        let bucketKey = ctx?.origin ?? currentServerOrigin ?? ServerOriginGuard.localUnboundBucketKey
        let existingNorm = vocabItems.first(where: { $0.id == id })?.normalizedTerm
        vocabItems.removeAll { $0.id == id }
        pendingVocabSync.updateBucket(for: bucketKey) { bucket in
            if let existingNorm {
                bucket.pendingUpsertTerms.remove(existingNorm)
            }
            if bucketKey != ServerOriginGuard.localUnboundBucketKey {
                bucket.pendingDeleteIds.insert(id)
            }
        }
        saveVocabToDisk()
        savePendingVocabSync()

        AppDiagnostics.logger.log(
            .info,
            module: "vocab",
            event: "deleted",
            traceId: trace,
            fields: [
                "item_ref": .string(AppDiagnostics.shortRef(id)),
                "total_vocab": .integer(Int64(vocabItems.count)),
            ]
        )
        if let ctx {
            Task {
                guard self.isBoundSessionCurrent(ctx) else { return }
                do {
                    try await AnyReadAPIClient.shared.deleteVocab(id: id, baseURL: ctx.baseURL, token: ctx.token, traceId: trace)
                    if self.isBoundSessionCurrent(ctx) {
                        self.pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingDeleteIds.remove(id) }
                        self.savePendingVocabSync()
                    }
                } catch {
                    if case AnyReadAPIError.httpError(404, _) = error {
                        if self.isBoundSessionCurrent(ctx) {
                            self.pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingDeleteIds.remove(id) }
                            self.savePendingVocabSync()
                        }
                    } else {
                        AppDiagnostics.logger.log(
                            .warning,
                            module: "sync",
                            event: "vocab_push_failed",
                            traceId: trace,
                            fields: AppDiagnostics.errorFields(error, extra: ["action": .string("delete")])
                        )
                    }
                }
            }
        }
    }

    private func pushVocabUpsertAsync(_ snapshot: VocabItem, traceId: String, actionLabel: String) {
        guard let ctx = captureBoundSession() else { return }
        let pushStamp = snapshot.updatedAt
        Task {
            guard self.isBoundSessionCurrent(ctx) else { return }
            do {
                let synced = try await AnyReadAPIClient.shared.upsertVocab(snapshot, baseURL: ctx.baseURL, token: ctx.token, traceId: traceId)
                guard self.isBoundSessionCurrent(ctx) else { return }
                if let idx = self.vocabItems.firstIndex(where: { $0.normalizedTerm == synced.normalizedTerm }) {
                    if self.vocabItems[idx].updatedAt <= pushStamp {
                        self.vocabItems[idx] = Self.mergeVocabPair(local: self.vocabItems[idx], remote: synced)
                        self.pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingUpsertTerms.remove(synced.normalizedTerm) }
                        self.saveVocabToDisk()
                        self.savePendingVocabSync()
                    }
                }
            } catch {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "sync",
                    event: "vocab_push_failed",
                    traceId: traceId,
                    fields: AppDiagnostics.errorFields(error, extra: ["action": .string(actionLabel)])
                )
            }
        }
    }

    private func pushVocabPatchOrUpsertAsync(_ snapshot: VocabItem, traceId: String, actionLabel: String) {
        guard let ctx = captureBoundSession() else { return }
        let pushStamp = snapshot.updatedAt
        Task {
            guard self.isBoundSessionCurrent(ctx) else { return }
            do {
                let synced: VocabItem
                do {
                    synced = try await AnyReadAPIClient.shared.updateVocabReviewAndState(snapshot, baseURL: ctx.baseURL, token: ctx.token, traceId: traceId)
                } catch AnyReadAPIError.httpError(404, _) {
                    guard self.isBoundSessionCurrent(ctx) else { return }
                    synced = try await AnyReadAPIClient.shared.upsertVocab(snapshot, baseURL: ctx.baseURL, token: ctx.token, traceId: traceId)
                }
                guard self.isBoundSessionCurrent(ctx) else { return }
                if let idx = self.vocabItems.firstIndex(where: { $0.normalizedTerm == synced.normalizedTerm }) {
                    if self.vocabItems[idx].updatedAt <= pushStamp {
                        self.vocabItems[idx] = Self.mergeVocabPair(local: self.vocabItems[idx], remote: synced)
                        self.pendingVocabSync.updateBucket(for: ctx.origin) { $0.pendingUpsertTerms.remove(synced.normalizedTerm) }
                        self.saveVocabToDisk()
                        self.savePendingVocabSync()
                    }
                }
            } catch {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "sync",
                    event: "vocab_push_failed",
                    traceId: traceId,
                    fields: AppDiagnostics.errorFields(error, extra: ["action": .string(actionLabel)])
                )
            }
        }
    }

    // MARK: - Provider & Preferences Persistence

    public func savePreferences() {
        writeJSON(preferences, to: prefsURL, target: "preferences")
    }

    public func saveTranslationProviders() {
        writeJSON(translationProviders, to: translatorsURL, target: "translators")
    }

    public func saveLLMProviders() {
        writeJSON(llmProviders, to: llmProvidersURL, target: "llm_providers")
    }

    public func saveSpeechAudioConfig() {
        writeJSON(speechAudioConfig, to: speechAudioURL, target: "speech_audio")
    }

    public func refreshServerSpeechCapabilities(traceId: String? = nil) async {
        guard let ctx = captureBoundSession() else {
            serverSpeechCapabilities = nil
            return
        }
        do {
            let caps = try await AnyReadAPIClient.shared.fetchSpeechConfig(
                baseURL: ctx.baseURL,
                token: ctx.token,
                traceId: traceId
            )
            guard isBoundSessionCurrent(ctx) else { return }
            serverSpeechCapabilities = caps
        } catch {
            // Older server or transient network error — keep silent on read probe
        }
    }

    @discardableResult
    public func syncSpeechConfigToServer(
        clearGroqKey: Bool = false,
        clearDeepgramKey: Bool = false,
        authorizeCurrentOrigin: Bool = false,
        traceId: String? = nil
    ) async -> Bool {
        guard let ctx = captureBoundSession() else { return false }
        if authorizeCurrentOrigin {
            if speechAudioConfig.setCloudSyncAuthorized(true, forOrigin: ctx.origin) {
                saveSpeechAudioConfig()
            }
        }
        guard speechAudioConfig.isCloudSyncAuthorized(forOrigin: ctx.origin) else {
            return false
        }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let groqKey = clearGroqKey ? nil : KeychainStore.load(account: SpeechAudioConfig.groqKeychainAccount)
        let dgKey = clearDeepgramKey ? nil : KeychainStore.load(account: SpeechAudioConfig.deepgramKeychainAccount)

        do {
            let caps = try await AnyReadAPIClient.shared.updateSpeechConfig(
                groqEnabled: speechAudioConfig.groqEnabled,
                groqKey: groqKey,
                groqModel: speechAudioConfig.groqModel,
                clearGroqKey: clearGroqKey,
                deepgramEnabled: speechAudioConfig.deepgramEnabled,
                deepgramKey: dgKey,
                defaultVoiceId: SpeechAudioConfig.sanitizedVoiceId(speechAudioConfig.deepgramVoiceId),
                clearDeepgramKey: clearDeepgramKey,
                alignmentPriority: speechAudioConfig.alignmentPriority.rawValue,
                baseURL: ctx.baseURL,
                token: ctx.token,
                traceId: trace
            )
            guard isBoundSessionCurrent(ctx) else { return false }
            serverSpeechCapabilities = caps
            AppDiagnostics.logger.log(
                .info,
                module: "settings",
                event: "speech_cloud_synced",
                traceId: trace,
                fields: [
                    "groq_ready": .bool(caps.groqConfigured),
                    "deepgram_ready": .bool(caps.deepgramConfigured),
                    "asr_ready": .bool(caps.asrReady),
                    "tts_ready": .bool(caps.ttsReady),
                    "ffmpeg_ready": .bool(caps.ffmpegAvailable),
                ]
            )
            return true
        } catch {
            AppDiagnostics.logger.log(
                .warning,
                module: "settings",
                event: "speech_cloud_sync_failed",
                traceId: trace,
                fields: AppDiagnostics.errorFields(error)
            )
            return false
        }
    }

    // MARK: - Article Audio Track & Forced-Alignment Persistence + Cloud Sync

    public func applyProducedAudioTrack(
        articleId: String,
        localAudioFileURL: URL,
        preferredExt: String = "m4a",
        audioSource: ArticleAudioSource,
        alignment: TranscriptAlignmentResult,
        traceId: String? = nil
    ) async throws -> ReadArticle {
        let trace = traceId ?? AppDiagnostics.newTraceId()
        guard let idx = articles.firstIndex(where: { $0.id == articleId }) else {
            throw AnyReadAPIError.httpError(404, "文章不存在")
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var produced = articles[idx]
        produced.audioRevision = -nowMs
        let cacheOrigin = currentServerOrigin ?? activeLoadedOrigin
        let protected = AudioTrackPlayer.shared.activeCacheKey.map { Set([$0]) } ?? []
        let cachedURL = try AudioDiskCache.shared.storeLocalAudioFile(
            from: localAudioFileURL, articleId: produced.audioCacheKey, origin: cacheOrigin, preferredExt: preferredExt,
            protectedArticleIds: protected, traceId: trace
        )
        articles[idx].audioRevision = produced.audioRevision
        articles[idx].paragraphs = alignment.paragraphs
        articles[idx].durationSec = alignment.durationSec
        articles[idx].audioSource = audioSource.rawValue
        if articles[idx].audioUrl.isEmpty && !articleId.hasPrefix("local_") {
            articles[idx].audioUrl = "/v1/articles/\(articleId)/audio"
        }
        articles[idx].updatedAt = nowMs
        var current = articles[idx]
        persistActiveLibraryState()

        if !articleId.hasPrefix("local_"), let ctx = captureBoundSession() {
            let mimeType = (preferredExt.lowercased() == "mp3") ? "audio/mpeg" : "audio/mp4"
            do {
                let summaryAfterAudio = try await AnyReadAPIClient.shared.uploadArticleAudio(
                    articleId: articleId,
                    fileURL: cachedURL,
                    mimeType: mimeType,
                    audioSource: audioSource,
                    durationSec: alignment.durationSec,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
                let detailAfterTimestamps = try await AnyReadAPIClient.shared.patchArticleTimestamps(
                    articleId: articleId,
                    timestamps: alignment.timestamps,
                    durationSec: alignment.durationSec,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
                if isBoundSessionCurrent(ctx), let liveIdx = articles.firstIndex(where: { $0.id == articleId }) {
                    var synced = detailAfterTimestamps
                    if synced.audioUrl.isEmpty { synced.audioUrl = summaryAfterAudio.audioUrl }
                    if synced.audioSource.isEmpty { synced.audioSource = summaryAfterAudio.audioSource }
                    if synced.audioRevision == summaryAfterAudio.audioRevision {
                        _ = try AudioDiskCache.shared.storeLocalAudioFile(
                            from: cachedURL,
                            articleId: synced.audioCacheKey,
                            origin: ctx.origin,
                            preferredExt: preferredExt,
                            protectedArticleIds: protected
                        )
                    }
                    articles[liveIdx] = synced
                    current = synced
                    persistActiveLibraryState()
                }
            } catch {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "sync",
                    event: "audio_push_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "article_ref": .string(AppDiagnostics.shortRef(articleId)),
                        "audio_source": .string(AppDiagnostics.safeLabel(audioSource.rawValue)),
                    ])
                )
            }
        }
        return current
    }

    public func updateAlignedTimestampsOnly(
        articleId: String,
        alignment: TranscriptAlignmentResult,
        traceId: String? = nil
    ) async -> ReadArticle? {
        guard let idx = articles.firstIndex(where: { $0.id == articleId }) else { return nil }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        articles[idx].paragraphs = alignment.paragraphs
        articles[idx].durationSec = alignment.durationSec
        articles[idx].updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        var current = articles[idx]
        saveArticlesToDisk()

        if !articleId.hasPrefix("local_"), let ctx = captureBoundSession() {
            do {
                let synced = try await AnyReadAPIClient.shared.patchArticleTimestamps(
                    articleId: articleId,
                    timestamps: alignment.timestamps,
                    durationSec: alignment.durationSec,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
                if isBoundSessionCurrent(ctx), let liveIdx = articles.firstIndex(where: { $0.id == articleId }) {
                    articles[liveIdx] = synced
                    current = synced
                    saveArticlesToDisk()
                }
            } catch {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "sync",
                    event: "timestamps_push_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "article_ref": .string(AppDiagnostics.shortRef(articleId)),
                    ])
                )
            }
        }
        return current
    }

    public func removeArticleAudioTrack(articleId: String, traceId: String? = nil) async -> ReadArticle? {
        let trace = traceId ?? AppDiagnostics.newTraceId()
        if AudioTrackPlayer.shared.isPlayingArticle(articleId) {
            AudioTrackPlayer.shared.stop()
        }
        AudioDiskCache.shared.removeArticleVersions(articleId, origin: currentServerOrigin ?? activeLoadedOrigin)

        guard let idx = articles.firstIndex(where: { $0.id == articleId }) else { return nil }
        let clearedParagraphs: [ArticleParagraph] = articles[idx].paragraphs.map { para in
            ArticleParagraph(
                id: para.id,
                index: para.index,
                zh: para.zh,
                sentences: para.sentences.map { sent in
                    ArticleSentence(
                        id: sent.id,
                        index: sent.index,
                        text: sent.text,
                        zh: sent.zh,
                        startMs: nil,
                        endMs: nil,
                        phrases: sent.phrases
                    )
                }
            )
        }
        articles[idx].audioUrl = ""
        articles[idx].audioSource = ""
        articles[idx].durationSec = nil
        articles[idx].paragraphs = clearedParagraphs
        articles[idx].updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        var current = articles[idx]
        saveArticlesToDisk()

        AppDiagnostics.logger.log(
            .info,
            module: "speech",
            event: "track_deleted",
            traceId: trace,
            fields: ["article_ref": .string(AppDiagnostics.shortRef(articleId))]
        )

        if !articleId.hasPrefix("local_"), let ctx = captureBoundSession() {
            do {
                _ = try await AnyReadAPIClient.shared.deleteArticleAudio(
                    articleId: articleId,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
                let synced = try await AnyReadAPIClient.shared.clearArticleTimestamps(
                    articleId: articleId,
                    paragraphs: clearedParagraphs,
                    baseURL: ctx.baseURL,
                    token: ctx.token,
                    traceId: trace
                )
                if isBoundSessionCurrent(ctx), let liveIdx = articles.firstIndex(where: { $0.id == articleId }) {
                    articles[liveIdx] = synced
                    current = synced
                    saveArticlesToDisk()
                }
            } catch {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "sync",
                    event: "audio_delete_push_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "article_ref": .string(AppDiagnostics.shortRef(articleId)),
                    ])
                )
            }
        }
        return current
    }

    public func addLLMProvider(_ config: LLMProviderConfig) {
        llmProviders.append(config)
        saveLLMProviders()
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "llm_provider_added",
            fields: [
                "preset": .string(AppDiagnostics.safeLabel(config.presetId)),
                "protocol": .string(config.protocolKind.rawValue),
                "provider_count": .integer(Int64(llmProviders.count)),
            ]
        )
    }

    public func removeLLMProvider(id: String) {
        let removedPreset = llmProviders.first(where: { $0.id == id })?.presetId ?? "unknown"
        llmProviders.removeAll { $0.id == id }
        KeychainStore.delete(account: "llm_key_\(id)")
        if preferences.activeLLMProviderId == id {
            preferences.activeLLMProviderId = llmProviders.first?.id ?? ""
            savePreferences()
        }
        saveLLMProviders()
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "llm_provider_removed",
            fields: [
                "preset": .string(AppDiagnostics.safeLabel(removedPreset)),
                "provider_count": .integer(Int64(llmProviders.count)),
            ]
        )
    }

    private func loadFromDisk() {
        isLoadingFromDisk = true
        defer { isLoadingFromDisk = false }

        if let p: ReaderPreferences = readJSON(prefsURL, target: "preferences") { self.preferences = p }
        let configuredOrigin = currentServerOrigin
        var prefsDirty = false

        // Seamless one-time migration from pre-v0.5.5 global Keychain slot into origin-bound Keychain slot
        if let legacyToken = KeychainStore.load(account: ServerOriginGuard.legacyKeychainAccount), !legacyToken.isEmpty {
            let rawHint = preferences.serverTokenOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
            let migrationOrigin = ServerOriginGuard.canonicalOrigin(for: rawHint) ?? configuredOrigin
            if let migrationOrigin, !migrationOrigin.isEmpty {
                KeychainStore.save(legacyToken, account: ServerOriginGuard.keychainAccount(forOrigin: migrationOrigin))
                AnyReadAPIClient.shared.bindToken(legacyToken, toOrigin: migrationOrigin)
                preferences.serverTokenOrigin = migrationOrigin
                if !preferences.loggedInUsername.isEmpty, preferences.loggedInUsernamesByOrigin[migrationOrigin] == nil {
                    preferences.loggedInUsernamesByOrigin[migrationOrigin] = preferences.loggedInUsername
                }
                didMigrateLegacyEndpoint = true
                prefsDirty = true
            }
            KeychainStore.delete(account: ServerOriginGuard.legacyKeychainAccount)
        }

        if let configuredOrigin {
            let scopedTok = KeychainStore.load(account: ServerOriginGuard.keychainAccount(forOrigin: configuredOrigin)) ?? ""
            if !scopedTok.isEmpty {
                // Bind synchronously before init() returns so cold-start API calls are race-free under fail-closed validation.
                AnyReadAPIClient.shared.bindToken(scopedTok, toOrigin: configuredOrigin)
                if let knownUser = preferences.loggedInUsernamesByOrigin[configuredOrigin], !knownUser.isEmpty {
                    if preferences.loggedInUsername != knownUser {
                        preferences.loggedInUsername = knownUser
                        prefsDirty = true
                    }
                } else if !preferences.loggedInUsername.isEmpty && (preferences.serverTokenOrigin.isEmpty || preferences.serverTokenOrigin == configuredOrigin) {
                    preferences.loggedInUsernamesByOrigin[configuredOrigin] = preferences.loggedInUsername
                    preferences.serverTokenOrigin = configuredOrigin
                    prefsDirty = true
                }
            } else if !preferences.loggedInUsername.isEmpty {
                preferences.loggedInUsername = ""
                prefsDirty = true
            }
        } else if !preferences.loggedInUsername.isEmpty {
            preferences.loggedInUsername = ""
            prefsDirty = true
        }
        if prefsDirty {
            writeJSON(preferences, to: prefsURL, target: "preferences")
        }

        if let t: [TranslationProviderConfig] = readJSON(translatorsURL, target: "translators"), !t.isEmpty {
            // Merge any newly introduced enum kinds
            var existing = t
            for def in TranslationProviderConfig.defaults() where !existing.contains(where: { $0.kind == def.kind }) {
                existing.append(def)
            }
            self.translationProviders = existing
        }
        if let l: [LLMProviderConfig] = readJSON(llmProvidersURL, target: "llm_providers"), !l.isEmpty { self.llmProviders = l }
        if let s: SpeechAudioConfig = readJSON(speechAudioURL, target: "speech_audio") { self.speechAudioConfig = s }

        let legacyMigrationOrigin: String = {
            if let canonHint = ServerOriginGuard.canonicalOrigin(for: preferences.serverTokenOrigin) {
                return canonHint
            }
            return configuredOrigin ?? ServerOriginGuard.localUnboundBucketKey
        }()

        pendingArticleDeletes = readJSON(articleDeletesURL, target: "pending_articles") ?? ScopedPendingArticleDeletes()
        if pendingArticleDeletes.assignLegacyIfNeeded(to: legacyMigrationOrigin) {
            savePendingArticleDeletes()
        }

        if let pending: ScopedPendingVocabSyncLedger = readJSON(pendingVocabURL, target: "pending_vocab") {
            self.pendingVocabSync = pending
            if self.pendingVocabSync.assignLegacyIfNeeded(to: legacyMigrationOrigin) {
                savePendingVocabSync()
            }
        }

        let activeDeletedIds = pendingArticleDeletes.ids(for: configuredOrigin)
        let dir = storeDir
        let tokenOriginHint = preferences.serverTokenOrigin
        let dismissedStarterIds = preferences.dismissedStarterArticleIds
        let boot = diskQueue.sync {
            OriginLibraryDiskStore.bootstrapOrRecover(
                storeDir: dir,
                targetOrigin: configuredOrigin,
                legacyTokenOriginHint: tokenOriginHint,
                pendingDeletedArticleIds: activeDeletedIds,
                starterArticlesProvider: { Self.filteredStarterArticles(dismissedIds: dismissedStarterIds) }
            )
        }
        for failure in boot.readFailures {
            let fields = AppDiagnostics.errorFields(failure.error, extra: [
                "target": .string(failure.target),
                "file_bytes": .integer(failure.fileBytes),
            ])
            startupReadFailures.append(fields)
        }
        if !boot.hadManifestOnDisk && legacyMigrationOrigin != ServerOriginGuard.localUnboundBucketKey {
            AudioDiskCache.shared.migrateUnscopedLegacyFilesIfNeeded(toOrigin: legacyMigrationOrigin)
        }

        self.diskWriteSequence = boot.nextWriteSequence
        self.activeLoadedOrigin = (boot.ownerOriginKey == ServerOriginGuard.localUnboundBucketKey) ? nil : boot.ownerOriginKey
        self.articles = boot.articles
        self.vocabItems = boot.vocabItems
    }

    private func saveArticlesToDisk() { persistActiveLibraryState(synchronously: false) }
    private func saveVocabToDisk() { persistActiveLibraryState(synchronously: false) }
    private func savePendingVocabSync() { writeJSONAsync(pendingVocabSync, to: pendingVocabURL, target: "pending_vocab") }

    private func writeJSONAsync<T: Encodable & Sendable>(_ value: T, to url: URL, target: String) {
        diskQueue.async {
            do {
                let data = try JSONEncoder().encode(value)
                try data.write(to: url, options: .atomic)
            } catch {
                AppDiagnostics.logger.log(
                    .error,
                    module: "store",
                    event: "disk_write_failed",
                    fields: AppDiagnostics.errorFields(error, extra: ["target": .string(target), "async_io": .bool(true)])
                )
            }
        }
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL, target: String) {
        do {
            let data = try JSONEncoder().encode(value)
            try diskQueue.sync {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            AppDiagnostics.logger.log(
                .error,
                module: "store",
                event: "disk_write_failed",
                fields: AppDiagnostics.errorFields(error, extra: ["target": .string(target), "async_io": .bool(false)])
            )
        }
    }

    private func readJSON<T: Decodable>(_ url: URL, target: String) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let fields = AppDiagnostics.errorFields(error, extra: [
                "target": .string(target),
                "file_bytes": .integer(Int64(size)),
            ])
            if didEmitStartupLog {
                AppDiagnostics.logger.log(.error, module: "store", event: "disk_read_failed", fields: fields)
            } else {
                startupReadFailures.append(fields)
            }
            return nil
        }
    }

    // MARK: - Local Plain Text Splitter & Starter Demo Content

    nonisolated public static func splitPlainTextLocally(_ raw: String) -> [ArticleParagraph] {
        let blocks = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return blocks.enumerated().compactMap { pIdx, block in
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = block
            var sents: [ArticleSentence] = []
            var sIdx = 0
            tokenizer.enumerateTokens(in: block.startIndex..<block.endIndex) { range, _ in
                let text = String(block[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    sents.append(ArticleSentence(id: "p\(pIdx)_s\(sIdx)", index: sIdx, text: text))
                    sIdx += 1
                }
                return true
            }
            if sents.isEmpty && !block.isEmpty {
                sents.append(ArticleSentence(id: "p\(pIdx)_s0", index: 0, text: block))
            }
            return sents.isEmpty ? nil : ArticleParagraph(id: "p\(pIdx)", index: pIdx, sentences: sents)
        }
    }

    public nonisolated static func mergeAnnotationsPreservingLocal(
        local: [ReadAnnotation],
        remote: [ReadAnnotation]
    ) -> [ReadAnnotation] {
        if local.isEmpty { return remote }
        if remote.isEmpty { return local }
        func key(_ a: ReadAnnotation) -> String {
            "\(a.scopeType)|\(a.rangeKey)|\(a.kind)|\(a.engineId)"
        }
        var byKey: [String: ReadAnnotation] = [:]
        var order: [String] = []
        for r in remote {
            let k = key(r)
            if byKey[k] == nil { order.append(k) }
            byKey[k] = r
        }
        for l in local {
            let k = key(l)
            if let existing = byKey[k] {
                if l.updatedAt > existing.updatedAt {
                    byKey[k] = l
                }
            } else {
                order.append(k)
                byKey[k] = l
            }
        }
        return order.compactMap { byKey[$0] }
    }

    public nonisolated static func filteredStarterArticles(dismissedIds: Set<String>) -> [ReadArticle] {
        guard !dismissedIds.isEmpty else { return builtInStarterArticles() }
        return builtInStarterArticles().filter { !dismissedIds.contains($0.id) }
    }

    public nonisolated static func builtInStarterArticles() -> [ReadArticle] {
        [
            ReadArticle(
                id: "local_demo_douyin_01",
                title: "Why Most People Never Actually Finish Learning English",
                titleZh: "为什么大多数人学英语总半途而废",
                sourcePlatform: "douyin",
                sourceAuthor: "Alex Talks Tech",
                sourceUrl: "https://example.com/clips/english-input",
                publishedAt: "2026-11-26",
                submittedBy: "claude",
                summary: "",
                cefrLevel: "B1",
                tags: ["douyin", "english"],
                durationSec: 165,
                paragraphs: [
                    ArticleParagraph(
                        id: "p0",
                        index: 0,
                        zh: "老实说，大部分人放弃学英语并不是因为不够聪明，而是因为孤立背单词表实在太枯燥了。",
                        sentences: [
                            ArticleSentence(
                                id: "p0_s0",
                                index: 0,
                                text: "To be honest, most learners do not give up because English is impossible; they burn out because memorizing isolated word lists feels meaningless.",
                                zh: "老实说，大多数学习者放弃并不是因为英语学不会，而是因为死记孤立的单词表毫无意义，让人筋疲力尽。",
                                phrases: [
                                    ArticlePhrase(text: "To be honest", startChar: 0, endChar: 12, zh: "老实说；说实话", note: "短视频口语开场常用"),
                                    ArticlePhrase(text: "give up", startChar: 35, endChar: 42, zh: "放弃", note: "高频动词短语"),
                                    ArticlePhrase(text: "burn out", startChar: 78, endChar: 86, zh: "精疲力竭；失去热情", note: "指长期耗尽精力"),
                                ]
                            ),
                            ArticleSentence(
                                id: "p0_s1",
                                index: 1,
                                text: "It all boils down to one simple rule of thumb: read and listen to videos you would watch anyway in your native language.",
                                zh: "一切归根结底就一条简单的经验法则：去读、去听那些就算用母语你本来也会刷的视频。",
                                phrases: [
                                    ArticlePhrase(text: "boils down to", startChar: 7, endChar: 20, zh: "归结为；核心在于", note: "原形 boil down to"),
                                    ArticlePhrase(text: "rule of thumb", startChar: 32, endChar: 45, zh: "经验法则；实用准则", note: "地道习惯用语"),
                                ]
                            ),
                        ]
                    ),
                    ArticleParagraph(
                        id: "p1",
                        index: 1,
                        zh: "当你在一个真正关心的视频里连续三次遇见同一个短语，根本不需要刻意背诵，它自然就长进脑子里了。",
                        sentences: [
                            ArticleSentence(
                                id: "p1_s0",
                                index: 0,
                                text: "When the same phrase shows up three times across clips you genuinely enjoy, it sticks without forcing yourself to cram.",
                                zh: "当同一个短语在你真心喜欢的视频切片里反复出现三次，你根本不用逼自己硬背，它自然就刻在脑子里了。",
                                phrases: [
                                    ArticlePhrase(text: "shows up", startChar: 21, endChar: 29, zh: "出现；露面", note: "比 appear 更口语自然"),
                                ]
                            ),
                            ArticleSentence(
                                id: "p1_s1",
                                index: 1,
                                text: "Take every overnight fluency hack with a grain of salt, and keep in mind that small daily frictionless sessions pay off in the long run.",
                                zh: "对那些号称一夜流利的速成套路要半信半疑，记住：每天轻松无摩擦的小段输入，从长远来看才会真正给你回报。",
                                phrases: [
                                    ArticlePhrase(text: "with a grain of salt", startChar: 34, endChar: 54, zh: "半信半疑；持保留态度", note: "常与 take 搭配"),
                                    ArticlePhrase(text: "keep in mind", startChar: 60, endChar: 72, zh: "牢记；记住", note: "高频提醒短语"),
                                    ArticlePhrase(text: "pay off", startChar: 112, endChar: 119, zh: "得到回报；奏效", note: "努力见效"),
                                    ArticlePhrase(text: "in the long run", startChar: 120, endChar: 135, zh: "从长远来看", note: "经典时间状语"),
                                ]
                            ),
                        ]
                    ),
                ],
                wordCount: 91,
                sentenceCount: 4
            ),
            ReadArticle(
                id: "local_demo_yt_02",
                title: "How High-Agency People Use AI to Delete Slop",
                titleZh: "高能动性的人如何用 AI 删除信息垃圾",
                sourcePlatform: "youtube",
                sourceAuthor: "Tech Essays",
                sourceUrl: "https://example.com/videos/high-agency-ai",
                publishedAt: "2026-11-02",
                submittedBy: "claude",
                summary: "",
                cefrLevel: "B2",
                tags: ["youtube", "ai"],
                durationSec: 742,
                paragraphs: [
                    ArticleParagraph(
                        id: "p0",
                        index: 0,
                        zh: "大家都在抱怨 AI 在制造内容垃圾，但高能动性的人正在悄悄用 AI 删除生活里的垃圾。",
                        sentences: [
                            ArticleSentence(
                                id: "p0_s0",
                                index: 0,
                                text: "Everyone complains that AI is flooding the internet with slop, yet high-agency people are quietly doing the exact opposite.",
                                zh: "大家都在抱怨 AI 正让互联网充斥着垃圾内容，但高能动性的人却在悄悄做着完全相反的事。",
                                phrases: [
                                    ArticlePhrase(text: "high-agency", startChar: 67, endChar: 78, zh: "高能动性的", note: "硅谷科技圈高频词"),
                                    ArticlePhrase(text: "the exact opposite", startChar: 104, endChar: 122, zh: "截然相反的事", note: "强调对比"),
                                ]
                            ),
                            ArticleSentence(
                                id: "p0_s1",
                                index: 1,
                                text: "At the end of the day, they use AI to delete bloat, strip away ads, and keep only the tiny slice of features they actually care about.",
                                zh: "归根结底，他们用 AI 删掉臃肿功能、剥离广告，只保留自己真正关心的那一小块核心体验。",
                                phrases: [
                                    ArticlePhrase(text: "At the end of the day", startChar: 0, endChar: 21, zh: "归根结底；说到底", note: "高频总结过渡语"),
                                    ArticlePhrase(text: "strip away", startChar: 52, endChar: 62, zh: "剥离；去除", note: "去掉多余装饰或广告"),
                                ]
                            ),
                        ]
                    ),
                    ArticleParagraph(
                        id: "p1",
                        index: 1,
                        zh: "一旦你学会用周末拼出极简私人工具，就会彻底摆脱臃肿订阅软件的绑架。",
                        sentences: [
                            ArticleSentence(
                                id: "p1_s0",
                                index: 0,
                                text: "Once you figure out how to build tiny personal tools over a weekend, it becomes a total game changer.",
                                zh: "一旦你摸清了怎么在周末做出极简私人工具，整个体验就会彻底改变。",
                                phrases: [
                                    ArticlePhrase(text: "figure out", startChar: 9, endChar: 19, zh: "弄明白；搞清楚", note: "超高频动词短语"),
                                    ArticlePhrase(text: "game changer", startChar: 88, endChar: 100, zh: "颠覆性突破；改变局面的关键", note: "科技评论高频词"),
                                ]
                            ),
                        ]
                    ),
                ],
                wordCount: 66,
                sentenceCount: 3
            ),
        ]
    }

    #if DEBUG
    private func injectDebugQASeedData() {
        // Ensure rich deterministic test fixtures for automated Simulator QA without touching production state
        if let idx = articles.firstIndex(where: { $0.id == "local_demo_douyin_01" }) {
            let sampleMarkdown = """
            1. **语境释义**: *boils* 在此处与 *down to* 构成短语动词，指“归根结底、核心在于”。语气简洁直接，不是字面的“煮沸”。
            2. **语感与替换**: 母语者常用它来收束复杂观点。*comes down to* 更偏日常口语；*essentially means* 更偏书面解释。
            3. **地道例句**:
            - Everything in product craft boils down to *sweating the details*. 产品打磨归根结底在于雕琢细节。
            - At the end of the day, fluency boils down to daily input. 说到底，流利度取决于每天的输入。
            4. **复用提示**: 想总结核心原因时，直接套用 **It all boils down to + 名词/从句**。
            """
            let wordKey = "p0_s1_w2:boils"
            if !articles[idx].annotations.contains(where: { $0.rangeKey == wordKey && $0.kind == "ai_explain" }) {
                articles[idx].annotations.insert(
                    ReadAnnotation(
                        articleId: articles[idx].id,
                        scopeType: "word",
                        rangeKey: wordKey,
                        kind: "ai_explain",
                        engineId: "gpt-4o-mini",
                        sourceText: "boils",
                        resultText: sampleMarkdown
                    ),
                    at: 0
                )
            }
            // Add extra paragraphs if only 2 exist so vertical scrolling & scrollbar are prominently exercised
            if articles[idx].paragraphs.count < 4 {
                articles[idx].paragraphs.append(contentsOf: [
                    ArticleParagraph(
                        id: "p2",
                        index: 2,
                        zh: "把生词放回原句语境里，用声音和画面一起锚定，记忆留存率往往比死背词表高出几倍。",
                        sentences: [
                            ArticleSentence(
                                id: "p2_s0",
                                index: 0,
                                text: "Anchoring new expressions inside real spoken context gives your brain sound, rhythm, and emotional hooks that flashcard tables never provide.",
                                zh: "把新表达锚定在真实口语语境里，会给大脑提供声音、节奏和情绪钩子，这是单词表永远给不了的。",
                                phrases: [
                                    ArticlePhrase(text: "emotional hooks", startChar: 92, endChar: 107, zh: "情绪钩子；记忆锚点", note: "内容与认知记忆常用说法"),
                                ]
                            ),
                            ArticleSentence(
                                id: "p2_s1",
                                index: 1,
                                text: "Even a slight shift in how you review clips each evening compounds dramatically over a single quarter.",
                                zh: "哪怕你每晚复盘切片的方式只有一点点微调，一个季度下来也会产生惊人的复利效应。",
                                phrases: [
                                    ArticlePhrase(text: "slight shift", startChar: 7, endChar: 19, zh: "细微转变", note: "地道形容词搭配"),
                                ]
                            ),
                        ]
                    ),
                    ArticleParagraph(
                        id: "p3",
                        index: 3,
                        zh: "别等到有整块空闲时间才开始，把碎片时间变成零摩擦的高质量输入，才是长期主义的关键。",
                        sentences: [
                            ArticleSentence(
                                id: "p3_s0",
                                index: 0,
                                text: "Stop waiting for an uninterrupted two-hour study block; turn five spare minutes between meetings into effortless, high-signal reading.",
                                zh: "别再干等两小时的整块学习时间了；把会议间隙的五分钟零碎时间，变成毫不费力的高信噪比阅读。",
                                phrases: [
                                    ArticlePhrase(text: "high-signal", startChar: 112, endChar: 123, zh: "高信噪比的；干货满满的", note: "科技与播客圈高频词"),
                                ]
                            ),
                        ]
                    ),
                ])
            }
            // Keep QA demo state deterministic (45% progress at paragraph 2, accurate word count 146)
            articles[idx].readProgress = 0.45
            articles[idx].lastParagraphIndex = 1
            let totalWords = articles[idx].paragraphs.reduce(0) { acc, p in
                acc + p.sentences.reduce(0) { $0 + LocalDictionaryEngine.tokenizeWords($1.text).count }
            }
            if articles[idx].wordCount != totalWords {
                let a = articles[idx]
                articles[idx] = ReadArticle(
                    id: a.id,
                    externalId: a.externalId,
                    title: a.title,
                    titleZh: a.titleZh,
                    sourcePlatform: a.sourcePlatform,
                    sourceAuthor: a.sourceAuthor,
                    sourceUrl: a.sourceUrl,
                    publishedAt: a.publishedAt,
                    submittedBy: a.submittedBy,
                    summary: a.summary.isEmpty ? "离线体验样例：点击任意单词、带虚线的短语、整句或整段，体验本地词典 + DeepL 翻译 + AI 精讲。" : a.summary,
                    language: a.language,
                    cefrLevel: a.cefrLevel,
                    tags: a.tags,
                    durationSec: a.durationSec,
                    audioUrl: a.audioUrl,
                    paragraphs: a.paragraphs,
                    annotations: a.annotations,
                    wordCount: totalWords,
                    sentenceCount: a.paragraphs.reduce(0) { $0 + $1.sentences.count },
                    readProgress: a.readProgress,
                    lastParagraphIndex: a.lastParagraphIndex,
                    isArchived: a.isArchived,
                    isStarred: a.isStarred,
                    createdAt: a.createdAt,
                    updatedAt: a.updatedAt
                )
            }
        }
        if vocabItems.isEmpty {
            let nowMs = FSRSEngine.currentEpochMS()
            let twoDaysAgoMs = nowMs - 2 * 86_400_000
            let fourDaysAgoMs = nowMs - 4 * 86_400_000
            vocabItems = [
                VocabItem(
                    id: "vocab_demo_boil",
                    term: "boil down to",
                    itemType: "phrase",
                    phonetic: "",
                    meaning: "归结为；核心在于",
                    aiNote: "1. **核心含义**：用来提炼一件事最本质的原因。\n2. **复用句型**：**It all boils down to + 名词**。",
                    status: .learning,
                    contextSentence: "It all boils down to one simple rule of thumb: read and listen to videos you would watch anyway in your native language.",
                    sourceArticleId: "local_demo_douyin_01",
                    sourceTitle: "Why Most People Never Actually Finish Learning English",
                    sourcePlatform: "douyin",
                    sourceAuthor: "Alex Talks Tech",
                    paragraphIndex: 0,
                    encounters: [
                        VocabEncounter(
                            articleId: "local_demo_douyin_01",
                            articleTitle: "Why Most People Never Actually Finish Learning English",
                            sourcePlatform: "douyin",
                            sourceAuthor: "Alex Talks Tech",
                            sentence: "It all boils down to one simple rule of thumb: read and listen to videos you would watch anyway in your native language.",
                            paragraphIndex: 0,
                            seenAt: fourDaysAgoMs
                        ),
                        VocabEncounter(
                            articleId: "local_demo_yt_02",
                            articleTitle: "How High-Agency People Use AI to Delete Slop",
                            sourcePlatform: "youtube",
                            sourceAuthor: "Tech Essays",
                            sentence: "Product craft boils down to deleting noise and keeping only what users love.",
                            paragraphIndex: 0,
                            seenAt: twoDaysAgoMs
                        ),
                    ],
                    reviewCount: 2,
                    fsrsState: .review,
                    stability: 2.2,
                    difficulty: 5.4,
                    reps: 2,
                    lapses: 0,
                    dueAt: nowMs - 3_600_000,
                    lastReviewedAt: fourDaysAgoMs,
                    scheduledDays: 2.0
                ),
                VocabItem(
                    id: "vocab_demo_slight",
                    term: "slight",
                    itemType: "word",
                    phonetic: "slait",
                    meaning: "a. 轻微的，纤细的，脆弱的\nvt. 轻视，忽略",
                    aiNote: """
                    1. **语境释义**: *slight* 作形容词，指“轻微的、短暂的”。语气客观、弱化，不严重。
                    2. **语感与替换**: 母语者用它说明有差异但影响不大。*minor* 更正式；*tiny* 强调极小。
                    3. **地道例句**:
                    - There's a slight lag in the video. 视频有一点卡顿。
                    - I noticed a slight change in his voice. 我注意到他的声音有些变化。
                    4. **复用提示**: 想说“有一点……”时，直接用 **a slight + 名词**。
                    """,
                    status: .new,
                    contextSentence: "Even a slight shift in how you review clips each evening compounds dramatically over a single quarter.",
                    sourceArticleId: "local_demo_douyin_01",
                    sourceTitle: "Why Most People Never Actually Finish Learning English",
                    sourcePlatform: "douyin",
                    sourceAuthor: "Alex Talks Tech",
                    paragraphIndex: 2,
                    reviewCount: 0
                ),
                VocabItem(
                    id: "vocab_demo_rule",
                    term: "rule of thumb",
                    itemType: "phrase",
                    phonetic: "",
                    meaning: "经验法则；实用准则",
                    status: .learning,
                    contextSentence: "It all boils down to one simple rule of thumb.",
                    sourceArticleId: "local_demo_douyin_01",
                    sourceTitle: "Why Most People Never Actually Finish Learning English",
                    sourcePlatform: "douyin",
                    sourceAuthor: "Alex Talks Tech",
                    paragraphIndex: 0,
                    reviewCount: 1,
                    fsrsState: .learning,
                    stability: 1.2,
                    difficulty: 5.8,
                    reps: 1,
                    lapses: 0,
                    dueAt: nowMs - 1_800_000,
                    lastReviewedAt: twoDaysAgoMs,
                    scheduledDays: 1.0
                ),
                VocabItem(
                    id: "vocab_demo_burn",
                    term: "burn out",
                    itemType: "phrase",
                    phonetic: "",
                    meaning: "精疲力竭；耗尽热情",
                    status: .new,
                    contextSentence: "They burn out because memorizing isolated word lists feels meaningless.",
                    sourceArticleId: "local_demo_douyin_01",
                    sourceTitle: "Why Most People Never Actually Finish Learning English",
                    sourcePlatform: "douyin",
                    sourceAuthor: "Alex Talks Tech",
                    paragraphIndex: 0,
                    reviewCount: 0
                ),
                VocabItem(
                    id: "vocab_demo_strip",
                    term: "strip away",
                    itemType: "phrase",
                    phonetic: "",
                    meaning: "剥离；去除多余装饰",
                    status: .mastered,
                    contextSentence: "At the end of the day, they use AI to delete bloat, strip away ads, and keep only the tiny slice of features they actually care about.",
                    sourceArticleId: "local_demo_yt_02",
                    sourceTitle: "How High-Agency People Use AI to Delete Slop",
                    sourcePlatform: "youtube",
                    sourceAuthor: "Tech Essays",
                    paragraphIndex: 0,
                    reviewCount: 4
                ),
            ]
        }
        if !articles.contains(where: { $0.id == "local_demo_tiktok_13" }) {
            let longParas: [ArticleParagraph] = (0..<13).map { pIdx in
                let pNum = pIdx + 1
                return ArticleParagraph(
                    id: "p\(pIdx)",
                    index: pIdx,
                    zh: "第 \(pNum) 段译文：这是用于模拟真实 13 段 TikTok 长文索引跳转的测试段落。",
                    sentences: [
                        ArticleSentence(
                            id: "tk_p\(pIdx)_s0",
                            index: 0,
                            text: "Segment \(pNum) opens with breaking field footage as reporters trace the highway pursuit across busy downtown intersections.",
                            zh: "第 \(pNum) 段以突发航拍画面开场，记者沿市区繁忙路口追踪高速追逐进展。"
                        ),
                        ArticleSentence(
                            id: "tk_p\(pIdx)_s1",
                            index: 1,
                            text: "Witnesses describe how patrol cruisers coordinated a clean perimeter while commuters pulled over to keep the corridor clear.",
                            zh: "目击者描述巡逻警车如何协同布控，同时通勤车辆靠边让出通道。"
                        ),
                        ArticleSentence(
                            id: "tk_p\(pIdx)_s2",
                            index: 2,
                            text: "By the end of paragraph \(pNum), local officers confirm that every bystander remained safe and traffic began moving again.",
                            zh: "到第 \(pNum) 段末尾，当地警员确认所有旁观者安全无恙，交通开始恢复。"
                        ),
                    ]
                )
            }
            let longWordCount = longParas.reduce(0) { acc, p in
                acc + p.sentences.reduce(0) { $0 + LocalDictionaryEngine.tokenizeWords($1.text).count }
            }
            let longArticle = ReadArticle(
                id: "local_demo_tiktok_13",
                title: "Long TikTok Broadcast: 13-Paragraph Index Jump Verification",
                titleZh: "13 段 TikTok 长文索引跳转压力测试",
                sourcePlatform: "tiktok",
                sourceAuthor: "Field Dispatch",
                publishedAt: "2026-11-28",
                submittedBy: "qa",
                summary: "13 段长文用于验证 LazyVStack 下文章索引跨屏精准跳转。",
                cefrLevel: "B2",
                tags: ["tiktok", "long-form"],
                paragraphs: longParas,
                wordCount: longWordCount,
                sentenceCount: longParas.count * 3
            )
            articles.insert(longArticle, at: 0)
        }
    }
    #endif
}
