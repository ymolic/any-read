import AnyDiagnostics
import SwiftUI

private struct PopoverHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 186
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct PopoverHeightTrackerModifier: ViewModifier {
    let onHeightChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                onHeightChange(newHeight)
            }
        } else {
            content
                .background(
                    GeometryReader { cardGeo in
                        Color.clear
                            .preference(key: PopoverHeightKey.self, value: cardGeo.size.height)
                            .onAppear { onHeightChange(cardGeo.size.height) }
                            .onChange(of: cardGeo.size.height) { newHeight in
                                onHeightChange(newHeight)
                            }
                    }
                )
                .onPreferenceChange(PopoverHeightKey.self) { newHeight in
                    onHeightChange(newHeight)
                }
        }
    }
}

private struct ReaderScrollMetrics: Equatable {
    let minY: CGFloat
    let contentHeight: CGFloat
}

private struct ReaderScrollMetricsKey: PreferenceKey {
    static let defaultValue = ReaderScrollMetrics(minY: 0, contentHeight: 1)
    static func reduce(value: inout ReaderScrollMetrics, nextValue: () -> ReaderScrollMetrics) {
        value = nextValue()
    }
}

/// Lightweight scroll-progress tracker detached from `ReaderView.body` view invalidation.
/// Tracks reading progress for auto-dismissing the resume banner and debounced persistence without causing scroll hitches.
@MainActor
public final class ReaderScrollProgressModel {
    public var latestProgress: Double = 0
    public var lastPersistedProgress: Double = 0
    public private(set) var manualUnreadOverride: Bool = false
    private var didAutoDismissResume: Bool = false
    private var persistTask: Task<Void, Never>?

    public init(initialProgress: Double = 0) {
        let clamped = initialProgress.isFinite ? min(1.0, max(0.0, initialProgress)) : 0
        self.latestProgress = clamped
        self.lastPersistedProgress = clamped
    }

    public func update(
        progress raw: Double,
        paragraphCount: Int,
        onAutoDismissResume: () -> Void,
        onPersist: @escaping @MainActor (Double, Int) -> Void
    ) {
        guard raw.isFinite else { return }
        let clamped = min(1.0, max(0.0, raw))

        if manualUnreadOverride {
            if clamped <= 0.20 {
                manualUnreadOverride = false
            } else {
                return
            }
        }

        latestProgress = clamped

        if clamped >= 0.22 && !didAutoDismissResume {
            didAutoDismissResume = true
            onAutoDismissResume()
        }

        // Debounce store + disk + remote persistence until scrolling settles (eliminates mid-scroll hitches).
        if clamped - lastPersistedProgress >= 0.05 || (clamped >= 0.96 && lastPersistedProgress < 0.99) {
            persistTask?.cancel()
            let targetProgress = clamped
            let estPara = min(max(0, paragraphCount - 1), max(0, Int(targetProgress * Double(max(1, paragraphCount)))))
            persistTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled, let self, !self.manualUnreadOverride else { return }
                self.lastPersistedProgress = max(self.lastPersistedProgress, targetProgress)
                onPersist(targetProgress, estPara)
            }
        }
    }

    public func flushPendingPersist(paragraphCount: Int, onPersist: @MainActor (Double, Int) -> Void) {
        persistTask?.cancel()
        persistTask = nil
        guard !manualUnreadOverride else { return }
        let target = latestProgress
        guard target > lastPersistedProgress + 0.02 || (target >= 0.96 && lastPersistedProgress < 0.99) else { return }
        lastPersistedProgress = max(lastPersistedProgress, target)
        let estPara = min(max(0, paragraphCount - 1), max(0, Int(target * Double(max(1, paragraphCount)))))
        onPersist(target, estPara)
    }

    public func markCompleted() {
        persistTask?.cancel()
        persistTask = nil
        manualUnreadOverride = false
        latestProgress = 1.0
        lastPersistedProgress = 1.0
    }

    public func resetUnread() {
        persistTask?.cancel()
        persistTask = nil
        manualUnreadOverride = true
        latestProgress = 0.0
        lastPersistedProgress = 0.0
    }
}

private struct GlobalTapAnchorModifier: ViewModifier {
    let onTap: (CGRect) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.onTapGesture(coordinateSpace: .global) { pt in
                onTap(CGRect(x: pt.x - 24, y: pt.y - 16, width: 48, height: 32))
            }
        } else {
            content.onTapGesture {
                onTap(.zero)
            }
        }
    }
}

private struct PendingReaderJump: Equatable {
    let id: UUID
    let paragraphIndex: Int
    let phraseSelection: LookupSelection?

    init(paragraphIndex: Int, phraseSelection: LookupSelection? = nil) {
        self.id = UUID()
        self.paragraphIndex = paragraphIndex
        self.phraseSelection = phraseSelection
    }
}

private enum PendingAudioModalAction: Equatable {
    case pickPhotoVideo
    case pickAudioDocument
    case synthesizeDeepgram
    case playTrack
    case realignTrack
    case deleteTrack
}

public struct ReaderView: View {
    public let initialArticle: ReadArticle
    public let initialJumpParagraphIndex: Int?
    public let initialJumpSentenceText: String?
    private let initialOriginBucketKey: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared
    @ObservedObject private var trackPlayer = AudioTrackPlayer.shared
    @StateObject private var audioPipeline = ArticleAudioPipelineCoordinator()

    @State private var article: ReadArticle
    @State private var isLoadingBody: Bool = false
    @State private var showBilingual: Bool = false
    @State private var showAppearanceSheet: Bool = false
    @State private var showToolsSheet: Bool = false
    @State private var showVideoPickerSheet: Bool = false
    @State private var showAudioDocumentPickerSheet: Bool = false
    @State private var showSpeechSettingsSheet: Bool = false
    @State private var preferSystemTTS: Bool = false
    @State private var pendingPostToolsAudioAction: PendingAudioModalAction? = nil
    @State private var activeSelection: LookupSelection? = nil
    @State private var lastSelectionSnapshot: LookupSelection? = nil
    @State private var showDetailSheet: Bool = false
    @State private var detailAutoStartAI: Bool = false
    @State private var popoverHeight: CGFloat = 186
    @State private var phraseCache: [String: [DetectedPhraseSpan]] = [:]
    // Intentionally `@State` (not `@StateObject`) so `ReaderView.body` does NOT subscribe to scroll ticks!
    @State private var scrollProgressModel = ReaderScrollProgressModel()
    @State private var initialSavedProgress: Double = 0
    @State private var initialSavedParagraph: Int = 0
    @State private var dismissedResumeBanner: Bool = false
    @State private var queuedToolsJump: PendingReaderJump? = nil
    @State private var activeJumpRequest: PendingReaderJump? = nil
    @State private var queuedScopedReviewItems: [VocabItem]? = nil
    @State private var scopedReviewItems: [VocabItem] = []
    @State private var showScopedReviewSheet: Bool = false
    @State private var highlightedJumpParagraph: Int? = nil
    @State private var didPerformInitialJump: Bool = false
    @State private var dismissedPlaybackError: String? = nil
    @State private var lastManualScrollAt: Double = -100
    @State private var sessionTraceId: String = AppDiagnostics.newTraceId()
    @State private var sessionOpenedAt: Double = AppDiagnostics.nowMonotonic()
    @State private var sessionLookupCount: Int = 0

    public init(
        article: ReadArticle,
        initialJumpParagraphIndex: Int? = nil,
        initialJumpSentenceText: String? = nil
    ) {
        self.initialArticle = article
        self.initialJumpParagraphIndex = initialJumpParagraphIndex
        self.initialJumpSentenceText = initialJumpSentenceText
        self.initialOriginBucketKey = ReadLibraryStore.shared.activeOriginBucketKey
        self._article = State(initialValue: article)
        self._showBilingual = State(initialValue: ReadLibraryStore.shared.preferences.showBilingualDefault)
        self._scrollProgressModel = State(initialValue: ReaderScrollProgressModel(initialProgress: article.readProgress))
        self._initialSavedProgress = State(initialValue: article.readProgress)
        self._initialSavedParagraph = State(initialValue: article.lastParagraphIndex)
        self._dismissedResumeBanner = State(initialValue: initialJumpParagraphIndex != nil || (initialJumpSentenceText?.isEmpty == false))
    }

