import AnyDiagnostics
import AVFoundation
import Foundation

public enum SpeechAccent: String, CaseIterable, Codable, Identifiable, Sendable {
    case us = "en-US"
    case uk = "en-GB"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .us: return "美音 US"
        case .uk: return "英音 UK"
        }
    }
}

public struct SpeechQueueItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let paragraphIndex: Int
    public let sentenceIndex: Int
    public let text: String

    public init(id: String, paragraphIndex: Int, sentenceIndex: Int, text: String) {
        self.id = id
        self.paragraphIndex = paragraphIndex
        self.sentenceIndex = sentenceIndex
        self.text = text
    }
}

/// Pure value-type guard tracking the active `AVSpeechUtterance` object identity + epoch
/// so asynchronous `didFinish` / `didCancel` callbacks from stopped utterances are deterministically rejected.
public struct SpeechUtteranceCallbackGuard: Equatable, Sendable {
    public private(set) var activeUtteranceID: ObjectIdentifier? = nil
    public private(set) var utteranceEpoch: Int = 0

    public init() {}

    @discardableResult
    public mutating func beginNewUtterance(_ utteranceObject: AnyObject) -> (id: ObjectIdentifier, epoch: Int) {
        utteranceEpoch += 1
        let id = ObjectIdentifier(utteranceObject)
        activeUtteranceID = id
        return (id, utteranceEpoch)
    }

    public mutating func clearActiveUtterance() {
        utteranceEpoch += 1
        activeUtteranceID = nil
    }

    public func matchesActive(_ targetID: ObjectIdentifier) -> Bool {
        activeUtteranceID == targetID
    }

    public func matchesAfterDelay(targetID: ObjectIdentifier, capturedEpoch: Int) -> Bool {
        activeUtteranceID == targetID && utteranceEpoch == capturedEpoch
    }
}

