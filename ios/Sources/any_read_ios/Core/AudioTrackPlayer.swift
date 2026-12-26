import AnyDiagnostics
import AVFoundation
import Foundation
import MediaPlayer

public struct TimedSentenceItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let paragraphIndex: Int
    public let sentenceIndex: Int
    public let text: String
    public let startMs: Int
    public let endMs: Int

    public init(
        id: String,
        paragraphIndex: Int,
        sentenceIndex: Int,
        text: String,
        startMs: Int,
        endMs: Int
    ) {
        self.id = id
        self.paragraphIndex = paragraphIndex
        self.sentenceIndex = sentenceIndex
        self.text = text
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs + 1, endMs)
    }
}

/// Pure value-type sentence timeline engine (100% testable in Swift 6 without AVFoundation).
/// Handles O(log N) sentence lookup, single-sentence loop boundary triggers, and speed presets.
public enum AudioSentenceTimelineEngine {
    public static let speedPresets: [(label: String, speed: Float)] = [
        ("0.75×", 0.75),
        ("0.85×", 0.85),
        ("1.0×", 1.00),
        ("1.15×", 1.15),
        ("1.3×", 1.30),
    ]

    public static func speedLabel(for speed: Float) -> String {
        let closest = speedPresets.min(by: { abs($0.speed - speed) < abs($1.speed - speed) })
        return closest?.label ?? "1.0×"
    }

    public static func nextSpeed(after current: Float) -> Float {
        let curIdx = speedPresets.enumerated()
            .min(by: { abs($0.element.speed - current) < abs($1.element.speed - current) })?.offset ?? 2
        return speedPresets[(curIdx + 1) % speedPresets.count].speed
    }

    public static func buildTimeline(from paragraphs: [ArticleParagraph], fallbackDurationSec: Int? = nil) -> [TimedSentenceItem] {
        var rawItems: [(pIdx: Int, sent: ArticleSentence)] = []
        for (pPos, para) in paragraphs.enumerated() {
            let pIdx = para.index >= 0 ? para.index : pPos
            for sent in para.sentences {
                rawItems.append((pIdx, sent))
            }
        }
        guard !rawItems.isEmpty else { return [] }

        let hasExplicit = rawItems.contains { item in
            if let s = item.sent.startMs, let e = item.sent.endMs { return e > s && s >= 0 }
            return false
        }

        if hasExplicit {
            var out: [TimedSentenceItem] = []
            out.reserveCapacity(rawItems.count)
            var cursorMs = 0
            for (pIdx, sent) in rawItems {
                let st = max(cursorMs, sent.startMs ?? cursorMs)
                let en = max(st + 250, sent.endMs ?? (st + max(900, sent.text.count * 55)))
                out.append(TimedSentenceItem(
                    id: sent.id,
                    paragraphIndex: pIdx,
                    sentenceIndex: sent.index,
                    text: sent.text,
                    startMs: st,
                    endMs: en
                ))
                cursorMs = en
            }
            return out
        }

        // Smooth character-weighted fallback if playing an external/unaligned track before ASR alignment
        let totalDurMs = max(rawItems.count * 1200, (fallbackDurationSec ?? (rawItems.count * 4)) * 1000)
        let weights = rawItems.map { max(8, $0.sent.text.count) }
        let totalWeight = max(1, weights.reduce(0, +))
        var acc = 0
        var prevEnd = 0
        var fallbackOut: [TimedSentenceItem] = []
        fallbackOut.reserveCapacity(rawItems.count)

        for (idx, pair) in rawItems.enumerated() {
            acc += weights[idx]
            let nextEnd = (idx + 1 == rawItems.count)
                ? totalDurMs
                : min(totalDurMs - (rawItems.count - 1 - idx), max(prevEnd + 1, Int((Int64(totalDurMs) * Int64(acc)) / Int64(totalWeight))))
            fallbackOut.append(TimedSentenceItem(
                id: pair.sent.id,
                paragraphIndex: pair.pIdx,
                sentenceIndex: pair.sent.index,
                text: pair.sent.text,
                startMs: prevEnd,
                endMs: max(prevEnd + 1, nextEnd)
            ))
            prevEnd = fallbackOut[idx].endMs
        }
        return fallbackOut
    }

    public static func activeIndex(
        at timeMs: Int,
        in items: [TimedSentenceItem],
        hintIndex: Int = 0
    ) -> Int? {
        guard !items.isEmpty else { return nil }
        let clampedMs = max(0, timeMs)

        // O(1) fast path for sequential forward playback
        if hintIndex >= 0 && hintIndex < items.count {
            let cur = items[hintIndex]
            let nextStart = (hintIndex + 1 < items.count) ? items[hintIndex + 1].startMs : Int.max
            if clampedMs >= cur.startMs && clampedMs < nextStart {
                return hintIndex
            }
            if hintIndex + 1 < items.count {
                let nxt = items[hintIndex + 1]
                let afterNextStart = (hintIndex + 2 < items.count) ? items[hintIndex + 2].startMs : Int.max
                if clampedMs >= nxt.startMs && clampedMs < afterNextStart {
                    return hintIndex + 1
                }
            }
        }

        // O(log N) binary search: find rightmost sentence whose `startMs <= clampedMs`
        var lo = 0
        var hi = items.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if items[mid].startMs <= clampedMs {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    public static func shouldTriggerSentenceLoop(
        currentTimeMs: Int,
        activeItem: TimedSentenceItem,
        isLooping: Bool
    ) -> Bool {
        guard isLooping else { return false }
        return currentTimeMs >= activeItem.endMs
    }
}

/// Isolated high-frequency playback clock (`0.05s` ticks).
/// `ReaderView` intentionally does NOT observe this object so 120Hz prose scrolling is never invalidated on timer ticks!
@MainActor
public final class AudioPlaybackClock: ObservableObject {
    @Published public fileprivate(set) var currentTimeMs: Int = 0
    @Published public fileprivate(set) var durationMs: Int = 0

    public init() {}
}

private final class LiveAudioTransportStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var currentCacheKey: String? = nil
    private var actionableTransport: Bool = false

    func setActiveCacheKey(_ key: String?) {
        lock.lock()
        currentCacheKey = key
        lock.unlock()
    }

    func protectedKeys() -> Set<String> {
        lock.lock()
        let key = currentCacheKey
        lock.unlock()
        guard let key, !key.isEmpty else { return [] }
        return [key]
    }

    func setActionableTransport(_ active: Bool) {
        lock.lock()
        actionableTransport = active
        lock.unlock()
    }

    func hasActionableTransport() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return actionableTransport
    }
}