    public var body: some View {
        GeometryReader { containerGeo in
            let containerFrame = containerGeo.frame(in: .global)

            ZStack(alignment: .top) {
                let pageBg = AppTheme.readerPageBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                pageBg.ignoresSafeArea()

                // Full-bleed vertical reader scroll area with native right-side scrollbar & live progress tracking
                readerScrollArea(containerMinY: containerFrame.minY, viewportHeight: containerGeo.size.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Full-bleed edge scrims extending cleanly into BOTH top Dynamic Island & bottom Home Indicator safe areas
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: [
                            .init(color: pageBg, location: 0.0),
                            .init(color: pageBg, location: 0.78),
                            .init(color: pageBg.opacity(0.0), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: max(84, (containerGeo.safeAreaInsets.top.isFinite ? containerGeo.safeAreaInsets.top : 0) + 82))

                    Spacer()

                    if activeSelection == nil {
                        LinearGradient(
                            stops: [
                                .init(color: pageBg.opacity(0.0), location: 0.0),
                                .init(color: pageBg.opacity(0.96), location: 0.44),
                                .init(color: pageBg, location: 0.65),
                                .init(color: pageBg, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: max(108, (containerGeo.safeAreaInsets.bottom.isFinite ? containerGeo.safeAreaInsets.bottom : 0) + 104))
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)

                // Clean top floating bar (native right-side scrollbar handles reading position)
                readerTopBar

                // Floating unified Liquid Glass reading pill when no popover is open
                if activeSelection == nil {
                    let safeBarContainerWidth = containerGeo.size.width.isFinite ? containerGeo.size.width : 390
                    VStack {
                        Spacer()
                        floatingControlBar(containerWidth: safeBarContainerWidth)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                    }
                    .transition(.opacity)
                }

                // In-place anchored floating lookup popover (untouched per user preference; zero scroll shift)
                if let currentSelection = activeSelection {
                    let selBinding = makeSelectionBinding(fallback: currentSelection)
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture {
                            AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                                activeSelection = nil
                            }
                        }

                    let rawBottomInset = containerGeo.safeAreaInsets.bottom.isFinite ? max(0, containerGeo.safeAreaInsets.bottom) : 0
                    let safeBottomInset = max(24, rawBottomInset + 16)
                    let yPos = computePopoverTopY(
                        anchorGlobal: selBinding.wrappedValue.anchorRect,
                        containerGlobal: containerFrame,
                        cardHeight: popoverHeight,
                        safeBottomInset: safeBottomInset
                    )
                    let safeContainerWidth = containerGeo.size.width.isFinite ? containerGeo.size.width : 390
                    let cardWidth = max(120, min(safeContainerWidth - 28, 420))
                    let xPos = computePopoverOffsetX(
                        anchorGlobal: selBinding.wrappedValue.anchorRect,
                        containerGlobal: containerFrame,
                        cardWidth: cardWidth
                    )

                    AnchoredLookupPopover(
                        article: article,
                        selection: selBinding,
                        onDismiss: {
                            AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) { activeSelection = nil }
                        },
                        onOpenDetail: { autoAI in
                            detailAutoStartAI = autoAI
                            showDetailSheet = true
                        },
                        onPlaySentenceAudio: hasPlayableAudioTrack ? { sentenceId, paraIdx in
                            AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) { activeSelection = nil }
                            preferSystemTTS = false
                            startAudioTrackPlayback(fromParagraph: paraIdx, sentenceId: sentenceId)
                        } : nil
                    )
                    .frame(maxWidth: cardWidth)
                    .modifier(PopoverHeightTrackerModifier { h in
                        if h.isFinite && h > 60 && abs(popoverHeight - h) > 0.5 {
                            popoverHeight = h
                        }
                    })
                    .offset(x: xPos, y: yPos)
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                    .zIndex(30)
                }
            }
            .onChange(of: containerGeo.size) { _ in
                if activeSelection != nil {
                    activeSelection?.anchorRect = .zero
                }
            }
        }
        .compatibleHiddenNavBar()
        .background {
            NavigationBackButtonMinimalizer()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: activeSelection) { next in
            if let next {
                lastSelectionSnapshot = next
            } else {
                popoverHeight = 186
            }
        }
        .onChange(of: store.activeSessionResetToken) { _ in
            if !article.isLocalOnly && store.activeOriginBucketKey != initialOriginBucketKey {
                activeSelection = nil
                showDetailSheet = false
                showToolsSheet = false
                showAppearanceSheet = false
                audioPipeline.cancelCurrentPipeline()
                speech.stop()
                if trackPlayer.isPlayingArticle(article.id) {
                    trackPlayer.stop()
                }
                dismiss()
            }
        }
        .sheet(isPresented: $showAppearanceSheet) {
            ReaderTypographySheet()
        }
        .sheet(isPresented: $showDetailSheet) {
            if let snapshot = activeSelection ?? lastSelectionSnapshot {
                LookupDetailSheet(
                    article: article,
                    selection: makeSelectionBinding(fallback: snapshot),
                    autoStartAI: detailAutoStartAI
                )
            }
        }
        .sheet(isPresented: $showToolsSheet, onDismiss: {
            if let jump = queuedToolsJump {
                queuedToolsJump = nil
                activeJumpRequest = jump
            } else if let reviewItems = queuedScopedReviewItems, !reviewItems.isEmpty {
                scopedReviewItems = reviewItems
                queuedScopedReviewItems = nil
                speech.stop()
                trackPlayer.stop()
                showScopedReviewSheet = true
            } else if let audioAction = pendingPostToolsAudioAction {
                pendingPostToolsAudioAction = nil
                handleAudioModalAction(audioAction)
            }
        }) {
            ReaderToolsSheet(
                article: article,
                phraseCache: phraseCache,
                onJumpToParagraph: { idx in
                    queuedToolsJump = PendingReaderJump(paragraphIndex: idx, phraseSelection: nil)
                },
                onJumpToPhrase: { pIdx, sent, ph in
                    let tokens = LocalDictionaryEngine.tokenizeWords(sent.text)
                    let matchingTokens = tokens.enumerated().filter { NSIntersectionRange($0.element.nsRange, ph.nsRange).length > 0 }
                    let startIdx = matchingTokens.first?.offset ?? 0
                    let endIdx = matchingTokens.last?.offset ?? startIdx
                    let sel: LookupSelection?
                    if pIdx < article.paragraphs.count {
                        sel = LookupSelection(
                            paragraphIndex: pIdx,
                            sentenceIndex: sent.index,
                            paragraph: article.paragraphs[pIdx],
                            sentence: sent,
                            activeScope: .phrase,
                            wordTokens: tokens,
                            selectedStartTokenIndex: startIdx,
                            selectedEndTokenIndex: endIdx,
                            matchedPhrase: ph,
                            anchorRect: .zero
                        )
                    } else {
                        sel = nil
                    }
                    queuedToolsJump = PendingReaderJump(paragraphIndex: pIdx, phraseSelection: sel)
                },
                onStartScopedReview: { items in
                    queuedScopedReviewItems = items
                },
                onPickVideoForAudio: { pendingPostToolsAudioAction = .pickPhotoVideo },
                onPickFileForAudio: { pendingPostToolsAudioAction = .pickAudioDocument },
                onSynthesizeNeuralAudio: { pendingPostToolsAudioAction = .synthesizeDeepgram },
                onPlayAudioTrack: { pendingPostToolsAudioAction = .playTrack },
                onRealignAudioTrack: { pendingPostToolsAudioAction = .realignTrack },
                onDeleteAudioTrack: { pendingPostToolsAudioAction = .deleteTrack }
            )
        }
        .sheet(isPresented: $showScopedReviewSheet) {
            VocabReviewSheet(items: scopedReviewItems, isScopedSession: true)
        }
        .sheet(isPresented: $showVideoPickerSheet) {
            VideoLibraryPickerSheet { tempMediaURL in
                audioPipeline.runOriginalAudioBinding(
                    temporaryPickedMediaURL: tempMediaURL,
                    article: article,
                    store: store
                ) { updated in
                    article = updated
                    preferSystemTTS = false
                    Task { _ = await rebuildPhraseCache(for: updated, traceId: sessionTraceId) }
                }
            }
        }
        .sheet(isPresented: $showAudioDocumentPickerSheet) {
            AudioFileDocumentPickerSheet { tempMediaURL in
                audioPipeline.runOriginalAudioBinding(
                    temporaryPickedMediaURL: tempMediaURL,
                    article: article,
                    store: store
                ) { updated in
                    article = updated
                    preferSystemTTS = false
                    Task { _ = await rebuildPhraseCache(for: updated, traceId: sessionTraceId) }
                }
            }
        }
        .sheet(isPresented: $showSpeechSettingsSheet) {
            CompatibleNavigationContainer {
                SpeechAudioSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("完成") { showSpeechSettingsSheet = false }
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    }
            }
        }
        .task(id: initialArticle.id) {
            await loadDetailAndBuildPhraseCache()
        }
        .onDisappear {
            audioPipeline.cancelCurrentPipeline()
            speech.stop()
            if trackPlayer.isPlayingArticle(article.id) {
                trackPlayer.stop()
            }
            let sameOriginStillActive = article.isLocalOnly || store.activeOriginBucketKey == initialOriginBucketKey
            if sameOriginStillActive {
                scrollProgressModel.flushPendingPersist(paragraphCount: article.paragraphs.count) { progress, paraIdx in
                    store.updateReadProgress(articleId: article.id, progress: progress, lastParagraphIndex: paraIdx, traceId: sessionTraceId)
                    article.readProgress = max(article.readProgress, progress)
                }
            }
            AppDiagnostics.logger.log(
                .info,
                module: "reader",
                event: "session_closed",
                traceId: sessionTraceId,
                fields: [
                    "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                    "dwell_ms": .integer(AppDiagnostics.elapsedMS(since: sessionOpenedAt)),
                    "progress_pct": .integer(Int64((article.readProgress * 100).rounded())),
                    "lookup_count": .integer(Int64(sessionLookupCount)),
                ]
            )
        }
    }

    private func makeSelectionBinding(fallback: LookupSelection) -> Binding<LookupSelection> {
        Binding(
            get: { activeSelection ?? lastSelectionSnapshot ?? fallback },
            set: { newValue in
                lastSelectionSnapshot = newValue
                if activeSelection != nil {
                    activeSelection = newValue
                }
            }
        )
    }

    private func computePopoverTopY(
        anchorGlobal: CGRect,
        containerGlobal: CGRect,
        cardHeight: CGFloat,
        safeBottomInset: CGFloat
    ) -> CGFloat {
        let h = containerGlobal.height
        let marginTop: CGFloat = 68
        let maxTopY = max(marginTop, h - cardHeight - safeBottomInset)
        let gap: CGFloat = 6

        guard anchorGlobal != .zero, anchorGlobal.height > 0 else {
            return max(marginTop, min(maxTopY, (h - cardHeight) * 0.48))
        }

        let localTop = anchorGlobal.minY - containerGlobal.minY
        let localBottom = anchorGlobal.maxY - containerGlobal.minY

        let belowY = localBottom + gap
        if belowY + cardHeight <= h - safeBottomInset {
            return max(marginTop, min(maxTopY, belowY))
        }

        let aboveY = localTop - cardHeight - gap
        if aboveY >= marginTop {
            return min(maxTopY, aboveY)
        }

        return max(marginTop, min(maxTopY, belowY))
    }

    private func computePopoverOffsetX(
        anchorGlobal: CGRect,
        containerGlobal: CGRect,
        cardWidth: CGFloat
    ) -> CGFloat {
        guard anchorGlobal != .zero else { return 0 }
        return Self.computePopoverHorizontalOffset(
            anchorMidX: anchorGlobal.midX,
            anchorWidth: anchorGlobal.width,
            containerMinX: containerGlobal.minX,
            containerWidth: containerGlobal.width,
            cardWidth: cardWidth,
            sideMargin: 20
        )
    }