@MainActor
public final class SpeechService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    public static let shared = SpeechService()

    public static let speedPresets: [(label: String, rate: Float)] = [
        ("0.8×", 0.40),
        ("1.0×", 0.48),
        ("1.15×", 0.53),
        ("1.3×", 0.58),
    ]

    @Published public var isSpeaking: Bool = false
    @Published public var isPaused: Bool = false
    @Published public var speakingText: String = ""
    @Published public var activeSentenceId: String? = nil
    @Published public var activeParagraphIndex: Int? = nil
    @Published public var queueIndex: Int = 0
    @Published public var queueTotal: Int = 0
    @Published public var currentRate: Float = 0.48
    @Published public var isLoopingSentence: Bool = false

    private let synthesizer = AVSpeechSynthesizer()
    private var queue: [SpeechQueueItem] = []
    private var queueAccent: SpeechAccent = .us
    private var callbackGuard = SpeechUtteranceCallbackGuard()
    private var activeUtteranceID: ObjectIdentifier? { callbackGuard.activeUtteranceID }
    private var utteranceEpoch: Int { callbackGuard.utteranceEpoch }
    private var queueTraceId: String? = nil
    private var shouldResumeAudioTrackAfterSingleWord: Bool = false

    public var isQueueActive: Bool {
        !queue.isEmpty && (isSpeaking || isPaused)
    }

    public var speedDisplayLabel: String {
        Self.speedLabel(for: currentRate)
    }

    public static func speedLabel(for rate: Float) -> String {
        let closest = speedPresets.min(by: { abs($0.rate - rate) < abs($1.rate - rate) })
        return closest?.label ?? "1.0×"
    }

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    public func speak(_ text: String, accent: SpeechAccent = .us, rate: Float = AVSpeechUtteranceDefaultSpeechRate) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        let wasSameSingle = queue.isEmpty && synthesizer.isSpeaking && speakingText == clean
        callbackGuard.clearActiveUtterance()
        queue = []
        queueTraceId = nil
        queueIndex = 0
        queueTotal = 0
        activeSentenceId = nil
        activeParagraphIndex = nil
        isPaused = false
        isLoopingSentence = false

        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
            if wasSameSingle {
                isSpeaking = false
                speakingText = ""
                AudioTrackPlayer.shared.syncRemoteCommandCenterState()
                resumeAudioTrackAfterSingleWordIfNeeded()
                return
            }
        }

        // When looking up a single word/phrase while AudioTrackPlayer is playing, pause AudioTrackPlayer
        // in-place (preserving its exact ms timestamp & active sentence) and auto-resume right after the word finishes!
        if AudioTrackPlayer.shared.isActive && AudioTrackPlayer.shared.isPlaying {
            AudioTrackPlayer.shared.pausePreservingPositionIfPlaying()
            shouldResumeAudioTrackAfterSingleWord = true
        } else if !AudioTrackPlayer.shared.isActive {
            shouldResumeAudioTrackAfterSingleWord = false
        }

        configureAudioSession(traceId: nil, preserveLockScreenControls: AudioTrackPlayer.shared.isActive)
        currentRate = max(0.35, min(0.60, rate))
        let utterance = makeUtterance(text: clean, accent: accent, rate: currentRate)
        speakingText = clean
        isSpeaking = true
        AudioTrackPlayer.shared.syncRemoteCommandCenterState()
        AppDiagnostics.logger.log(
            .debug,
            module: "speech",
            event: "single_started",
            fields: [
                "accent": .string(accent.rawValue),
                "rate_x100": .integer(Int64((currentRate * 100).rounded())),
                "text_chars": .integer(Int64(clean.count)),
            ]
        )
        callbackGuard.beginNewUtterance(utterance)
        synthesizer.speak(utterance)
    }

    public func speakQueue(items: [SpeechQueueItem], startIndex: Int = 0, accent: SpeechAccent = .us, rate: Float = 0.48) {
        guard !items.isEmpty else { return }
        shouldResumeAudioTrackAfterSingleWord = false
        AudioTrackPlayer.shared.stop()
        let clampedStart = max(0, min(items.count - 1, startIndex))
        let trace = AppDiagnostics.newTraceId()
        queue = items
        queueTraceId = trace
        queueAccent = accent
        currentRate = max(0.35, min(0.60, rate))
        queueTotal = items.count
        AppDiagnostics.logger.log(
            .info,
            module: "speech",
            event: "queue_started",
            traceId: trace,
            fields: [
                "item_count": .integer(Int64(items.count)),
                "start_index": .integer(Int64(clampedStart)),
                "accent": .string(accent.rawValue),
                "rate_x100": .integer(Int64((currentRate * 100).rounded())),
            ]
        )
        playQueueItem(at: clampedStart)
    }

    public func togglePauseResume() {
        guard isQueueActive else { return }
        if isPaused {
            if synthesizer.isPaused {
                synthesizer.continueSpeaking()
                isPaused = false
                isSpeaking = true
            } else {
                playQueueItem(at: queueIndex)
            }
            AppDiagnostics.logger.log(
                .debug,
                module: "speech",
                event: "queue_resumed",
                traceId: queueTraceId,
                fields: [
                    "index": .integer(Int64(queueIndex)),
                    "item_count": .integer(Int64(queueTotal)),
                ]
            )
        } else if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
            isPaused = true
            isSpeaking = false
            AppDiagnostics.logger.log(
                .debug,
                module: "speech",
                event: "queue_paused",
                traceId: queueTraceId,
                fields: [
                    "index": .integer(Int64(queueIndex)),
                    "item_count": .integer(Int64(queueTotal)),
                ]
            )
        }
    }

    public func nextSentence() {
        guard !queue.isEmpty else { return }
        let next = queueIndex + 1
        if next < queue.count {
            playQueueItem(at: next)
        } else {
            stop(completedNaturally: true)
        }
    }

    public func previousSentence() {
        guard !queue.isEmpty else { return }
        let prev = max(0, queueIndex - 1)
        playQueueItem(at: prev)
    }

    public func cycleSpeed() -> Float {
        let curIdx = Self.speedPresets.enumerated().min(by: { abs($0.element.rate - currentRate) < abs($1.element.rate - currentRate) })?.offset ?? 1
        let nextPreset = Self.speedPresets[(curIdx + 1) % Self.speedPresets.count]
        currentRate = nextPreset.rate
        AppDiagnostics.logger.log(
            .debug,
            module: "speech",
            event: "speed_cycled",
            traceId: queueTraceId,
            fields: [
                "rate_x100": .integer(Int64((currentRate * 100).rounded())),
                "queue_active": .bool(isQueueActive),
            ]
        )
        if isQueueActive && !isPaused {
            playQueueItem(at: queueIndex)
        }
        return currentRate
    }

    @discardableResult
    public func toggleSentenceLoop() -> Bool {
        isLoopingSentence.toggle()
        AppDiagnostics.logger.log(
            .debug,
            module: "speech",
            event: "loop_toggled",
            traceId: queueTraceId,
            fields: [
                "enabled": .bool(isLoopingSentence),
                "queue_active": .bool(isQueueActive),
            ]
        )
        return isLoopingSentence
    }

    public func stop() {
        stop(completedNaturally: false, resumePausedAudioTrack: true)
    }

    public func stop(resumePausedAudioTrack: Bool) {
        stop(completedNaturally: false, resumePausedAudioTrack: resumePausedAudioTrack)
    }

    private func resumeAudioTrackAfterSingleWordIfNeeded() {
        guard shouldResumeAudioTrackAfterSingleWord else { return }
        shouldResumeAudioTrackAfterSingleWord = false
        if AudioTrackPlayer.shared.isActive && !AudioTrackPlayer.shared.isPlaying {
            AudioTrackPlayer.shared.togglePauseResume()
        }
    }

    private func stop(completedNaturally: Bool, resumePausedAudioTrack: Bool = true) {
        let hadQueue = !queue.isEmpty && (isSpeaking || isPaused)
        let prevIndex = queueIndex
        let prevTotal = queueTotal
        let prevTrace = queueTraceId

        callbackGuard.clearActiveUtterance()
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        queue = []
        queueTraceId = nil
        queueIndex = 0
        queueTotal = 0
        activeSentenceId = nil
        activeParagraphIndex = nil
        isSpeaking = false
        isPaused = false
        isLoopingSentence = false
        speakingText = ""

        if resumePausedAudioTrack && !hadQueue {
            resumeAudioTrackAfterSingleWordIfNeeded()
        } else if !resumePausedAudioTrack {
            shouldResumeAudioTrackAfterSingleWord = false
        }
        AudioTrackPlayer.shared.syncRemoteCommandCenterState()

        if completedNaturally && prevTotal > 0 {
            AppDiagnostics.logger.log(
                .info,
                module: "speech",
                event: "queue_completed",
                traceId: prevTrace,
                fields: ["item_count": .integer(Int64(prevTotal))]
            )
        } else if hadQueue {
            AppDiagnostics.logger.log(
                .debug,
                module: "speech",
                event: "queue_stopped",
                traceId: prevTrace,
                fields: [
                    "index": .integer(Int64(prevIndex)),
                    "item_count": .integer(Int64(prevTotal)),
                ]
            )
        }
    }

    private func playQueueItem(at idx: Int) {
        guard idx >= 0, idx < queue.count else {
            stop(completedNaturally: false)
            return
        }
        callbackGuard.clearActiveUtterance()
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let item = queue[idx]
        queueIndex = idx
        activeSentenceId = item.id
        activeParagraphIndex = item.paragraphIndex
        speakingText = item.text
        isPaused = false
        isSpeaking = true
        AudioTrackPlayer.shared.syncRemoteCommandCenterState()

        configureAudioSession(traceId: queueTraceId)
        let utterance = makeUtterance(text: item.text, accent: queueAccent, rate: currentRate)
        callbackGuard.beginNewUtterance(utterance)
        synthesizer.speak(utterance)
    }

    private func configureAudioSession(traceId: String?, preserveLockScreenControls: Bool = false) {
        do {
            let opts: AVAudioSession.CategoryOptions = preserveLockScreenControls ? [] : [.duckOthers]
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: opts)
        } catch {
            AppDiagnostics.logger.log(
                .error,
                module: "speech",
                event: "audio_session_failed",
                traceId: traceId,
                fields: AppDiagnostics.errorFields(error, extra: ["step": .string("set_category")])
            )
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            AppDiagnostics.logger.log(
                .error,
                module: "speech",
                event: "audio_session_failed",
                traceId: traceId,
                fields: AppDiagnostics.errorFields(error, extra: ["step": .string("set_active")])
            )
        }
    }

    private func makeUtterance(text: String, accent: SpeechAccent, rate: Float) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: accent.rawValue)
        utterance.rate = max(0.35, min(0.60, rate))
        utterance.pitchMultiplier = 1.0
        utterance.postUtteranceDelay = 0.14
        return utterance
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let targetID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtteranceID == targetID, self.callbackGuard.matchesActive(targetID) else { return }
            let currentEpoch = self.utteranceEpoch
            if !self.queue.isEmpty {
                if self.isLoopingSentence && !self.isPaused {
                    try? await Task.sleep(nanoseconds: 380_000_000)
                    guard self.callbackGuard.matchesAfterDelay(targetID: targetID, capturedEpoch: currentEpoch),
                          !self.isPaused,
                          !self.queue.isEmpty else {
                        return
                    }
                    if self.isLoopingSentence {
                        self.playQueueItem(at: self.queueIndex)
                        return
                    }
                }
                guard self.callbackGuard.matchesAfterDelay(targetID: targetID, capturedEpoch: currentEpoch) else { return }
                let nextIdx = self.queueIndex + 1
                if nextIdx < self.queue.count {
                    self.playQueueItem(at: nextIdx)
                } else {
                    self.stop(completedNaturally: true)
                }
            } else {
                self.callbackGuard.clearActiveUtterance()
                self.isSpeaking = false
                self.isPaused = false
                self.speakingText = ""
                self.activeSentenceId = nil
                self.activeParagraphIndex = nil
                AudioTrackPlayer.shared.syncRemoteCommandCenterState()
                self.resumeAudioTrackAfterSingleWordIfNeeded()
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let targetID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtteranceID == targetID, self.callbackGuard.matchesActive(targetID) else { return }
            if self.queue.isEmpty {
                self.callbackGuard.clearActiveUtterance()
                self.isSpeaking = false
                self.isPaused = false
                self.speakingText = ""
                AudioTrackPlayer.shared.syncRemoteCommandCenterState()
                self.resumeAudioTrackAfterSingleWordIfNeeded()
            }
        }
    }
}