@MainActor
public final class AudioTrackPlayer: NSObject, ObservableObject {
    public static let shared = AudioTrackPlayer()
    nonisolated private static let liveStateBox = LiveAudioTransportStateBox()

    public let clock = AudioPlaybackClock()

    // Discrete state ONLY — updates only on play/pause, speed/loop toggle, or sentence boundary transitions!
    @Published public private(set) var isActive: Bool = false
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var isBuffering: Bool = false
    public private(set) var activeCacheKey: String? {
        didSet {
            Self.liveStateBox.setActiveCacheKey(activeCacheKey)
        }
    }
    @Published public private(set) var activeArticleId: String? = nil
    @Published public private(set) var activeArticleTitle: String = ""
    @Published public private(set) var activeArticleAuthor: String = ""
    @Published public private(set) var audioSource: ArticleAudioSource = .none
    @Published public private(set) var activeSentenceId: String? = nil
    @Published public private(set) var activeParagraphIndex: Int? = nil
    @Published public private(set) var queueIndex: Int = 0
    @Published public private(set) var queueTotal: Int = 0
    @Published public private(set) var playbackSpeed: Float = 1.0
    @Published public private(set) var isLoopingSentence: Bool = false
    @Published public var isTapSentenceToPlayEnabled: Bool = false
    @Published public private(set) var lastPlaybackError: String? = nil

    private struct PlaybackRebuildContext {
        let article: ReadArticle
        let serverBaseURL: String
        let bearerToken: String
        let resolvedOrigin: String?
        let remoteURL: URL?
        var didAttemptRemoteFallbackAfterCacheFailure: Bool
    }

    private var player: AVPlayer? = nil
    private var timeObserverToken: Any? = nil
    private var itemEndObserver: NSObjectProtocol? = nil
    private var itemFailedObserver: NSObjectProtocol? = nil
    private var interruptionObserver: NSObjectProtocol? = nil
    private var routeChangeObserver: NSObjectProtocol? = nil
    private var statusObservation: NSKeyValueObservation? = nil
    private var timeControlObservation: NSKeyValueObservation? = nil
    private var backgroundCacheDownloadTask: Task<Void, Never>? = nil
    private var rebuildContext: PlaybackRebuildContext? = nil
    private var isCurrentItemFromLocalCache: Bool = false
    private var isSeeking: Bool = false
    private var wasPlayingBeforeInterruption: Bool = false
    private var timeline: [TimedSentenceItem] = []
    private var playerItemEpoch: UInt64 = 0
    private var transportActionEpoch: UInt64 = 0
    private var isPerformingLoopPause: Bool = false
    private var sessionTraceId: String? = nil
    private var didConfigureRemoteCommands: Bool = false
    private var previewAudioPlayer: AVAudioPlayer? = nil

    public var speedDisplayLabel: String {
        AudioSentenceTimelineEngine.speedLabel(for: playbackSpeed)
    }

    private override init() {
        super.init()
        AudioDiskCache.shared.setLiveProtectedKeysProvider {
            Self.liveStateBox.protectedKeys()
        }
        registerAudioSessionObservers()
    }