    public nonisolated static func computePopoverHorizontalOffset(
        anchorMidX: CGFloat,
        anchorWidth: CGFloat = 48,
        containerMinX: CGFloat,
        containerWidth: CGFloat,
        cardWidth: CGFloat,
        sideMargin: CGFloat = 20
    ) -> CGFloat {
        guard containerWidth.isFinite, cardWidth.isFinite, containerWidth > 460, anchorWidth > 0 else {
            return 0
        }
        let localMidX = anchorMidX - containerMinX
        let desiredOffset = localMidX - containerWidth * 0.5
        let maxShift = max(0, (containerWidth - cardWidth) * 0.5 - sideMargin)
        return min(maxShift, max(-maxShift, desiredOffset))
    }

    private var readerTopBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .background { TouchShieldView().clipShape(Circle()) }
            .adaptiveGlass(in: Circle())
            .accessibilityLabel("返回")
            .accessibilityIdentifier("reader.backButton")

            Spacer()

            HStack(spacing: 2) {
                Button {
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) { showBilingual.toggle() }
                    AppDiagnostics.logger.log(
                        .debug,
                        module: "reader",
                        event: "bilingual_toggled",
                        traceId: sessionTraceId,
                        fields: ["enabled": .bool(showBilingual), "source": .string("top_bar")]
                    )
                } label: {
                    Text(showBilingual ? "双语" : "纯英")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.bilingualToggle")

                Button {
                    AppHaptics.impactLight()
                    Task {
                        await store.toggleStar(articleId: article.id)
                        if let updated = store.articles.first(where: { $0.id == article.id }) {
                            article.isStarred = updated.isStarred
                        }
                    }
                } label: {
                    Image(systemName: article.isStarred ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(article.isStarred ? AppTheme.warmHighlight : .primary)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(article.isStarred ? "取消收藏" : "收藏文章")
                .accessibilityIdentifier("reader.starButton")

                Menu {
                    readerAudioMenuItems
                } label: {
                    Image(systemName: hasPlayableAudioTrack ? "waveform.circle.fill" : "waveform")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(hasPlayableAudioTrack ? AppTheme.warmHighlight : .primary)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("原声与音轨")
                .accessibilityIdentifier("reader.audioMenuButton")
            }
            .padding(.leading, 4)
            .padding(.trailing, 5)
            .background { TouchShieldView().clipShape(Capsule(style: .continuous)) }
            .adaptiveGlass(in: Capsule(style: .continuous))
        }
        .padding(.horizontal, AppTheme.isPad ? 24 : 16)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }

    private func readerScrollArea(containerMinY: CGFloat, viewportHeight: CGFloat) -> some View {
        ScrollViewReader { scrollProxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 30) {
                    articleHeader

                    if audioPipeline.isRunning || audioPipeline.bannerFeedback != nil || activeTrackPlaybackErrorMessage != nil {
                        audioPipelineStatusCard
                    }

                    if shouldShowResumeBanner {
                        resumeReadingBanner(scrollProxy: scrollProxy)
                    }

                    if isLoadingBody && article.paragraphs.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 52)
                    } else {
                        // Use Int index as ForEach's own identity (no mismatched inner `.id(...)`) so
                        // ScrollViewReader.scrollTo(idx) reliably jumps to off-screen LazyVStack rows.
                        ForEach(article.paragraphs.indices, id: \.self) { pIdx in
                            paragraphBlock(paragraph: article.paragraphs[pIdx], index: pIdx)
                        }
                    }

                    if !article.paragraphs.isEmpty {
                        let isReadCompleted = article.readProgress >= 0.98
                        Button {
                            if isReadCompleted {
                                AppHaptics.selection()
                                scrollProgressModel.resetUnread()
                                article.readProgress = 0.0
                                article.lastParagraphIndex = 0
                                store.updateReadProgress(
                                    articleId: article.id,
                                    progress: 0.0,
                                    lastParagraphIndex: 0,
                                    allowDecrease: true,
                                    traceId: sessionTraceId
                                )
                                AppDiagnostics.logger.log(
                                    .info,
                                    module: "reader",
                                    event: "mark_unread",
                                    traceId: sessionTraceId,
                                    fields: [
                                        "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                                        "para_count": .integer(Int64(article.paragraphs.count)),
                                    ]
                                )
                            } else {
                                AppHaptics.success()
                                scrollProgressModel.markCompleted()
                                article.readProgress = 1.0
                                let lastIdx = max(0, article.paragraphs.count - 1)
                                article.lastParagraphIndex = lastIdx
                                store.updateReadProgress(
                                    articleId: article.id,
                                    progress: 1.0,
                                    lastParagraphIndex: lastIdx,
                                    allowDecrease: true,
                                    traceId: sessionTraceId
                                )
                                AppDiagnostics.logger.log(
                                    .info,
                                    module: "reader",
                                    event: "mark_completed",
                                    traceId: sessionTraceId,
                                    fields: [
                                        "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                                        "para_count": .integer(Int64(article.paragraphs.count)),
                                    ]
                                )
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: isReadCompleted ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 14))
                                Text(isReadCompleted ? "已读完" : "标记已读")
                                    .font(.system(size: 13.5, weight: .medium))
                            }
                            .foregroundStyle(isReadCompleted ? .primary : .secondary)
                            .padding(.horizontal, 18)
                            .frame(minHeight: 40)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                        .accessibilityIdentifier("reader.markReadButton")
                    }
                }
                .frame(maxWidth: 660, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, AppTheme.isPad ? 36 : 22)
                .padding(.top, Self.usesContentMarginsTopInset ? 10 : 74)
                .padding(.bottom, 136)
                .modifier(LegacyScrollMetricsReporter(containerMinY: containerMinY))
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { _ in
                        lastManualScrollAt = AppDiagnostics.nowMonotonic()
                    }
            )
            .modifier(ReaderTopContentMarginModifier())
            .modifier(NativeScrollProgressTracker(onProgress: { p in
                updateLiveProgress(p)
            }))
            .onChange(of: activeJumpRequest) { request in
                guard let req = request else { return }
                let idx = max(0, min(article.paragraphs.count - 1, req.paragraphIndex))
                guard idx < article.paragraphs.count else {
                    activeJumpRequest = nil
                    return
                }
                dismissedResumeBanner = true
                activeSelection = nil
                highlightedJumpParagraph = idx
                let jumpAnchor: UnitPoint = Self.usesContentMarginsTopInset ? .top : UnitPoint(x: 0.5, y: 0.14)
                AppDiagnostics.logger.log(
                    .debug,
                    module: "reader",
                    event: "index_jump",
                    traceId: sessionTraceId,
                    fields: [
                        "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                        "target_index": .integer(Int64(idx)),
                        "para_count": .integer(Int64(article.paragraphs.count)),
                        "has_phrase": .bool(req.phraseSelection != nil),
                    ]
                )

                // Multi-hop LazyVStack-safe jump: hop 1 materializes target neighborhood,
                // hop 2/3 settle exact top alignment after TextKit measures real paragraph heights.
                Task { @MainActor in
                    AppMotion.animate(.easeInOut(duration: 0.24), reduceMotion: reduceMotion) {
                        scrollProxy.scrollTo(idx, anchor: jumpAnchor)
                    }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    AppMotion.animate(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                        scrollProxy.scrollTo(idx, anchor: jumpAnchor)
                    }
                    if idx >= 4 {
                        try? await Task.sleep(nanoseconds: 180_000_000)
                        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                            scrollProxy.scrollTo(idx, anchor: jumpAnchor)
                        }
                    }
                    if let sel = req.phraseSelection {
                        try? await Task.sleep(nanoseconds: 140_000_000)
                        handleSelection(sel)
                    }
                    activeJumpRequest = nil
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if highlightedJumpParagraph == idx {
                        AppMotion.animate(.easeOut(duration: 0.25), reduceMotion: reduceMotion) {
                            highlightedJumpParagraph = nil
                        }
                    }
                }
            }
            .onChange(of: speech.activeParagraphIndex) { activeIdx in
                guard let idx = activeIdx,
                      speech.isQueueActive,
                      shouldAllowAudioAutoScroll,
                      idx < article.paragraphs.count else { return }
                AppMotion.animate(.easeInOut(duration: 0.30), reduceMotion: reduceMotion) {
                    scrollProxy.scrollTo(idx, anchor: .center)
                }
            }
            .onChange(of: trackPlayer.activeParagraphIndex) { activeIdx in
                guard let idx = activeIdx,
                      isTrackActiveForThisArticle,
                      shouldAllowAudioAutoScroll,
                      idx < article.paragraphs.count else { return }
                AppMotion.animate(.easeInOut(duration: 0.30), reduceMotion: reduceMotion) {
                    scrollProxy.scrollTo(idx, anchor: .center)
                }
            }
            .onChange(of: trackPlayer.lastPlaybackError) { nextErr in
                if nextErr == nil {
                    dismissedPlaybackError = nil
                }
            }
        }
        .modifier(LegacyScrollMetricsListener(viewportHeight: viewportHeight, onProgress: { p in
            updateLiveProgress(p)
        }))
    }

    private static var usesContentMarginsTopInset: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    private func updateLiveProgress(_ progress: Double) {
        scrollProgressModel.update(
            progress: progress,
            paragraphCount: article.paragraphs.count,
            onAutoDismissResume: {
                if !dismissedResumeBanner {
                    dismissedResumeBanner = true
                }
            },
            onPersist: { clamped, estPara in
                store.updateReadProgress(articleId: article.id, progress: clamped, lastParagraphIndex: estPara)
                article.readProgress = max(article.readProgress, clamped)
            }
        )
    }

    private var shouldShowResumeBanner: Bool {
        !dismissedResumeBanner
            && article.paragraphs.count > 1
            && initialSavedParagraph > 0
            && initialSavedParagraph < article.paragraphs.count
            && initialSavedProgress > 0.08
            && initialSavedProgress < 0.95
    }

    private func resumeReadingBanner(scrollProxy: ScrollViewProxy) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bookmark.circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)

            Text("上次读至第 \(initialSavedParagraph + 1) 段 · \(Int(initialSavedProgress * 100))%")
                .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                AppHaptics.selection()
                let target = initialSavedParagraph
                dismissedResumeBanner = true
                AppDiagnostics.logger.log(
                    .debug,
                    module: "reader",
                    event: "resume_jumped",
                    traceId: sessionTraceId,
                    fields: [
                        "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                        "target_index": .integer(Int64(target)),
                        "saved_progress_pct": .integer(Int64((initialSavedProgress * 100).rounded())),
                    ]
                )
                activeJumpRequest = PendingReaderJump(paragraphIndex: target, phraseSelection: nil)
            } label: {
                Text("继续")
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                    .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.resumeButton")

            Button {
                AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) { dismissedResumeBanner = true }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭继续阅读提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
    }

    private var articleHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: AppTheme.platformIcon(article.sourcePlatform))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(AppTheme.platformLabel(article.sourcePlatform))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                if !article.cefrLevel.isEmpty {
                    Text(article.cefrLevel)
                        .font(AppFont.badge)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.secondary)
                }
                if let author = AppTheme.displayAuthor(article.sourceAuthor) {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(author)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if let url = URL(string: article.sourceUrl), !article.sourceUrl.isEmpty {
                    Link(destination: url) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                    }
                    .accessibilityLabel("打开原文链接")
                }
            }

            Text(article.title)
                .font(.system(size: 26, weight: .bold))
                .tracking(-0.4)
                .lineSpacing(4)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if !article.titleZh.isEmpty {
                Text(article.titleZh)
                    .font(.system(size: 15, weight: .regular))
                    .lineSpacing(4)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Text(article.publishedAt)
                Text("·")
                Text("\(article.wordCount) 词")
                Text("·")
                let estMin = max(1, Int(ceil(Double(max(1, article.wordCount)) / 150.0)))
                Text("约 \(estMin) 分钟")
                if let dur = article.formattedDuration {
                    Text("·")
                    Text("原片 \(dur)")
                }
                Spacer()
                Text(article.submittedBy)
            }
            .font(AppFont.meta)
            .foregroundStyle(Color.primary.opacity(0.45))
            .padding(.top, 2)

            if !article.tags.isEmpty {
                AdaptiveTagFlow(spacing: 6) {
                    ForEach(article.tags.prefix(5), id: \.self) { tag in
                        Text("#\(tag)")
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 2)
            }

            Rectangle()
                .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                .frame(height: 0.5)
                .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func paragraphBlock(paragraph: ArticleParagraph, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                let isJumpTarget = highlightedJumpParagraph == index
                Text(String(format: "%02d", index + 1))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isJumpTarget ? AppTheme.warmHighlight : Color.primary.opacity(0.42))

                Rectangle()
                    .fill(isJumpTarget ? AppTheme.warmHighlight.opacity(0.65) : AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                    .frame(width: isJumpTarget ? 28 : 18, height: isJumpTarget ? 1.5 : 0.75)

                Spacer()

                Button {
                    startReadingQueue(fromParagraph: index)
                } label: {
                    let isSpeakingHere = (isTrackActiveForThisArticle && trackPlayer.activeParagraphIndex == index)
                        || (speech.activeParagraphIndex == index && speech.isQueueActive)
                    Image(systemName: isSpeakingHere ? "speaker.wave.3.fill" : "speaker.wave.2")
                        .font(.system(size: 13.5))
                        .foregroundStyle(isSpeakingHere ? AppTheme.warmHighlight : .secondary)
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("朗读本段")
                .accessibilityIdentifier("reader.speakParagraph.\(index)")

                Text("译")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 34)
                    .contentShape(Rectangle())
                    .modifier(GlobalTapAnchorModifier { rect in
                        selectWholeParagraph(paragraph: paragraph, index: index, anchor: rect)
                    })
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("本段译文")
                    .accessibilityIdentifier("reader.translateParagraph.\(index)")
            }

            if showBilingual {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(paragraph.sentences) { sent in
                        VStack(alignment: .leading, spacing: 6) {
                            InteractiveEnglishTextView(
                                sentences: [sent],
                                paragraph: paragraph,
                                paragraphIndex: index,
                                phraseSpansBySentence: phraseCache,
                                activeSelection: activeSelection,
                                speakingSentenceId: effectiveActiveSentenceId,
                                activeVocabTerms: store.activeVocabTerms,
                                highlightPhrases: store.preferences.highlightPhrases,
                                highlightVocab: store.preferences.highlightVocab,
                                fontSize: CGFloat(store.preferences.fontSize),
                                lineSpacing: CGFloat(store.preferences.lineSpacing),
                                useSerifFont: store.preferences.useSerifFont,
                                colorTheme: store.preferences.colorTheme,
                                colorScheme: colorScheme,
                                onSelect: { handleSelection($0) },
                                onTapSentenceForAudio: directSentenceTapAudioHandler(paragraphIndex: index),
                                onResolveAnchorRect: { rect in
                                    if activeSelection?.paragraphIndex == index, activeSelection?.anchorRect == .zero {
                                        activeSelection?.anchorRect = rect
                                    }
                                }
                            )

                            let zh = resolvedSentenceZh(sentence: sent, paragraphIndex: index)
                            if !zh.isEmpty {
                                HStack(alignment: .top, spacing: 10) {
                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(Color.primary.opacity(0.14))
                                        .frame(width: 2)
                                        .padding(.vertical, 3)

                                    Text(zh)
                                        .font(.system(size: max(14, store.preferences.fontSize - 4.5)))
                                        .lineSpacing(4.5)
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                                .contentShape(Rectangle())
                                .modifier(GlobalTapAnchorModifier { rect in
                                    selectWholeSentence(sentence: sent, paragraph: paragraph, paragraphIndex: index, anchor: rect)
                                })
                            }
                        }
                    }
                }
            } else {
                InteractiveEnglishTextView(
                    sentences: paragraph.sentences,
                    paragraph: paragraph,
                    paragraphIndex: index,
                    phraseSpansBySentence: phraseCache,
                    activeSelection: activeSelection,
                    speakingSentenceId: effectiveActiveSentenceId,
                    activeVocabTerms: store.activeVocabTerms,
                    highlightPhrases: store.preferences.highlightPhrases,
                    highlightVocab: store.preferences.highlightVocab,
                    fontSize: CGFloat(store.preferences.fontSize),
                    lineSpacing: CGFloat(store.preferences.lineSpacing),
                    useSerifFont: store.preferences.useSerifFont,
                    colorTheme: store.preferences.colorTheme,
                    colorScheme: colorScheme,
                    onSelect: { handleSelection($0) },
                    onTapSentenceForAudio: directSentenceTapAudioHandler(paragraphIndex: index),
                    onResolveAnchorRect: { rect in
                        if activeSelection?.paragraphIndex == index, activeSelection?.anchorRect == .zero {
                            activeSelection?.anchorRect = rect
                        }
                    }
                )
            }
        }
    }

    private var hasPlayableAudioTrack: Bool {
        article.hasRemoteAudioReference
            || article.resolvedAudioSource != .none
            || AudioDiskCache.shared.hasCachedAudio(articleId: article.audioCacheKey, origin: store.currentServerOrigin)
    }

    private var isTrackActiveForThisArticle: Bool {
        trackPlayer.isPlayingArticle(article.id)
    }

    private var effectiveActiveSentenceId: String? {
        isTrackActiveForThisArticle ? trackPlayer.activeSentenceId : speech.activeSentenceId
    }

    private func directSentenceTapAudioHandler(paragraphIndex: Int) -> ((ArticleSentence) -> Void)? {
        guard isTrackActiveForThisArticle, trackPlayer.isTapSentenceToPlayEnabled else { return nil }
        return { sent in
            AppHaptics.selection()
            trackPlayer.seekToSentence(id: sent.id, autoPlay: true)
        }
    }

    @ViewBuilder
    private var readerAudioMenuItems: some View {
        if hasPlayableAudioTrack {
            let src = article.resolvedAudioSource == .none ? .original : article.resolvedAudioSource
            let durLabel = article.formattedDuration.map { " · \($0)" } ?? ""
            Section("\(src.detailTitle)\(durLabel)") {
                Button {
                    preferSystemTTS = false
                    if isTrackActiveForThisArticle {
                        trackPlayer.togglePauseResume()
                    } else {
                        startAudioTrackPlayback(fromParagraph: 0)
                    }
                } label: {
                    Label(
                        (isTrackActiveForThisArticle && trackPlayer.isPlaying) ? "暂停精听音轨" : "播放精听音轨",
                        systemImage: (isTrackActiveForThisArticle && trackPlayer.isPlaying) ? "pause.circle" : "play.circle"
                    )
                }

                Button {
                    toggleAudioEngineMode()
                } label: {
                    Label(
                        preferSystemTTS ? "切换回\(src.badgeTitle)音轨" : "切换为系统 TTS 朗读",
                        systemImage: "arrow.left.arrow.right"
                    )
                }

                Button {
                    handleAudioModalAction(.realignTrack)
                } label: {
                    Label("重新对齐时间轴", systemImage: "waveform.badge.magnifyingglass")
                }
            }

            Section("更新与管理") {
                Button {
                    showVideoPickerSheet = true
                } label: {
                    Label("替换原声（相册视频）", systemImage: "video")
                }
                Button {
                    showAudioDocumentPickerSheet = true
                } label: {
                    Label("替换原声（音视频文件）", systemImage: "folder")
                }
                Button {
                    handleAudioModalAction(.synthesizeDeepgram)
                } label: {
                    Label("重新生成拟真音轨", systemImage: "sparkles")
                }
                Button {
                    showSpeechSettingsSheet = true
                } label: {
                    Label("语音与音轨设置", systemImage: "slider.horizontal.3")
                }
                Button(role: .destructive) {
                    handleAudioModalAction(.deleteTrack)
                } label: {
                    Label("删除当前音轨", systemImage: "trash")
                }
            }
        } else {
            Section("音轨生成与绑定") {
                Button {
                    showVideoPickerSheet = true
                } label: {
                    Label("绑定原声（从相册选视频）", systemImage: "video")
                }
                Button {
                    showAudioDocumentPickerSheet = true
                } label: {
                    Label("绑定原声（选音视频文件）", systemImage: "folder")
                }
                Button {
                    handleAudioModalAction(.synthesizeDeepgram)
                } label: {
                    Label("生成拟真音轨 (Deepgram Aura-2)", systemImage: "sparkles")
                }
            }
            Section("朗读与设置") {
                Button {
                    preferSystemTTS = true
                    startSystemSpeechQueue(fromParagraph: 0)
                } label: {
                    Label("系统离线逐句朗读", systemImage: "speaker.wave.2")
                }
                Button {
                    showSpeechSettingsSheet = true
                } label: {
                    Label("语音与音轨设置", systemImage: "slider.horizontal.3")
                }
            }
        }
    }

    private var shouldAllowAudioAutoScroll: Bool {
        guard activeSelection == nil,
              !showDetailSheet,
              !showToolsSheet,
              !showAppearanceSheet,
              !showScopedReviewSheet else {
            return false
        }
        return (AppDiagnostics.nowMonotonic() - lastManualScrollAt) >= 8.0
    }

    private var activeTrackPlaybackErrorMessage: String? {
        guard isTrackActiveForThisArticle,
              let err = trackPlayer.lastPlaybackError,
              !err.isEmpty,
              dismissedPlaybackError != err else {
            return nil
        }
        return err
    }

    private var audioPipelineStatusCard: some View {
        HStack(spacing: 10) {
            if audioPipeline.isRunning {
                ProgressView()
                    .scaleEffect(0.84)
                Text(audioPipeline.stepMessage.isEmpty ? "正在处理音轨…" : audioPipeline.stepMessage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    audioPipeline.cancelCurrentPipeline()
                } label: {
                    Text("取消")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                }
                .buttonStyle(.plain)
            } else if let msg = audioPipeline.bannerFeedback {
                Image(systemName: audioPipeline.isErrorFeedback ? "exclamationmark.circle" : "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(audioPipeline.isErrorFeedback ? .red : AppTheme.warmHighlight)
                Text(msg)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if audioPipeline.isErrorFeedback && msg.contains("Key") {
                    Button {
                        audioPipeline.clearBanner()
                        showSpeechSettingsSheet = true
                    } label: {
                        Text("去配置")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                            .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    audioPipeline.clearBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭音轨状态提示")
            } else if let playbackErr = activeTrackPlaybackErrorMessage {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.red)
                Text(playbackErr)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    dismissedPlaybackError = nil
                    startAudioTrackPlayback(fromParagraph: max(0, trackPlayer.activeParagraphIndex ?? 0))
                } label: {
                    Text("重试")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                }
                .buttonStyle(.plain)
                Button {
                    dismissedPlaybackError = playbackErr
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭播放错误提示")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func floatingControlBar(containerWidth: CGFloat) -> some View {
        if isTrackActiveForThisArticle || speech.isQueueActive {
            miniAudioControlBar(containerWidth: containerWidth)
        } else {
            HStack(spacing: 2) {
                Button {
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) { showBilingual.toggle() }
                    AppDiagnostics.logger.log(
                        .debug,
                        module: "reader",
                        event: "bilingual_toggled",
                        traceId: sessionTraceId,
                        fields: ["enabled": .bool(showBilingual), "source": .string("floating_bar")]
                    )
                } label: {
                    Image(systemName: showBilingual ? "character.book.closed.fill" : "character.book.closed")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(showBilingual ? .primary : .secondary)
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换双语")
                .accessibilityIdentifier("reader.floatingBilingual")

                Button {
                    AppHaptics.impactLight()
                    startReadingQueue(fromParagraph: 0)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("逐句朗读")
                .accessibilityIdentifier("reader.floatingSpeak")

                Button {
                    showToolsSheet = true
                } label: {
                    Image(systemName: "list.bullet.rectangle.portrait")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("文章索引与短语")
                .accessibilityIdentifier("reader.floatingOutline")

                Button {
                    AppHaptics.selection()
                    store.preferences.highlightPhrases.toggle()
                    store.savePreferences()
                } label: {
                    Image(systemName: "underline")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(store.preferences.highlightPhrases ? .primary : .secondary)
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("短语下划线")
                .accessibilityIdentifier("reader.floatingPhrases")

                Button {
                    showAppearanceSheet = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("排版与朗读")
                .accessibilityIdentifier("reader.floatingTypography")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background { TouchShieldView().clipShape(Capsule(style: .continuous)) }
            .adaptiveGlass(in: Capsule(style: .continuous))
            .shadow(color: .black.opacity(AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme) ? 0.34 : 0.10), radius: 16, x: 0, y: 6)
        }
    }

    private func miniAudioControlBar(containerWidth: CGFloat) -> some View {
        let isDark = AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme)
        let usingTrack = isTrackActiveForThisArticle
        let currentIdx = usingTrack ? trackPlayer.queueIndex : speech.queueIndex
        let totalCount = max(1, usingTrack ? trackPlayer.queueTotal : speech.queueTotal)
        let isPausedNow = usingTrack ? !trackPlayer.isPlaying : speech.isPaused
        let isLooping = usingTrack ? trackPlayer.isLoopingSentence : speech.isLoopingSentence
        let speedLabel = usingTrack ? trackPlayer.speedDisplayLabel : speech.speedDisplayLabel
        let trackBadge = (article.resolvedAudioSource == .none ? .original : article.resolvedAudioSource).badgeTitle
        let isCompactWidth = containerWidth < 395
        let isUltraNarrow = containerWidth < 352
        let btnWidth: CGFloat = isUltraNarrow ? 27 : (isCompactWidth ? 30 : 34)

        return HStack(spacing: isCompactWidth ? 1.5 : 3) {
            // Smart Engine Pill: displays "原声" / "拟真" (or "系统" when overridden on an article that has an audio track)
            if hasPlayableAudioTrack {
                Button {
                    AppHaptics.selection()
                    toggleAudioEngineMode()
                } label: {
                    Text(usingTrack ? trackBadge : "系统")
                        .font(.system(size: isCompactWidth ? 10.5 : 11, weight: .semibold))
                        .padding(.horizontal, isCompactWidth ? 6 : 7.5)
                        .frame(height: 26)
                        .background(
                            Capsule().fill(
                                usingTrack
                                    ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                    : AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                            )
                        )
                        .foregroundStyle(
                            usingTrack
                                ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                : .secondary
                        )
                        .frame(minHeight: 42)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换音轨或系统朗读")
                .accessibilityIdentifier("reader.audioSourceToggle")
            }

            Button {
                AppHaptics.selection()
                if usingTrack {
                    trackPlayer.previousSentence()
                } else {
                    speech.previousSentence()
                }
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: isCompactWidth ? 12 : 13, weight: .semibold))
                    .foregroundStyle(currentIdx > 0 ? .primary : .tertiary)
                    .frame(width: btnWidth, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(currentIdx == 0 && !usingTrack)
            .accessibilityLabel("上一句")
            .accessibilityIdentifier("reader.audioPrev")

            Button {
                AppHaptics.impactLight()
                if usingTrack {
                    trackPlayer.togglePauseResume()
                } else {
                    speech.togglePauseResume()
                }
            } label: {
                Group {
                    if usingTrack && trackPlayer.isBuffering {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: isPausedNow ? "play.fill" : "pause.fill")
                            .font(.system(size: isCompactWidth ? 14.5 : 15.5, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                }
                .frame(width: btnWidth + 2, height: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPausedNow ? "继续" : "暂停")
            .accessibilityIdentifier("reader.audioPlayPause")

            Button {
                AppHaptics.selection()
                if usingTrack {
                    trackPlayer.nextSentence()
                } else {
                    speech.nextSentence()
                }
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: isCompactWidth ? 12 : 13, weight: .semibold))
                    .foregroundStyle(currentIdx + 1 < totalCount ? .primary : .tertiary)
                    .frame(width: btnWidth, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(currentIdx + 1 >= totalCount)
            .accessibilityLabel("下一句")
            .accessibilityIdentifier("reader.audioNext")

            Rectangle()
                .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                .frame(width: 0.5, height: 18)
                .padding(.horizontal, 1)

            if usingTrack {
                Button {
                    AppHaptics.selection()
                    trackPlayer.toggleTapSentenceMode()
                } label: {
                    Image(systemName: trackPlayer.isTapSentenceToPlayEnabled ? "hand.tap.fill" : "hand.tap")
                        .font(.system(size: isCompactWidth ? 12 : 13, weight: .semibold))
                        .foregroundStyle(trackPlayer.isTapSentenceToPlayEnabled ? AppTheme.warmHighlight : .secondary)
                        .frame(width: isCompactWidth ? 25 : 28, height: isCompactWidth ? 25 : 28)
                        .background(
                            Circle()
                                .fill(trackPlayer.isTapSentenceToPlayEnabled
                                      ? AppTheme.warmHighlight.opacity(isDark ? 0.18 : 0.12)
                                      : Color.clear)
                        )
                        .frame(width: btnWidth, height: 42)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(trackPlayer.isTapSentenceToPlayEnabled ? "关闭点句即播" : "点句即播")
                .accessibilityIdentifier("reader.audioTapJumpToggle")
            }

            Button {
                AppHaptics.selection()
                if usingTrack {
                    trackPlayer.toggleSentenceLoop()
                } else {
                    speech.toggleSentenceLoop()
                }
            } label: {
                Image(systemName: "repeat.1")
                    .font(.system(size: isCompactWidth ? 12.5 : 13.5, weight: .semibold))
                    .foregroundStyle(isLooping ? AppTheme.warmHighlight : .secondary)
                    .frame(width: isCompactWidth ? 26 : 29, height: isCompactWidth ? 26 : 29)
                    .background(
                        Circle()
                            .fill(isLooping
                                  ? AppTheme.warmHighlight.opacity(isDark ? 0.18 : 0.12)
                                  : Color.clear)
                    )
                    .frame(width: btnWidth + 1, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isLooping ? "关闭单句循环" : "单句循环")
            .accessibilityValue(isLooping ? "开启" : "关闭")
            .accessibilityIdentifier("reader.audioLoop")

            Button {
                AppHaptics.selection()
                if usingTrack {
                    let nextSpeed = trackPlayer.cycleSpeed()
                    store.preferences.audioTrackSpeed = nextSpeed
                    store.savePreferences()
                } else {
                    let nextRate = speech.cycleSpeed()
                    store.preferences.speechRate = nextRate
                    store.savePreferences()
                }
            } label: {
                Text(speedLabel)
                    .font(.system(size: isCompactWidth ? 11 : 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, isCompactWidth ? 5.5 : 7)
                    .frame(height: 27)
                    .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                    .frame(minWidth: isCompactWidth ? 36 : 40, minHeight: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("语速")
            .accessibilityIdentifier("reader.audioSpeed")

            if !isUltraNarrow {
                Text("\(currentIdx + 1)/\(totalCount)")
                    .font(.system(size: isCompactWidth ? 10.5 : 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, isCompactWidth ? 1 : 2)
                    .accessibilityIdentifier("reader.audioCounter")
            }

            Button {
                AppHaptics.selection()
                AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                    if usingTrack {
                        trackPlayer.stop()
                    } else {
                        speech.stop()
                    }
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: btnWidth, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("停止朗读")
            .accessibilityIdentifier("reader.audioStop")
        }
        .padding(.horizontal, isCompactWidth ? 7 : 9)
        .padding(.vertical, 4)
        .background { TouchShieldView().clipShape(Capsule(style: .continuous)) }
        .adaptiveGlass(in: Capsule(style: .continuous))
        .shadow(color: .black.opacity(isDark ? 0.34 : 0.10), radius: 16, x: 0, y: 6)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    private func startReadingQueue(fromParagraph startParaIndex: Int) {
        if hasPlayableAudioTrack && !preferSystemTTS {
            startAudioTrackPlayback(fromParagraph: startParaIndex)
        } else {
            startSystemSpeechQueue(fromParagraph: startParaIndex)
        }
    }

    private func startAudioTrackPlayback(fromParagraph startParaIndex: Int, sentenceId: String? = nil) {
        AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
            trackPlayer.startPlaying(
                article: article,
                startParagraphIndex: startParaIndex,
                startSentenceId: sentenceId,
                preferredSpeed: store.preferences.audioTrackSpeed,
                serverBaseURL: store.preferences.serverBaseURL,
                bearerToken: store.serverToken,
                traceId: sessionTraceId
            )
        }
    }

    private func startSystemSpeechQueue(fromParagraph startParaIndex: Int, exactQueueIndex: Int? = nil) {
        var queueItems: [SpeechQueueItem] = []
        var targetIndex = 0
        for (pIdx, para) in article.paragraphs.enumerated() {
            if pIdx == startParaIndex {
                targetIndex = queueItems.count
            }
            for sent in para.sentences {
                queueItems.append(SpeechQueueItem(
                    id: sent.id,
                    paragraphIndex: pIdx,
                    sentenceIndex: sent.index,
                    text: sent.text
                ))
            }
        }
        guard !queueItems.isEmpty else { return }
        let startIdx = exactQueueIndex.map { max(0, min(queueItems.count - 1, $0)) } ?? targetIndex
        AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
            speech.speakQueue(
                items: queueItems,
                startIndex: startIdx,
                accent: store.preferences.speechAccent,
                rate: store.preferences.speechRate
            )
        }
    }

    private func toggleAudioEngineMode() {
        guard hasPlayableAudioTrack else { return }
        if isTrackActiveForThisArticle {
            let curIdx = trackPlayer.queueIndex
            let curPara = trackPlayer.activeParagraphIndex ?? 0
            preferSystemTTS = true
            trackPlayer.stop()
            startSystemSpeechQueue(fromParagraph: curPara, exactQueueIndex: curIdx)
        } else if speech.isQueueActive {
            let curSentId = speech.activeSentenceId
            let curPara = speech.activeParagraphIndex ?? 0
            preferSystemTTS = false
            speech.stop()
            startAudioTrackPlayback(fromParagraph: curPara, sentenceId: curSentId)
        } else {
            preferSystemTTS.toggle()
            if preferSystemTTS {
                startSystemSpeechQueue(fromParagraph: 0)
            } else {
                startAudioTrackPlayback(fromParagraph: 0)
            }
        }
    }

    private func handleAudioModalAction(_ action: PendingAudioModalAction) {
        switch action {
        case .pickPhotoVideo:
            showVideoPickerSheet = true
        case .pickAudioDocument:
            showAudioDocumentPickerSheet = true
        case .synthesizeDeepgram:
            audioPipeline.runDeepgramAuraSynthesis(article: article, store: store) { updated in
                article = updated
                preferSystemTTS = false
                Task { _ = await rebuildPhraseCache(for: updated, traceId: sessionTraceId) }
            }
        case .playTrack:
            preferSystemTTS = false
            startAudioTrackPlayback(fromParagraph: 0)
        case .realignTrack:
            audioPipeline.runRealignExistingTrack(article: article, store: store) { updated in
                article = updated
                Task { _ = await rebuildPhraseCache(for: updated, traceId: sessionTraceId) }
            }
        case .deleteTrack:
            Task { @MainActor in
                if let cleared = await store.removeArticleAudioTrack(articleId: article.id, traceId: sessionTraceId) {
                    article = cleared
                    _ = await rebuildPhraseCache(for: cleared, traceId: sessionTraceId)
                }
            }
        }
    }

    // MARK: - Helpers

    private func resolvedSentenceZh(sentence: ArticleSentence, paragraphIndex: Int) -> String {
        if !sentence.zh.isEmpty { return sentence.zh }
        if let cached = store.cachedAnnotation(
            articleId: article.id,
            scope: .sentence,
            rangeKey: "p\(paragraphIndex)_s\(sentence.index)",
            kind: "translation"
        ) {
            return cached.resultText
        }
        return ""
    }

    private func handleSelection(_ sel: LookupSelection) {
        AppHaptics.selection()
        sessionLookupCount += 1
        AppDiagnostics.logger.log(
            .debug,
            module: "reader",
            event: "selection_activated",
            traceId: sessionTraceId,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                "scope": .string(sel.activeScope.rawValue),
                "para_index": .integer(Int64(sel.paragraphIndex)),
                "sentence_index": .integer(Int64(sel.sentenceIndex)),
                "word_count": .integer(Int64(sel.wordTokens.count)),
                "has_matched_phrase": .bool(sel.matchedPhrase != nil),
                "anchor_ready": .bool(sel.anchorRect != .zero),
            ]
        )
        lastSelectionSnapshot = sel
        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
            activeSelection = sel
        }
        if !article.paragraphs.isEmpty && !scrollProgressModel.manualUnreadOverride {
            let paraCount = article.paragraphs.count
            let ratio: Double = paraCount <= 1
                ? max(article.readProgress, 0.15)
                : Double(sel.paragraphIndex) / Double(paraCount)
            article.readProgress = max(article.readProgress, ratio)
            article.lastParagraphIndex = max(article.lastParagraphIndex, max(0, sel.paragraphIndex))
            store.updateReadProgress(articleId: article.id, progress: ratio, lastParagraphIndex: sel.paragraphIndex, traceId: sessionTraceId)
        }
    }

    private func selectWholeSentence(sentence: ArticleSentence, paragraph: ArticleParagraph, paragraphIndex: Int, anchor: CGRect) {
        let tokens = LocalDictionaryEngine.tokenizeWords(sentence.text)
        handleSelection(LookupSelection(
            paragraphIndex: paragraphIndex,
            sentenceIndex: sentence.index,
            paragraph: paragraph,
            sentence: sentence,
            activeScope: .sentence,
            wordTokens: tokens,
            selectedStartTokenIndex: 0,
            selectedEndTokenIndex: max(0, tokens.count - 1),
            matchedPhrase: nil,
            anchorRect: anchor
        ))
    }

    private func selectWholeParagraph(paragraph: ArticleParagraph, index: Int, anchor: CGRect) {
        guard let firstSent = paragraph.sentences.first else { return }
        let tokens = LocalDictionaryEngine.tokenizeWords(firstSent.text)
        handleSelection(LookupSelection(
            paragraphIndex: index,
            sentenceIndex: firstSent.index,
            paragraph: paragraph,
            sentence: firstSent,
            activeScope: .paragraph,
            wordTokens: tokens,
            selectedStartTokenIndex: 0,
            selectedEndTokenIndex: 0,
            matchedPhrase: nil,
            anchorRect: anchor
        ))
    }

    private func loadDetailAndBuildPhraseCache() async {
        let trace = AppDiagnostics.newTraceId()
        sessionTraceId = trace
        sessionOpenedAt = AppDiagnostics.nowMonotonic()
        sessionLookupCount = 0

        AppDiagnostics.logger.log(
            .info,
            module: "reader",
            event: "session_opened",
            traceId: trace,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                "platform": .string(AppDiagnostics.safeLabel(article.sourcePlatform)),
                "para_count": .integer(Int64(article.paragraphs.count)),
                "word_count": .integer(Int64(article.wordCount)),
                "detail_loaded": .bool(article.hasBodyLoaded),
                "bilingual": .bool(showBilingual),
                "saved_progress_pct": .integer(Int64((initialSavedProgress * 100).rounded())),
            ]
        )

        if !article.hasBodyLoaded {
            isLoadingBody = true
            if let loaded = await store.loadArticleDetailIfNeeded(articleId: article.id, traceId: trace) {
                article = loaded
            }
            isLoadingBody = false
        } else {
            Task { @MainActor in
                if let loaded = await store.loadArticleDetailIfNeeded(articleId: article.id, traceId: trace) {
                    article = loaded
                    _ = await rebuildPhraseCache(for: loaded, traceId: trace)
                }
            }
        }
        let computed = await rebuildPhraseCache(for: article, traceId: trace)

        let resolvedJumpTarget: Int? = {
            if let explicit = initialJumpParagraphIndex {
                return explicit
            }
            guard let rawSentence = initialJumpSentenceText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawSentence.isEmpty else {
                return nil
            }
            for (pIdx, para) in article.paragraphs.enumerated() {
                if para.sentences.contains(where: { $0.text.caseInsensitiveCompare(rawSentence) == .orderedSame }) {
                    return pIdx
                }
                if para.fullText.localizedCaseInsensitiveContains(rawSentence) {
                    return pIdx
                }
            }
            return nil
        }()

        if let targetJump = resolvedJumpTarget,
           !didPerformInitialJump,
           !article.paragraphs.isEmpty {
            didPerformInitialJump = true
            let clamped = max(0, min(article.paragraphs.count - 1, targetJump))
            try? await Task.sleep(nanoseconds: 80_000_000)
            activeJumpRequest = PendingReaderJump(paragraphIndex: clamped, phraseSelection: nil)
        }

        #if DEBUG
        if let mode = ProcessInfo.processInfo.environment["ANYREAD_DEBUG_DEMO_LOOKUP"],
           !mode.isEmpty,
           activeSelection == nil,
           let firstPara = article.paragraphs.first,
           firstPara.sentences.count > 1 {
            if mode == "bilingual" {
                showBilingual = true
            } else if mode == "reader_audio_tools" {
                try? await Task.sleep(nanoseconds: 500_000_000)
                showToolsSheet = true
            } else if mode == "reader_audio_tools_empty" {
                AudioDiskCache.shared.removeCachedAudio(articleId: article.audioCacheKey, origin: store.currentServerOrigin)
                article.audioSource = ""
                article.audioUrl = ""
                try? await Task.sleep(nanoseconds: 500_000_000)
                showToolsSheet = true
            } else if mode == "reader_audio_bar" {
                try? await Task.sleep(nanoseconds: 450_000_000)
                article.audioSource = ArticleAudioSource.deepgramTTS.rawValue
                article.audioUrl = "/v1/articles/\(article.id)/audio"
                article.durationSec = 10
                preferSystemTTS = false
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("debug_qa_track.mp3")
                var mp3Data = Data(capacity: 417 * 380)
                var silentFrame = [UInt8](repeating: 0, count: 417)
                silentFrame[0] = 0xFF
                silentFrame[1] = 0xFB
                silentFrame[2] = 0x90
                silentFrame[3] = 0x64
                for _ in 0..<380 {
                    mp3Data.append(contentsOf: silentFrame)
                }
                try? mp3Data.write(to: tmp, options: .atomic)
                _ = try? AudioDiskCache.shared.storeLocalAudioFile(from: tmp, articleId: article.audioCacheKey, origin: store.currentServerOrigin, preferredExt: "mp3")
                try? FileManager.default.removeItem(at: tmp)
                startAudioTrackPlayback(fromParagraph: 0)
                if !trackPlayer.isLoopingSentence {
                    trackPlayer.toggleSentenceLoop()
                }
            } else if mode == "word" || mode == "phrase" || mode == "detail_ai" {
                let targetSent = firstPara.sentences[1]
                let tokens = LocalDictionaryEngine.tokenizeWords(targetSent.text)
                let phrases = computed[targetSent.id] ?? []
                let idx = tokens.firstIndex(where: { $0.text.lowercased() == "boils" }) ?? 0
                let matched = phrases.first(where: { $0.text.lowercased().contains("boils") }) ?? phrases.first
                let sel = LookupSelection(
                    paragraphIndex: 0,
                    sentenceIndex: targetSent.index,
                    paragraph: firstPara,
                    sentence: targetSent,
                    activeScope: mode == "phrase" ? .phrase : .word,
                    wordTokens: tokens,
                    selectedStartTokenIndex: idx,
                    selectedEndTokenIndex: idx,
                    matchedPhrase: matched,
                    anchorRect: .zero
                )
                lastSelectionSnapshot = sel
                activeSelection = sel
                if mode == "detail_ai" {
                    detailAutoStartAI = false
                    showDetailSheet = true
                }
            }
        }
        #endif
    }

    @discardableResult
    private func rebuildPhraseCache(for targetArticle: ReadArticle, traceId: String) async -> [String: [DetectedPhraseSpan]] {
        let paragraphs = targetArticle.paragraphs
        let phraseStart = AppDiagnostics.nowMonotonic()
        let computed = await Task.detached(priority: .userInitiated) {
            var map: [String: [DetectedPhraseSpan]] = [:]
            for p in paragraphs {
                for s in p.sentences {
                    map[s.id] = LocalDictionaryEngine.shared.detectPhrases(in: s)
                }
            }
            return map
        }.value
        guard article.id == targetArticle.id else { return computed }
        phraseCache = computed
        let totalPhraseSpans = computed.values.reduce(0) { $0 + $1.count }
        AppDiagnostics.logger.log(
            .debug,
            module: "reader",
            event: "phrase_cache_ready",
            traceId: traceId,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(targetArticle.id)),
                "para_count": .integer(Int64(paragraphs.count)),
                "sentence_count": .integer(Int64(computed.count)),
                "phrase_count": .integer(Int64(totalPhraseSpans)),
                "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: phraseStart)),
            ]
        )
        return computed
    }
}

private struct ReaderTopContentMarginModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .contentMargins(.top, 64, for: .scrollContent)
                .contentMargins(.top, 58, for: .scrollIndicators)
                .contentMargins(.bottom, 72, for: .scrollIndicators)
        } else {
            content
        }
    }
}

private struct NativeScrollProgressTracker: ViewModifier {
    let onProgress: (Double) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Int.self) { geo in
                let maxOffset = max(1, geo.contentSize.height - geo.containerSize.height)
                let offset = max(0, geo.contentOffset.y + geo.contentInsets.top)
                let ratio = min(1.0, max(0.0, Double(offset / maxOffset)))
                return Int((ratio * 50.0).rounded())
            } action: { _, step in
                onProgress(Double(step) / 50.0)
            }
        } else {
            content
        }
    }
}

private struct LegacyScrollMetricsReporter: ViewModifier {
    let containerMinY: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
        } else {
            content.background(
                GeometryReader { contentGeo in
                    let rawMinY = contentGeo.frame(in: .global).minY - containerMinY
                    let quantizedMinY = rawMinY.isFinite ? (rawMinY / 8.0).rounded() * 8.0 : 0
                    let rawHeight = max(1, contentGeo.size.height)
                    let quantizedHeight = rawHeight.isFinite ? max(1, (rawHeight / 4.0).rounded() * 4.0) : 1
                    Color.clear.preference(
                        key: ReaderScrollMetricsKey.self,
                        value: ReaderScrollMetrics(
                            minY: quantizedMinY,
                            contentHeight: quantizedHeight
                        )
                    )
                }
            )
        }
    }
}

private struct LegacyScrollMetricsListener: ViewModifier {
    let viewportHeight: CGFloat
    let onProgress: (Double) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
        } else {
            content.onPreferenceChange(ReaderScrollMetricsKey.self) { metrics in
                let scrollable = max(1, metrics.contentHeight - max(1, viewportHeight))
                let scrolled = max(0, -metrics.minY)
                onProgress(min(1.0, max(0.0, Double(scrolled / scrollable))))
            }
        }
    }
}

private struct ReaderTypographySheet: View {
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let cardCornerRadius: CGFloat = 18

    private var toggleTintColor: Color {
        AppTheme.toggleTint(theme: store.preferences.colorTheme, scheme: colorScheme)
    }

    private var previewAttributedSample: AttributedString {
        var text = AttributedString("It all boils down to one simple rule of thumb. Small daily sessions compound over time.")
        let isDark = AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme)
        if store.preferences.highlightVocab, let r = text.range(of: "boils down to") {
            text[r].backgroundColor = AppTheme.warmHighlight.opacity(isDark ? 0.22 : 0.14)
        }
        if store.preferences.highlightPhrases, let r = text.range(of: "rule of thumb") {
            text[r].underlineStyle = Text.LineStyle(pattern: .dot, color: isDark ? Color.white.opacity(0.35) : Color.black.opacity(0.28))
        }
        return text
    }

    private func shortThemeTitle(_ theme: ReaderColorTheme) -> String {
        switch theme {
        case .system: return "系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        // Compact 2-line live editorial specimen (shows both font size & line spacing changes live)
                        typographySection(
                            title: "实时预览",
                            trailing: {
                                Text("\(Int(store.preferences.fontSize))pt · 行距 \(Int(store.preferences.lineSpacing)) · \(store.preferences.useSerifFont ? "衬线" : "无衬线")")
                                    .font(AppFont.meta)
                                    .foregroundStyle(.secondary)
                            }
                        ) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(previewAttributedSample)
                                    .font(.system(
                                        size: CGFloat(store.preferences.fontSize),
                                        weight: .regular,
                                        design: store.preferences.useSerifFont ? .serif : .default
                                    ))
                                    .lineSpacing(CGFloat(store.preferences.lineSpacing))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)

                                if store.preferences.showBilingualDefault {
                                    HStack(alignment: .top, spacing: 9) {
                                        RoundedRectangle(cornerRadius: 1)
                                            .fill(Color.primary.opacity(0.16))
                                            .frame(width: 2)
                                            .padding(.vertical, 2)
                                        Text("一切归根结底是一条简单的经验法则。每天微小的积累终会复利。")
                                            .font(.system(size: max(13.5, store.preferences.fontSize - 4.5)))
                                            .lineSpacing(3.5)
                                            .foregroundStyle(.secondary)
                                    }
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        typographySection(title: "外观与排版") {
                            // Row 1: Theme segmented capsule (compact trailing, aligned to 24pt icon rail)
                            typographyIconRow(icon: "circle.lefthalf.filled", title: "外观模式") {
                                HStack(spacing: 2) {
                                    ForEach(ReaderColorTheme.allCases) { t in
                                        let active = store.preferences.colorTheme == t
                                        Button {
                                            AppHaptics.selection()
                                            AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                                                store.preferences.colorTheme = t
                                            }
                                            store.savePreferences()
                                        } label: {
                                            Text(shortThemeTitle(t))
                                                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                                                .frame(width: 44, height: 26)
                                                .background(
                                                    Capsule(style: .continuous)
                                                        .fill(active ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme) : Color.clear)
                                                )
                                                .foregroundStyle(active ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme) : .secondary)
                                                .contentShape(Capsule(style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(t.displayName)
                                    }
                                }
                                .padding(2.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                )
                            }

                            UnifiedRowDivider()

                            // Row 2: Font size compact tactile stepper (aligned width with theme & line-spacing controls)
                            typographyIconRow(icon: "textformat.size", title: "正文字号") {
                                compactStepperCapsule(
                                    valueText: "\(Int(store.preferences.fontSize)) pt",
                                    canDecrement: store.preferences.fontSize > 15,
                                    canIncrement: store.preferences.fontSize < 26,
                                    decrementAccessibilityLabel: "减小字号",
                                    incrementAccessibilityLabel: "增大字号",
                                    decrementId: "typography.fontSmaller",
                                    incrementId: "typography.fontLarger",
                                    onDecrement: {
                                        store.preferences.fontSize = max(15, store.preferences.fontSize - 1)
                                        store.savePreferences()
                                    },
                                    onIncrement: {
                                        store.preferences.fontSize = min(26, store.preferences.fontSize + 1)
                                        store.savePreferences()
                                    },
                                    decrementLabel: {
                                        Text("A−")
                                            .font(.system(size: 12.5, weight: .semibold))
                                    },
                                    incrementLabel: {
                                        Text("A+")
                                            .font(.system(size: 13, weight: .semibold))
                                    }
                                )
                            }

                            UnifiedRowDivider()

                            // Row 3: Line spacing compact tactile stepper
                            typographyIconRow(icon: "text.alignleft", title: "段落行距") {
                                compactStepperCapsule(
                                    valueText: "\(Int(store.preferences.lineSpacing)) pt",
                                    canDecrement: store.preferences.lineSpacing > 4,
                                    canIncrement: store.preferences.lineSpacing < 16,
                                    decrementAccessibilityLabel: "减小行距",
                                    incrementAccessibilityLabel: "增大行距",
                                    decrementId: "typography.spacingSmaller",
                                    incrementId: "typography.spacingLarger",
                                    onDecrement: {
                                        store.preferences.lineSpacing = max(4, store.preferences.lineSpacing - 1)
                                        store.savePreferences()
                                    },
                                    onIncrement: {
                                        store.preferences.lineSpacing = min(16, store.preferences.lineSpacing + 1)
                                        store.savePreferences()
                                    },
                                    decrementLabel: {
                                        Image(systemName: "minus")
                                            .font(.system(size: 11.5, weight: .semibold))
                                    },
                                    incrementLabel: {
                                        Image(systemName: "plus")
                                            .font(.system(size: 11.5, weight: .semibold))
                                    }
                                )
                            }

                            UnifiedRowDivider()

                            // Row 4: Serif font toggle
                            HStack(spacing: 13) {
                                Text("Aa")
                                    .font(.system(size: 15, weight: .semibold, design: .serif))
                                    .foregroundStyle(.primary)
                                    .frame(width: 24, alignment: .center)
                                Toggle("衬线字体", isOn: $store.preferences.useSerifFont)
                                    .font(AppFont.rowTitle)
                                    .tint(toggleTintColor)
                                    .accessibilityIdentifier("typography.serifToggle")
                                    .onChange(of: store.preferences.useSerifFont) { _ in
                                        store.savePreferences()
                                    }
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 48)

                            UnifiedRowDivider()

                            // Row 5: Default bilingual toggle
                            compactToggleRow(
                                icon: "character.book.closed",
                                title: "默认双语",
                                isOn: $store.preferences.showBilingualDefault
                            )
                        }

                        typographySection(
                            title: "朗读与发音",
                            trailing: {
                                Button {
                                    AppHaptics.impactLight()
                                    speech.speak(
                                        "It all boils down to one simple rule of thumb.",
                                        accent: store.preferences.speechAccent,
                                        rate: store.preferences.speechRate
                                    )
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: speech.isSpeaking ? "speaker.wave.3.fill" : "speaker.wave.2")
                                            .font(.system(size: 11, weight: .semibold))
                                        Text("试听")
                                            .font(.system(size: 12, weight: .medium))
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3.5)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("试听语速")
                                .accessibilityIdentifier("typography.previewSpeechButton")
                            }
                        ) {
                            typographyIconRow(icon: "speaker.wave.2", title: "发音口音") {
                                HStack(spacing: 2) {
                                    ForEach(SpeechAccent.allCases) { accent in
                                        let active = store.preferences.speechAccent == accent
                                        Button {
                                            AppHaptics.selection()
                                            store.preferences.speechAccent = accent
                                            store.savePreferences()
                                        } label: {
                                            Text(accent.displayName)
                                                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                                                .frame(width: 66, height: 26)
                                                .background(
                                                    Capsule(style: .continuous)
                                                        .fill(active ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme) : Color.clear)
                                                )
                                                .foregroundStyle(active ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme) : .secondary)
                                                .contentShape(Capsule(style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(2.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                )
                            }

                            UnifiedRowDivider()

                            typographyIconRow(icon: "speedometer", title: "朗读语速") {
                                HStack(spacing: 2) {
                                    ForEach(SpeechService.speedPresets, id: \.label) { preset in
                                        let active = abs(store.preferences.speechRate - preset.rate) < 0.025
                                        Button {
                                            AppHaptics.selection()
                                            store.preferences.speechRate = preset.rate
                                            store.savePreferences()
                                        } label: {
                                            Text(preset.label)
                                                .font(.system(size: 12, weight: active ? .semibold : .regular).monospacedDigit())
                                                .padding(.horizontal, 8.5)
                                                .frame(height: 26)
                                                .background(
                                                    Capsule(style: .continuous)
                                                        .fill(active ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme) : Color.clear)
                                                )
                                                .foregroundStyle(active ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme) : .secondary)
                                                .contentShape(Capsule(style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(2.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                )
                            }
                        }

                        typographySection(title: "精读辅助") {
                            compactToggleRow(icon: "underline", title: "短语虚线", isOn: $store.preferences.highlightPhrases)
                            UnifiedRowDivider()
                            compactToggleRow(icon: "highlighter", title: "生词底纹", isOn: $store.preferences.highlightVocab)
                            UnifiedRowDivider()
                            compactToggleRow(icon: "text.bubble", title: "自动翻译句段", isOn: $store.preferences.autoTranslateSelection)
                        }
                    }
                    .frame(maxWidth: 500, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, AppTheme.isPad ? 32 : 22)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
            }
            .compatibleInlineNavigationTitle("排版与朗读")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        store.savePreferences()
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("typography.doneButton")
                }
            }
        }
        .modifier(TypographySheetPresentationModifier())
        .onDisappear {
            store.savePreferences()
            AppDiagnostics.logger.log(
                .debug,
                module: "settings",
                event: "typography_updated",
                fields: [
                    "theme": .string(store.preferences.colorTheme.rawValue),
                    "font_size": .integer(Int64(store.preferences.fontSize)),
                    "line_spacing": .integer(Int64(store.preferences.lineSpacing)),
                    "serif": .bool(store.preferences.useSerifFont),
                    "bilingual_default": .bool(store.preferences.showBilingualDefault),
                    "accent": .string(store.preferences.speechAccent.rawValue),
                ]
            )
        }
    }

    @ViewBuilder
    private func typographySection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        typographySection(title: title, trailing: { EmptyView() }, content: content)
    }

    @ViewBuilder
    private func typographySection<Trailing: View, Content: View>(
        title: String,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(AppFont.sectionHeader)
                    .foregroundStyle(.secondary)
                Spacer()
                trailing()
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                content()
            }
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                    .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                    .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
            )
        }
    }

    private func typographyIconRow<Trailing: View>(
        icon: String,
        title: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 16.5, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 24, alignment: .center)

            Text(title)
                .font(AppFont.rowTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 8)

            trailing()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
    }

    private func compactToggleRow(icon: String, title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 16.5, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 24, alignment: .center)

            Toggle(title, isOn: isOn)
                .font(AppFont.rowTitle)
                .tint(toggleTintColor)
                .onChange(of: isOn.wrappedValue) { _ in
                    store.savePreferences()
                }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
    }

    private func compactStepperCapsule<DecLabel: View, IncLabel: View>(
        valueText: String,
        canDecrement: Bool,
        canIncrement: Bool,
        decrementAccessibilityLabel: String,
        incrementAccessibilityLabel: String,
        decrementId: String,
        incrementId: String,
        onDecrement: @escaping () -> Void,
        onIncrement: @escaping () -> Void,
        @ViewBuilder decrementLabel: () -> DecLabel,
        @ViewBuilder incrementLabel: () -> IncLabel
    ) -> some View {
        HStack(spacing: 0) {
            Button {
                guard canDecrement else { return }
                AppHaptics.selection()
                onDecrement()
            } label: {
                decrementLabel()
                    .foregroundStyle(canDecrement ? Color.primary : Color.secondary.opacity(0.4))
                    .frame(width: 39, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canDecrement)
            .accessibilityLabel(decrementAccessibilityLabel)
            .accessibilityIdentifier(decrementId)

            Rectangle()
                .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                .frame(width: 0.5, height: 14)

            Text(valueText)
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .frame(width: 58, height: 30)

            Rectangle()
                .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                .frame(width: 0.5, height: 14)

            Button {
                guard canIncrement else { return }
                AppHaptics.selection()
                onIncrement()
            } label: {
                incrementLabel()
                    .foregroundStyle(canIncrement ? Color.primary : Color.secondary.opacity(0.4))
                    .frame(width: 39, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canIncrement)
            .accessibilityLabel(incrementAccessibilityLabel)
            .accessibilityIdentifier(incrementId)
        }
        .background(
            Capsule(style: .continuous)
                .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
    }
}

private struct TypographySheetPresentationModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}