    private func registerAudioSessionObservers() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                    return
                }
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                self.handleAudioSessionInterruption(type: type, options: options)
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
                    return
                }
                if reason == .oldDeviceUnavailable {
                    self.wasPlayingBeforeInterruption = false
                    if self.isActive && self.isPlaying {
                        self.pausePreservingPositionIfPlaying()
                    }
                }
            }
        }
    }

    private func handleAudioSessionInterruption(
        type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions
    ) {
        guard isActive else {
            wasPlayingBeforeInterruption = false
            return
        }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                transportActionEpoch &+= 1
                isPerformingLoopPause = false
                isSeeking = false
                player?.pause()
                isPlaying = false
                updateNowPlayingMetadata()
            }
        case .ended:
            let shouldResume = wasPlayingBeforeInterruption && options.contains(.shouldResume)
            wasPlayingBeforeInterruption = false
            if shouldResume && !isPlaying {
                togglePauseResume()
            }
        @unknown default:
            break
        }
    }

    public func isPlayingArticle(_ articleId: String) -> Bool {
        isActive && activeArticleId == articleId
    }

    public func refreshTimelineIfActive(article: ReadArticle) {
        guard isActive, activeArticleId == article.id else { return }
        guard let activeKey = activeCacheKey,
              AudioDiskCache.extractRawArticleCacheKey(fromScopedKey: activeKey) == article.audioCacheKey else {
            stop()
            return
        }
        let updated = AudioSentenceTimelineEngine.buildTimeline(
            from: article.paragraphs,
            fallbackDurationSec: article.durationSec
        )
        guard !updated.isEmpty else { return }
        timeline = updated
        queueTotal = updated.count
        if let idx = AudioSentenceTimelineEngine.activeIndex(at: clock.currentTimeMs, in: updated, hintIndex: queueIndex) {
            queueIndex = idx
            activeSentenceId = updated[idx].id
            activeParagraphIndex = updated[idx].paragraphIndex
        }
    }

    public func startPlaying(
        article: ReadArticle,
        startParagraphIndex: Int = 0,
        startSentenceId: String? = nil,
        preferredSpeed: Float = 1.0,
        serverBaseURL: String,
        bearerToken: String,
        traceId: String? = nil
    ) {
        SpeechService.shared.stop(resumePausedAudioTrack: false)
        previewAudioPlayer?.stop()
        previewAudioPlayer = nil

        let builtTimeline = AudioSentenceTimelineEngine.buildTimeline(
            from: article.paragraphs,
            fallbackDurationSec: article.durationSec
        )
        guard !builtTimeline.isEmpty else { return }

        let targetIdx: Int
        if let sid = startSentenceId, let found = builtTimeline.firstIndex(where: { $0.id == sid }) {
            targetIdx = found
        } else if let foundPara = builtTimeline.firstIndex(where: { $0.paragraphIndex == startParagraphIndex }) {
            targetIdx = foundPara
        } else {
            targetIdx = 0
        }

        let resolvedOrigin = ServerOriginGuard.canonicalOrigin(for: serverBaseURL)
        let scopedKey = AudioDiskCache.scopedCacheKey(for: article.audioCacheKey, origin: resolvedOrigin)

        // Fast-path: if already loaded with a healthy AVPlayerItem for the exact same origin + article revision, just seek!
        if isActive,
           activeCacheKey == scopedKey,
           let currentItem = player?.currentItem,
           currentItem.status != .failed,
           currentItem.error == nil {
            timeline = builtTimeline
            queueTotal = builtTimeline.count
            seekToQueueIndex(targetIdx, autoPlay: true)
            return
        }

        tearDownPlayerOnly()
        playerItemEpoch &+= 1
        transportActionEpoch &+= 1
        let currentItemEpoch = playerItemEpoch
        let currentActionEpoch = transportActionEpoch
        let trace = traceId ?? AppDiagnostics.newTraceId()
        sessionTraceId = trace
        lastPlaybackError = nil
        wasPlayingBeforeInterruption = false

        let cachedLocalURL = AudioDiskCache.shared.cachedFileURL(for: article.audioCacheKey, origin: resolvedOrigin, touchAccessDate: true)
        let remoteURL = Self.resolveRemoteAudioURL(article: article, serverBaseURL: serverBaseURL)

        guard cachedLocalURL != nil || remoteURL != nil else {
            lastPlaybackError = "当前文章暂无可播放音轨"
            return
        }

        rebuildContext = PlaybackRebuildContext(
            article: article,
            serverBaseURL: serverBaseURL,
            bearerToken: bearerToken,
            resolvedOrigin: resolvedOrigin,
            remoteURL: remoteURL,
            didAttemptRemoteFallbackAfterCacheFailure: false
        )

        configureAudioSessionForTrack(traceId: trace)
        setupRemoteTransportCommandsIfNeeded()

        timeline = builtTimeline
        queueTotal = builtTimeline.count
        queueIndex = targetIdx
        activeCacheKey = scopedKey
        activeArticleId = article.id
        activeArticleTitle = article.title
        activeArticleAuthor = AppTheme.displayAuthor(article.sourceAuthor) ?? "Any Read"
        audioSource = article.resolvedAudioSource == .none ? .original : article.resolvedAudioSource
        activeSentenceId = builtTimeline[targetIdx].id
        activeParagraphIndex = builtTimeline[targetIdx].paragraphIndex
        playbackSpeed = Self.clampSpeed(preferredSpeed)
        isLoopingSentence = false
        isPerformingLoopPause = false
        isSeeking = false
        isActive = true
        isCurrentItemFromLocalCache = (cachedLocalURL != nil)
        isBuffering = (cachedLocalURL == nil)
        isPlaying = true
        syncRemoteCommandCenterState()

        let initialSeekMs = builtTimeline[targetIdx].startMs
        clock.currentTimeMs = initialSeekMs
        clock.durationMs = max(builtTimeline.last?.endMs ?? 0, (article.durationSec ?? 0) * 1000)

        mountAndStartAVPlayer(
            cachedLocalURL: cachedLocalURL,
            remoteURL: remoteURL,
            article: article,
            resolvedOrigin: resolvedOrigin,
            scopedKey: scopedKey,
            serverBaseURL: serverBaseURL,
            bearerToken: bearerToken,
            initialSeekMs: initialSeekMs,
            autoPlay: true,
            itemEpoch: currentItemEpoch,
            actionEpoch: currentActionEpoch,
            trace: trace
        )

        updateNowPlayingMetadata()
        AppDiagnostics.logger.log(
            .info,
            module: "speech",
            event: "track_started",
            traceId: trace,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                "audio_source": .string(AppDiagnostics.safeLabel(audioSource.rawValue.isEmpty ? "external" : audioSource.rawValue)),
                "from_cache": .bool(cachedLocalURL != nil),
                "sentence_count": .integer(Int64(builtTimeline.count)),
                "start_index": .integer(Int64(targetIdx)),
                "speed_x100": .integer(Int64((playbackSpeed * 100).rounded())),
            ]
        )
    }

    private func mountAndStartAVPlayer(
        cachedLocalURL: URL?,
        remoteURL: URL?,
        article: ReadArticle,
        resolvedOrigin: String?,
        scopedKey: String,
        serverBaseURL: String,
        bearerToken: String,
        initialSeekMs: Int,
        autoPlay: Bool,
        itemEpoch: UInt64,
        actionEpoch: UInt64,
        trace: String
    ) {
        let asset: AVURLAsset
        if let localURL = cachedLocalURL {
            isCurrentItemFromLocalCache = true
            asset = AVURLAsset(url: localURL)
        } else if let rURL = remoteURL {
            isCurrentItemFromLocalCache = false
            var headers: [String: String] = [:]
            let safeBearer = Self.audioBearer(for: rURL, articleId: article.id, serverBaseURL: serverBaseURL, token: bearerToken)
            if !safeBearer.isEmpty {
                headers["Authorization"] = "Bearer \(safeBearer)"
            }
            asset = AVURLAsset(
                url: rURL,
                options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            )
            // Trigger cancellable background atomic download into AudioDiskCache so next play & offline commute are 0-traffic instant!
            let aid = article.audioCacheKey
            backgroundCacheDownloadTask?.cancel()
            backgroundCacheDownloadTask = Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return }
                _ = try? await AudioDiskCache.shared.downloadAndCacheIfNeeded(
                    articleId: aid,
                    origin: resolvedOrigin,
                    remoteURL: rURL,
                    bearerToken: safeBearer,
                    protectedArticleIds: [scopedKey],
                    traceId: trace
                )
            }
        } else {
            return
        }

        let item = AVPlayerItem(asset: asset)
        // Pitch-preserving time-domain algorithm optimized specifically for spoken voice clarity
        item.audioTimePitchAlgorithm = .timeDomain

        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = (cachedLocalURL == nil)
        self.player = avPlayer

        observePlayerItem(item, player: avPlayer, itemEpoch: itemEpoch, initialSeekMs: initialSeekMs, traceId: trace)
        attachPeriodicTimeObserver(to: avPlayer, itemEpoch: itemEpoch)

        if initialSeekMs > 0 {
            isSeeking = true
            let targetTime = CMTime(value: Int64(initialSeekMs), timescale: 1000)
            avPlayer.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.playerItemEpoch == itemEpoch,
                          self.transportActionEpoch == actionEpoch,
                          self.isActive else { return }
                    self.isSeeking = false
                    if autoPlay && self.isPlaying {
                        self.player?.playImmediately(atRate: self.playbackSpeed)
                    }
                    self.updateNowPlayingMetadata()
                }
            }
        } else if autoPlay {
            isSeeking = false
            avPlayer.playImmediately(atRate: playbackSpeed)
        }
    }

    private func rebuildAndRetryCurrentTrack(forceRemoteOnly: Bool) -> Bool {
        guard isActive, let ctx = rebuildContext, !timeline.isEmpty else { return false }
        let savedTimeline = timeline
        let savedIdx = max(0, min(savedTimeline.count - 1, queueIndex))
        let resumeMs = max(savedTimeline[savedIdx].startMs, clock.currentTimeMs)
        let scopedKey = activeCacheKey ?? AudioDiskCache.scopedCacheKey(for: ctx.article.audioCacheKey, origin: ctx.resolvedOrigin)

        let cachedLocalURL: URL? = forceRemoteOnly
            ? nil
            : AudioDiskCache.shared.cachedFileURL(for: ctx.article.audioCacheKey, origin: ctx.resolvedOrigin, touchAccessDate: true)
        guard cachedLocalURL != nil || ctx.remoteURL != nil else { return false }

        tearDownPlayerOnly(keepTimeline: true)
        timeline = savedTimeline
        playerItemEpoch &+= 1
        transportActionEpoch &+= 1
        let currentItemEpoch = playerItemEpoch
        let currentActionEpoch = transportActionEpoch
        let trace = sessionTraceId ?? AppDiagnostics.newTraceId()
        sessionTraceId = trace
        lastPlaybackError = nil
        isPerformingLoopPause = false
        isSeeking = false
        isBuffering = (cachedLocalURL == nil)
        isPlaying = true
        configureAudioSessionForTrack(traceId: trace)
        syncRemoteCommandCenterState()

        mountAndStartAVPlayer(
            cachedLocalURL: cachedLocalURL,
            remoteURL: ctx.remoteURL,
            article: ctx.article,
            resolvedOrigin: ctx.resolvedOrigin,
            scopedKey: scopedKey,
            serverBaseURL: ctx.serverBaseURL,
            bearerToken: ctx.bearerToken,
            initialSeekMs: resumeMs,
            autoPlay: true,
            itemEpoch: currentItemEpoch,
            actionEpoch: currentActionEpoch,
            trace: trace
        )
        updateNowPlayingMetadata()
        return true
    }

    public func togglePauseResume() {
        guard isActive else { return }
        if isPlaying {
            guard let player else { return }
            transportActionEpoch &+= 1
            isPerformingLoopPause = false
            isSeeking = false
            wasPlayingBeforeInterruption = false
            player.pause()
            isPlaying = false
            updateNowPlayingMetadata()
            AppDiagnostics.logger.log(
                .debug,
                module: "speech",
                event: "track_paused",
                traceId: sessionTraceId,
                fields: [
                    "index": .integer(Int64(queueIndex)),
                    "pos_ms": .integer(Int64(clock.currentTimeMs)),
                ]
            )
        } else {
            if player == nil || player?.currentItem == nil || player?.currentItem?.status == .failed || player?.currentItem?.error != nil {
                if rebuildAndRetryCurrentTrack(forceRemoteOnly: false) {
                    return
                }
            }
            guard let player else { return }
            transportActionEpoch &+= 1
            isPerformingLoopPause = false
            isSeeking = false
            lastPlaybackError = nil
            configureAudioSessionForTrack(traceId: sessionTraceId)
            if timeObserverToken == nil {
                attachPeriodicTimeObserver(to: player, itemEpoch: playerItemEpoch)
            }
            isPlaying = true
            syncRemoteCommandCenterState()
            player.playImmediately(atRate: playbackSpeed)
            updateNowPlayingMetadata()
            AppDiagnostics.logger.log(
                .debug,
                module: "speech",
                event: "track_resumed",
                traceId: sessionTraceId,
                fields: [
                    "index": .integer(Int64(queueIndex)),
                    "pos_ms": .integer(Int64(clock.currentTimeMs)),
                ]
            )
        }
    }

    /// Pauses active track playback momentarily while preserving exact millisecond position & active sentence
    /// (used if needed without ever resetting intensive listening state).
    public func pausePreservingPositionIfPlaying() {
        guard isActive, isPlaying else { return }
        togglePauseResume()
    }

    public func seekToSentence(id sentenceId: String, autoPlay: Bool = true) {
        guard isActive, let idx = timeline.firstIndex(where: { $0.id == sentenceId }) else { return }
        seekToQueueIndex(idx, autoPlay: autoPlay)
    }

    public func seekToParagraph(_ paragraphIndex: Int, autoPlay: Bool = true) {
        guard isActive, let idx = timeline.firstIndex(where: { $0.paragraphIndex == paragraphIndex }) else { return }
        seekToQueueIndex(idx, autoPlay: autoPlay)
    }

    public func nextSentence() {
        guard isActive, !timeline.isEmpty else { return }
        let next = queueIndex + 1
        if next < timeline.count {
            seekToQueueIndex(next, autoPlay: true)
        } else {
            stop(completedNaturally: true)
        }
    }

    public func previousSentence() {
        guard isActive, !timeline.isEmpty else { return }
        // If > 2.2s into the current sentence, replay current sentence from startMs; otherwise step back
        let currentStart = timeline[queueIndex].startMs
        if clock.currentTimeMs - currentStart > 2200 {
            seekToQueueIndex(queueIndex, autoPlay: true)
        } else {
            seekToQueueIndex(max(0, queueIndex - 1), autoPlay: true)
        }
    }

    @discardableResult
    public func cycleSpeed() -> Float {
        let next = AudioSentenceTimelineEngine.nextSpeed(after: playbackSpeed)
        setSpeed(next)
        return next
    }

    public func setSpeed(_ speed: Float) {
        let clamped = Self.clampSpeed(speed)
        playbackSpeed = clamped
        if isActive, isPlaying, !isPerformingLoopPause {
            player?.rate = clamped
        }
        updateNowPlayingMetadata()
        AppDiagnostics.logger.log(
            .debug,
            module: "speech",
            event: "track_speed_changed",
            traceId: sessionTraceId,
            fields: [
                "speed_x100": .integer(Int64((clamped * 100).rounded())),
                "active": .bool(isActive),
            ]
        )
    }

    @discardableResult
    public func toggleSentenceLoop() -> Bool {
        isLoopingSentence.toggle()
        AppDiagnostics.logger.log(
            .debug,
            module: "speech",
            event: "track_loop_toggled",
            traceId: sessionTraceId,
            fields: [
                "enabled": .bool(isLoopingSentence),
                "index": .integer(Int64(queueIndex)),
            ]
        )
        return isLoopingSentence
    }

    @discardableResult
    public func toggleTapSentenceMode() -> Bool {
        isTapSentenceToPlayEnabled.toggle()
        return isTapSentenceToPlayEnabled
    }

    public func stop() {
        stop(completedNaturally: false)
    }

    /// Plays a short preview audio buffer (e.g., Deepgram Aura-2 voice sample in Settings) without touching article state.
    public func playPreviewAudioData(_ data: Data) throws {
        stop()
        SpeechService.shared.stop(resumePausedAudioTrack: false)
        configureAudioSessionForTrack(traceId: nil)
        let audioPlayer = try AVAudioPlayer(data: data)
        audioPlayer.prepareToPlay()
        audioPlayer.play()
        self.previewAudioPlayer = audioPlayer
    }

    public func stopPreviewAudio() {
        previewAudioPlayer?.stop()
        previewAudioPlayer = nil
    }

    // MARK: - Private Implementation

    private func seekToQueueIndex(_ idx: Int, autoPlay: Bool) {
        guard idx >= 0, idx < timeline.count else { return }
        if player == nil || player?.currentItem == nil || player?.currentItem?.status == .failed || player?.currentItem?.error != nil {
            queueIndex = idx
            activeSentenceId = timeline[idx].id
            activeParagraphIndex = timeline[idx].paragraphIndex
            clock.currentTimeMs = timeline[idx].startMs
            if autoPlay && rebuildAndRetryCurrentTrack(forceRemoteOnly: false) {
                return
            }
        }
        guard let player else { return }
        transportActionEpoch &+= 1
        let currentItemEpoch = playerItemEpoch
        let currentActionEpoch = transportActionEpoch
        isPerformingLoopPause = false
        isSeeking = true

        let targetItem = timeline[idx]
        if queueIndex != idx { queueIndex = idx }
        if activeSentenceId != targetItem.id { activeSentenceId = targetItem.id }
        if activeParagraphIndex != targetItem.paragraphIndex { activeParagraphIndex = targetItem.paragraphIndex }
        clock.currentTimeMs = targetItem.startMs
        if timeObserverToken == nil {
            attachPeriodicTimeObserver(to: player, itemEpoch: currentItemEpoch)
        }

        let cmTarget = CMTime(value: Int64(targetItem.startMs), timescale: 1000)
        if autoPlay {
            configureAudioSessionForTrack(traceId: sessionTraceId)
            isPlaying = true
        }
        player.seek(to: cmTarget, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerItemEpoch == currentItemEpoch,
                      self.transportActionEpoch == currentActionEpoch,
                      self.isActive else { return }
                self.isSeeking = false
                if autoPlay && self.isPlaying {
                    self.player?.playImmediately(atRate: self.playbackSpeed)
                }
                self.updateNowPlayingMetadata()
            }
        }
        AppDiagnostics.logger.log(
            .debug,
            module: "speech",
            event: "track_seeked",
            traceId: sessionTraceId,
            fields: [
                "index": .integer(Int64(idx)),
                "start_ms": .integer(Int64(targetItem.startMs)),
            ]
        )
    }

    private func stop(completedNaturally: Bool) {
        let wasActive = isActive
        let prevTrace = sessionTraceId
        let prevTotal = queueTotal
        let prevIdx = queueIndex

        playerItemEpoch &+= 1
        transportActionEpoch &+= 1
        isPerformingLoopPause = false
        isSeeking = false
        wasPlayingBeforeInterruption = false
        rebuildContext = nil
        isCurrentItemFromLocalCache = false
        tearDownPlayerOnly()

        isActive = false
        isPlaying = false
        isBuffering = false
        activeCacheKey = nil
        activeArticleId = nil
        activeArticleTitle = ""
        activeArticleAuthor = ""
        audioSource = .none
        activeSentenceId = nil
        activeParagraphIndex = nil
        queueIndex = 0
        queueTotal = 0
        isLoopingSentence = false
        clock.currentTimeMs = 0
        clock.durationMs = 0
        sessionTraceId = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        syncRemoteCommandCenterState()

        if wasActive {
            AppDiagnostics.logger.log(
                completedNaturally ? .info : .debug,
                module: "speech",
                event: completedNaturally ? "track_completed" : "track_stopped",
                traceId: prevTrace,
                fields: [
                    "index": .integer(Int64(prevIdx)),
                    "sentence_count": .integer(Int64(prevTotal)),
                ]
            )
        }
    }

    private func tearDownPlayerOnly(keepTimeline: Bool = false) {
        backgroundCacheDownloadTask?.cancel()
        backgroundCacheDownloadTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let obs = itemEndObserver {
            NotificationCenter.default.removeObserver(obs)
            itemEndObserver = nil
        }
        if let fObs = itemFailedObserver {
            NotificationCenter.default.removeObserver(fObs)
            itemFailedObserver = nil
        }
        if let token = timeObserverToken, let player {
            player.removeTimeObserver(token)
        }
        timeObserverToken = nil
        isSeeking = false
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        if !keepTimeline {
            timeline = []
        }
    }

    private func handlePlayerItemFailure(error: Error?, itemEpoch: UInt64, traceId: String) {
        guard playerItemEpoch == itemEpoch, isActive else { return }

        // If a cached local file is corrupt/unplayable, evict it from AudioDiskCache and transparently retry once via remoteURL!
        if isCurrentItemFromLocalCache,
           var ctx = rebuildContext,
           !ctx.didAttemptRemoteFallbackAfterCacheFailure,
           ctx.remoteURL != nil {
            ctx.didAttemptRemoteFallbackAfterCacheFailure = true
            rebuildContext = ctx
            AudioDiskCache.shared.removeCachedAudio(articleId: ctx.article.audioCacheKey, origin: ctx.resolvedOrigin)
            AppDiagnostics.logger.log(
                .warning,
                module: "speech",
                event: "cache_corrupt_fallback_remote",
                traceId: traceId,
                fields: [
                    "article_ref": .string(AppDiagnostics.shortRef(ctx.article.id)),
                ]
            )
            if rebuildAndRetryCurrentTrack(forceRemoteOnly: true) {
                return
            }
        }

        isBuffering = false
        isPlaying = false
        isSeeking = false
        lastPlaybackError = "音轨加载失败，请检查网络或重试"
        updateNowPlayingMetadata()
        if let error {
            AppDiagnostics.logger.log(
                .error,
                module: "speech",
                event: "track_failed",
                traceId: traceId,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "article_ref": .string(AppDiagnostics.shortRef(activeArticleId ?? "")),
                ])
            )
        }
    }

    private func observePlayerItem(
        _ item: AVPlayerItem,
        player: AVPlayer,
        itemEpoch: UInt64,
        initialSeekMs: Int,
        traceId: String
    ) {
        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observedItem, _ in
            let st = observedItem.status
            let err = observedItem.error
            let rawDurSec = CMTimeGetSeconds(observedItem.duration)
            Task { @MainActor [weak self] in
                guard let self, self.playerItemEpoch == itemEpoch else { return }
                switch st {
                case .readyToPlay:
                    self.isBuffering = false
                    if rawDurSec.isFinite && rawDurSec > 0 {
                        self.clock.durationMs = max(self.clock.durationMs, Int((rawDurSec * 1000.0).rounded()))
                    }
                    self.updateNowPlayingMetadata()
                case .failed:
                    self.handlePlayerItemFailure(error: err, itemEpoch: itemEpoch, traceId: traceId)
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            let tcStatus = observedPlayer.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.playerItemEpoch == itemEpoch, self.isActive else { return }
                switch tcStatus {
                case .waitingToPlayAtSpecifiedRate:
                    if !self.isBuffering { self.isBuffering = true }
                    self.updateNowPlayingMetadata()
                case .playing:
                    if self.isBuffering { self.isBuffering = false }
                    if !self.isPlaying { self.isPlaying = true }
                    self.updateNowPlayingMetadata()
                case .paused:
                    if self.isBuffering { self.isBuffering = false }
                    if !self.isPerformingLoopPause && !self.isSeeking && self.isPlaying {
                        self.isPlaying = false
                    }
                    self.updateNowPlayingMetadata()
                @unknown default:
                    break
                }
            }
        }

        itemFailedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
            Task { @MainActor [weak self] in
                guard let self, self.playerItemEpoch == itemEpoch, self.isActive else { return }
                self.handlePlayerItemFailure(error: err, itemEpoch: itemEpoch, traceId: traceId)
            }
        }

        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playerItemEpoch == itemEpoch, self.isActive else { return }
                if self.isLoopingSentence && !self.timeline.isEmpty {
                    self.triggerLoopReplayForCurrentSentence(itemEpoch: itemEpoch)
                } else {
                    self.stop(completedNaturally: true)
                }
            }
        }
    }

    private func attachPeriodicTimeObserver(to player: AVPlayer, itemEpoch: UInt64) {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        let interval = CMTime(value: 50, timescale: 1000) // 50ms precision for crisp loop boundaries
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
            let sec = CMTimeGetSeconds(cmTime)
            guard sec.isFinite, sec >= 0 else { return }
            let ms = Int((sec * 1000.0).rounded())
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerItemEpoch == itemEpoch,
                      self.isActive,
                      !self.isPerformingLoopPause,
                      !self.isSeeking else { return }
                self.handlePlaybackTick(ms: ms, itemEpoch: itemEpoch)
            }
        }
    }

    private func handlePlaybackTick(ms: Int, itemEpoch: UInt64) {
        clock.currentTimeMs = ms
        guard !timeline.isEmpty, queueIndex >= 0, queueIndex < timeline.count else { return }

        let currentItem = timeline[queueIndex]
        if isPlaying && AudioSentenceTimelineEngine.shouldTriggerSentenceLoop(
            currentTimeMs: ms,
            activeItem: currentItem,
            isLooping: isLoopingSentence
        ) {
            triggerLoopReplayForCurrentSentence(itemEpoch: itemEpoch)
            return
        }

        if let nextIdx = AudioSentenceTimelineEngine.activeIndex(at: ms, in: timeline, hintIndex: queueIndex),
           nextIdx != queueIndex {
            let nextItem = timeline[nextIdx]
            queueIndex = nextIdx
            if activeSentenceId != nextItem.id {
                activeSentenceId = nextItem.id
            }
            if activeParagraphIndex != nextItem.paragraphIndex {
                activeParagraphIndex = nextItem.paragraphIndex
            }
        }
    }

    private func triggerLoopReplayForCurrentSentence(itemEpoch: UInt64) {
        guard !isPerformingLoopPause,
              queueIndex >= 0,
              queueIndex < timeline.count,
              let player else { return }

        transportActionEpoch &+= 1
        let loopActionEpoch = transportActionEpoch
        isPerformingLoopPause = true
        let targetStartMs = timeline[queueIndex].startMs
        player.pause()

        Task { @MainActor [weak self] in
            // Gentle ~350ms breath pause before replaying the looped sentence
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self,
                  self.playerItemEpoch == itemEpoch,
                  self.transportActionEpoch == loopActionEpoch,
                  self.isActive,
                  self.isPlaying else {
                return
            }
            if !self.isLoopingSentence {
                self.isPerformingLoopPause = false
                self.player?.playImmediately(atRate: self.playbackSpeed)
                return
            }
            let seekTime = CMTime(value: Int64(targetStartMs), timescale: 1000)
            self.clock.currentTimeMs = targetStartMs
            self.isSeeking = true
            self.player?.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.playerItemEpoch == itemEpoch,
                          self.transportActionEpoch == loopActionEpoch,
                          self.isActive else { return }
                    self.isSeeking = false
                    self.isPerformingLoopPause = false
                    if self.isPlaying {
                        self.player?.playImmediately(atRate: self.playbackSpeed)
                    }
                    self.updateNowPlayingMetadata()
                }
            }
        }
    }

    private func configureAudioSessionForTrack(traceId: String?) {
        do {
            // Omit `.duckOthers` so iOS Lock Screen & Control Center display MPNowPlayingInfoCenter controls cleanly
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            AppDiagnostics.logger.log(
                .error,
                module: "speech",
                event: "audio_session_failed",
                traceId: traceId,
                fields: AppDiagnostics.errorFields(error, extra: ["step": .string("track_session")])
            )
        }
    }

    private func updateNowPlayingMetadata() {
        guard isActive else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: activeArticleTitle.isEmpty ? "Any Read 精听" : activeArticleTitle,
            MPMediaItemPropertyArtist: activeArticleAuthor,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(clock.currentTimeMs) / 1000.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackSpeed) : 0.0,
        ]
        if clock.durationMs > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = Double(clock.durationMs) / 1000.0
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Synchronizes `MPRemoteCommandCenter` `.isEnabled` flags with `isActive || SpeechService.shared.isQueueActive`.
    public func syncRemoteCommandCenterState() {
        setupRemoteTransportCommandsIfNeeded()
        let enabled = isActive || SpeechService.shared.isQueueActive
        Self.liveStateBox.setActionableTransport(enabled)
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = enabled
        center.pauseCommand.isEnabled = enabled
        center.togglePlayPauseCommand.isEnabled = enabled
        center.nextTrackCommand.isEnabled = enabled
        center.previousTrackCommand.isEnabled = enabled
    }

    /// Registers `MPRemoteCommandCenter` handlers using strictly `nonisolated` closures that hop via `Task { @MainActor in ... }`
    /// so non-main-queue system media callbacks NEVER trigger a Swift 6 `@MainActor` isolation SIGTRAP!
    private func setupRemoteTransportCommandsIfNeeded() {
        guard !didConfigureRemoteCommands else { return }
        didConfigureRemoteCommands = true
        Self.installNonisolatedRemoteCommands()
    }

    nonisolated private static func installNonisolatedRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = false
        center.pauseCommand.isEnabled = false
        center.togglePlayPauseCommand.isEnabled = false
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false

        center.playCommand.addTarget { _ in
            guard liveStateBox.hasActionableTransport() else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let p = AudioTrackPlayer.shared
                if p.isActive {
                    if !p.isPlaying { p.togglePauseResume() }
                } else if SpeechService.shared.isQueueActive && SpeechService.shared.isPaused {
                    SpeechService.shared.togglePauseResume()
                }
            }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            guard liveStateBox.hasActionableTransport() else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let p = AudioTrackPlayer.shared
                if p.isActive {
                    if p.isPlaying { p.togglePauseResume() }
                } else if SpeechService.shared.isQueueActive && !SpeechService.shared.isPaused {
                    SpeechService.shared.togglePauseResume()
                }
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { _ in
            guard liveStateBox.hasActionableTransport() else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let p = AudioTrackPlayer.shared
                if p.isActive {
                    p.togglePauseResume()
                } else if SpeechService.shared.isQueueActive {
                    SpeechService.shared.togglePauseResume()
                }
            }
            return .success
        }
        center.nextTrackCommand.addTarget { _ in
            guard liveStateBox.hasActionableTransport() else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let p = AudioTrackPlayer.shared
                if p.isActive {
                    p.nextSentence()
                } else if SpeechService.shared.isQueueActive {
                    SpeechService.shared.nextSentence()
                }
            }
            return .success
        }
        center.previousTrackCommand.addTarget { _ in
            guard liveStateBox.hasActionableTransport() else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let p = AudioTrackPlayer.shared
                if p.isActive {
                    p.previousSentence()
                } else if SpeechService.shared.isQueueActive {
                    SpeechService.shared.previousSentence()
                }
            }
            return .success
        }
    }

    private nonisolated static func normalizedOrigin(for url: URL) -> (scheme: String, host: String, port: Int)? {
        guard let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let defaultPort = (scheme == "https") ? 443 : 80
        return (scheme, host, url.port ?? defaultPort)
    }

    /// Ensures the owner's `app_session` Bearer token is NEVER sent to external third-party podcast CDNs, untrusted audio URLs, or public plaintext HTTP.
    public nonisolated static func shouldAttachServerBearer(remoteURL: URL, serverBaseURL: String) -> Bool {
        let cleanBase = serverBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleanBase.isEmpty,
              ServerOriginGuard.isTransportAllowed(for: cleanBase),
              let baseURL = URL(string: cleanBase),
              let remoteOrigin = normalizedOrigin(for: remoteURL),
              let serverOrigin = normalizedOrigin(for: baseURL) else {
            return false
        }
        return remoteOrigin == serverOrigin
    }

    nonisolated static func audioBearer(for url: URL, articleId: String, serverBaseURL: String, token: String) -> String {
        let cleanBase = serverBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard ServerOriginGuard.isTransportAllowed(for: cleanBase),
              let base = URL(string: cleanBase),
              let expected = URLComponents(url: base.appendingPathComponent("articles").appendingPathComponent(articleId).appendingPathComponent("audio"), resolvingAgainstBaseURL: false),
              let actual = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = expected.scheme?.lowercased(), ["https", "http"].contains(scheme),
              actual.scheme?.lowercased() == scheme, actual.host?.lowercased() == expected.host?.lowercased(),
              (actual.port ?? (scheme == "https" ? 443 : 80)) == (expected.port ?? (scheme == "https" ? 443 : 80)),
              actual.percentEncodedPath == expected.percentEncodedPath,
              actual.user == nil, actual.password == nil, actual.query == nil else { return "" }
        return token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public nonisolated static func resolveRemoteAudioURL(article: ReadArticle, serverBaseURL: String) -> URL? {
        let rawAudio = article.audioUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawAudio.isEmpty else { return nil }
        if rawAudio.lowercased().hasPrefix("http://") || rawAudio.lowercased().hasPrefix("https://") {
            return URL(string: rawAudio)
        }
        let cleanBase = serverBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleanBase.isEmpty,
              var comps = URLComponents(string: cleanBase),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host,
              !host.isEmpty else {
            return nil
        }
        comps.query = nil
        comps.fragment = nil
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        if rawAudio.hasPrefix("/") {
            // Adapt stored canonical `/v1/...` audio path to any configured `/<prefix>/v1` serverBaseURL (e.g. `/read/v1` or `/subpath/v1`)
            if rawAudio.hasPrefix("/v1/") && basePath.hasSuffix("/v1") {
                comps.path = String(basePath.dropLast("/v1".count)) + rawAudio
            } else {
                comps.path = rawAudio
            }
            return comps.url
        }
        comps.path = basePath + "/" + rawAudio
        return comps.url
    }

    private static func clampSpeed(_ raw: Float) -> Float {
        guard raw.isFinite else { return 1.0 }
        return min(1.5, max(0.6, raw))
    }
}
