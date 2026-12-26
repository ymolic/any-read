import AnyDiagnostics
import SwiftUI
import UIKit

/// Interactive FSRS-5 Spaced-Repetition Flashcard Studio.
/// Features active-recall cloze context sentences, multi-article encounter switching on flip,
/// 4-grade FSRS ratings (`Again / Hard / Good / Easy`) with real monospace interval previews,
/// and automatic end-of-session consolidation re-queue for `Again` cards.
public struct VocabReviewSheet: View {
    public let initialItems: [VocabItem]
    public let isScopedSession: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared

    private struct ReviewUndoEntry {
        let previousItemSnapshot: VocabItem
        let previousCheckInDates: [String]
        let previousIndex: Int
        let previousEncounterCursor: Int
        let previousReviewedCount: Int
        let previousGraduatedCount: Int
        let previousAgainRequeueCounts: [String: Int]
        let didAppendRequeue: Bool
    }

    @State private var queue: [VocabItem]
    @State private var currentIndex: Int = 0
    @State private var isRevealed: Bool = false
    @State private var encounterCursor: Int = 0
    @State private var reviewedCount: Int = 0
    @State private var graduatedInSession: Int = 0
    @State private var againRequeueCounts: [String: Int] = [:]
    @State private var undoStack: [ReviewUndoEntry] = []
    @State private var showClozeHint: Bool = true
    @State private var reviewTraceId: String = AppDiagnostics.newTraceId()
    @State private var reviewStartedAt: Double = AppDiagnostics.nowMonotonic()

    public init(items: [VocabItem], isScopedSession: Bool = false) {
        self.initialItems = items
        self.isScopedSession = isScopedSession
        self._queue = State(initialValue: items)
    }

    public nonisolated static func maskedHeadwordHint(for term: String) -> String {
        FSRSEngine.maskedHeadwordHint(for: term)
    }

    private var activeRecallMode: ReviewRecallMode {
        ReviewRecallMode(storedValue: store.preferences.reviewRecallMode)
    }

    private var currentItem: VocabItem? {
        guard currentIndex >= 0, currentIndex < queue.count else { return nil }
        let queued = queue[currentIndex]
        return store.vocabItems.first(where: { $0.id == queued.id }) ?? queued
    }

    private var isCompleted: Bool {
        queue.isEmpty || currentIndex >= queue.count
    }

    private var progressRatio: Double {
        guard !queue.isEmpty else { return 1.0 }
        let step = Double(currentIndex) + (isRevealed ? 0.5 : 0.15)
        return min(1.0, max(0.06, step / Double(queue.count)))
    }

    private func availableEncounters(for item: VocabItem) -> [VocabEncounter] {
        let nonEmpty = item.encounters.filter { !$0.sentence.isEmpty }
        if !nonEmpty.isEmpty { return nonEmpty }
        if !item.contextSentence.isEmpty {
            return [
                VocabEncounter(
                    articleId: item.sourceArticleId,
                    articleTitle: item.sourceTitle,
                    sourcePlatform: item.sourcePlatform,
                    sourceAuthor: item.sourceAuthor,
                    sentence: item.contextSentence,
                    seenAt: item.createdAt
                ),
            ]
        }
        return []
    }

    public var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                if isCompleted {
                    completionView
                } else if let item = currentItem {
                    VStack(spacing: 16) {
                        progressBarHeader
                            .padding(.horizontal, 20)
                            .padding(.top, 8)

                        flashcardBody(item)
                            .padding(.horizontal, 18)

                        Spacer(minLength: 4)

                        bottomActionBar(item)
                            .padding(.horizontal, 18)
                            .padding(.bottom, AppTheme.isPad ? 8 : 16)

                        if AppTheme.isPad {
                            Text("Space 翻面 · 1–4 评分 · R 发音 · ⌘Z 撤销")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .padding(.bottom, 10)
                        }
                    }
                    .frame(maxWidth: 680)
                    .background {
                        keyboardShortcutBridge(for: item)
                    }
                }
            }
            .compatibleInlineNavigationTitle(isScopedSession ? "本篇巩固" : "今日复习")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !undoStack.isEmpty {
                        Button {
                            undoLastRating()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text("撤销")
                                    .font(.system(size: 14, weight: .medium))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("撤销上一次评分")
                        .accessibilityIdentifier("review.undoButton")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        speech.stop()
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("review.closeButton")
                }
            }
        }
        .onAppear {
            let trace = AppDiagnostics.newTraceId()
            reviewTraceId = trace
            reviewStartedAt = AppDiagnostics.nowMonotonic()
            AppDiagnostics.logger.log(
                .info,
                module: "vocab",
                event: "review_started",
                traceId: trace,
                fields: ["queue_count": .integer(Int64(queue.count))]
            )
        }
        .onDisappear { speech.stop() }
    }

    private var progressBarHeader: some View {
        HStack(spacing: 10) {
            recallModeSwitcher

            GeometryReader { geo in
                let w = geo.size.width.isFinite ? max(0, geo.size.width) : 0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: max(progressRatio > 0 ? 8 : 0, w * progressRatio))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: progressRatio)
                }
            }
            .frame(height: 4)

            Text("\(currentIndex + 1) / \(queue.count)")
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("review.progressCounter")
        }
    }

    private var recallModeSwitcher: some View {
        HStack(spacing: 2) {
            recallModePill(mode: .recognition, id: "review.mode.recognition")
            recallModePill(mode: .clozeProduction, id: "review.mode.cloze")
        }
        .padding(2)
        .frame(height: 28)
        .background(
            Capsule(style: .continuous)
                .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
    }

    private func recallModePill(mode: ReviewRecallMode, id: String) -> some View {
        let active = activeRecallMode == mode
        return Button {
            guard activeRecallMode != mode else { return }
            AppHaptics.selection()
            AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                store.preferences.reviewRecallMode = mode.rawValue
                isRevealed = false
            }
            store.savePreferences()
            AppDiagnostics.logger.log(
                .debug,
                module: "vocab",
                event: "review_mode_changed",
                traceId: reviewTraceId,
                fields: ["mode": .string(mode.rawValue)]
            )
        } label: {
            Text(mode.shortTitle)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    Capsule(style: .continuous)
                        .fill(active ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme) : Color.clear)
                )
                .foregroundStyle(active ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme) : .secondary)
                .frame(minWidth: 42, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.displayName)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private func keyboardShortcutBridge(for item: VocabItem) -> some View {
        ZStack {
            Button("") {
                speech.speak(item.term, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
            }
            .keyboardShortcut("r", modifiers: [])

            if !undoStack.isEmpty {
                Button("") {
                    undoLastRating()
                }
                .keyboardShortcut("z", modifiers: [.command])

                Button("") {
                    undoLastRating()
                }
                .keyboardShortcut("z", modifiers: [])
            }

            if !isRevealed {
                Button("") {
                    revealCard()
                }
                .keyboardShortcut(.space, modifiers: [])

                Button("") {
                    revealCard()
                }
                .keyboardShortcut(.return, modifiers: [])
            } else {
                Button("") {
                    rateCurrent(item: item, rating: .again)
                }
                .keyboardShortcut("1", modifiers: [])

                Button("") {
                    rateCurrent(item: item, rating: .hard)
                }
                .keyboardShortcut("2", modifiers: [])

                Button("") {
                    rateCurrent(item: item, rating: .good)
                }
                .keyboardShortcut("3", modifiers: [])

                Button("") {
                    rateCurrent(item: item, rating: .easy)
                }
                .keyboardShortcut("4", modifiers: [])
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func resolvedCardMeaning(for item: VocabItem) -> String {
        if !item.meaning.isEmpty {
            return item.meaning
        }
        if item.itemType == "phrase" {
            return LocalDictionaryEngine.shared.lookupPhrase(item.term)?.translation ?? ""
        }
        return LocalDictionaryEngine.shared.lookupWord(item.term)?.translation ?? ""
    }

    private func flashcardBody(_ item: VocabItem) -> some View {
        let encounters = availableEncounters(for: item)
        let activeEncIdx = encounters.isEmpty ? 0 : (encounterCursor % encounters.count)
        let activeEnc: VocabEncounter? = encounters.isEmpty ? nil : encounters[activeEncIdx]
        let nowMs = FSRSEngine.currentEpochMS()
        let rPct = item.fsrsState == .new ? nil : Int((FSRSEngine.retrievability(of: item, at: nowMs) * 100.0).rounded())
        let isClozeMode = activeRecallMode == .clozeProduction
        let cardMeaning = resolvedCardMeaning(for: item)

        return VStack(alignment: .leading, spacing: 0) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 16) {
                    // Card Meta Row
                    HStack(spacing: 8) {
                        fsrsStatePill(item.fsrsState)
                        Text(item.itemType == "phrase" ? "短语" : "单词")
                            .font(AppFont.badge)
                            .foregroundStyle(.secondary)
                        if encounters.count > 1 {
                            Text("· \(encounters.count) 处语境")
                                .font(AppFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let rPct {
                            Text("提取率 \(rPct)%")
                                .font(AppFont.meta)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Headword / Masked Cloze Skeleton + Phonetic + Audio
                    VStack(alignment: .leading, spacing: 10) {
                        if isClozeMode && !isRevealed {
                            Text(Self.maskedHeadwordHint(for: item.term))
                                .font(.system(size: 26, weight: .bold, design: .monospaced))
                                .tracking(1.2)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("review.maskedHeadword")
                        } else {
                            Text(item.term)
                                .font(.system(size: 30, weight: .bold))
                                .tracking(-0.4)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("review.headword")
                        }

                        HStack(spacing: 10) {
                            Button {
                                speech.speak(item.term, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(store.preferences.speechAccent == .us ? "美" : "英")
                                        .font(.system(size: 11.5, weight: .semibold))
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.system(size: 10.5))
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(.primary)
                                .frame(minWidth: 52, minHeight: 40, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, -5)
                            .accessibilityLabel("朗读词条")
                            .accessibilityIdentifier("review.speakTermButton")

                            if isClozeMode && !isRevealed {
                                Text("首字母骨架 · 默写拼出原词")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                            } else if !item.phonetic.isEmpty {
                                Text("/\(item.phonetic)/")
                                    .font(.system(size: 14, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 4)

                    // Context Sentence (Cloze-masked on Front, Highlighted + Multi-Context Switcher on Back)
                    if let activeEnc, !activeEnc.sentence.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(isRevealed ? "真实语境" : "语境挖空")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.secondary)

                                if encounters.count > 1 && isRevealed {
                                    Button {
                                        AppHaptics.selection()
                                        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                                            encounterCursor = (encounterCursor + 1) % encounters.count
                                        }
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "arrow.triangle.2.circlepath")
                                                .font(.system(size: 9.5, weight: .semibold))
                                            Text("\(activeEncIdx + 1)/\(encounters.count)")
                                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                        }
                                        .padding(.horizontal, 9)
                                        .frame(height: 26)
                                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                        .foregroundStyle(.primary)
                                        .frame(minWidth: 44, minHeight: 34)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("review.switchEncounterButton")
                                }

                                Spacer()

                                if isRevealed {
                                    Button {
                                        speech.speak(activeEnc.sentence, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                                    } label: {
                                        Image(systemName: "speaker.wave.1")
                                            .font(.system(size: 13))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 44, height: 36)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("朗读原句")
                                } else {
                                    Button {
                                        AppHaptics.selection()
                                        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                                            showClozeHint.toggle()
                                        }
                                    } label: {
                                        Text(showClozeHint ? "隐藏提示" : "显示提示")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.leading, 8)
                                            .frame(minWidth: 44, minHeight: 36, alignment: .trailing)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("review.toggleHintButton")
                                }
                            }

                            if isRevealed {
                                Text(highlightedSentence(activeEnc.sentence, term: item.term))
                                    .font(.system(size: 15))
                                    .lineSpacing(4.5)
                                    .foregroundStyle(.primary.opacity(0.88))
                                    .fixedSize(horizontal: false, vertical: true)

                                let src = [
                                    activeEnc.sourcePlatform.isEmpty ? nil : AppTheme.platformLabel(activeEnc.sourcePlatform),
                                    activeEnc.articleTitle.isEmpty ? nil : activeEnc.articleTitle,
                                ].compactMap { $0 }.joined(separator: " · ")
                                if !src.isEmpty {
                                    Text(src)
                                        .font(AppFont.meta)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            } else if showClozeHint {
                                Text(clozeMaskedSentence(activeEnc.sentence, term: item.term))
                                    .font(.system(size: 15))
                                    .lineSpacing(4.5)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text(isClozeMode ? "已隐藏原句提示，凭中文释义默写原词" : "已隐藏原句提示，凭词头主动回忆")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .padding(.bottom, 13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme).opacity(0.75))
                        )
                    }

                    // Slot-stable Meaning & AI Note Section:
                    // Anchored directly below the context box in both Cloze front/back and Recognition back so flipping causes zero vertical teleportation.
                    let showMeaningBlock = (isClozeMode || isRevealed) && !cardMeaning.isEmpty
                    let showAINoteBlock = isRevealed && !item.aiNote.isEmpty

                    if showMeaningBlock || showAINoteBlock {
                        Rectangle()
                            .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                            .frame(height: 0.5)
                    }

                    if showMeaningBlock {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("核心释义")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(AnchoredLookupPopover.normalizeChinesePOS(cardMeaning))
                                .font(.system(size: 16.5, weight: .medium))
                                .lineSpacing(4.5)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if showAINoteBlock {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("AI 精讲笔记")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            RichMarkdownView(markdown: item.aiNote, fontSize: 14)
                        }
                    }

                    if !isRevealed {
                        Spacer(minLength: isClozeMode ? 24 : 48)
                        HStack {
                            Spacer()
                            Label(
                                isClozeMode ? "心中拼出英文后，轻触翻面核对" : "轻触卡片翻面核对释义",
                                systemImage: "hand.tap"
                            )
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.vertical, 20)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 22)
                .padding(.bottom, 34)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onTapGesture {
            if !isRevealed {
                revealCard()
            }
        }
        .accessibilityIdentifier("review.flipCard")
    }

    @ViewBuilder
    private func bottomActionBar(_ item: VocabItem) -> some View {
        if !isRevealed {
            Button {
                revealCard()
            } label: {
                Text("显示答案")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    )
                    .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("review.revealButton")
        } else {
            let previews = FSRSEngine.previewAllRatings(for: item)
            HStack(spacing: 8) {
                fsrsRatingButton(
                    rating: .again,
                    intervalText: previews[.again]?.intervalPreview ?? "10分",
                    tint: AppTheme.warmHighlight,
                    isPrimary: false,
                    id: "review.rateAgain"
                ) {
                    rateCurrent(item: item, rating: .again)
                }

                fsrsRatingButton(
                    rating: .hard,
                    intervalText: previews[.hard]?.intervalPreview ?? "1天",
                    tint: .primary,
                    isPrimary: false,
                    id: "review.rateHard"
                ) {
                    rateCurrent(item: item, rating: .hard)
                }

                fsrsRatingButton(
                    rating: .good,
                    intervalText: previews[.good]?.intervalPreview ?? "3天",
                    tint: AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme),
                    isPrimary: true,
                    id: "review.rateGood"
                ) {
                    rateCurrent(item: item, rating: .good)
                }

                fsrsRatingButton(
                    rating: .easy,
                    intervalText: previews[.easy]?.intervalPreview ?? "15天",
                    tint: .primary,
                    isPrimary: false,
                    id: "review.rateEasy"
                ) {
                    rateCurrent(item: item, rating: .easy)
                }
            }
        }
    }

    private func fsrsRatingButton(
        rating: FSRSRating,
        intervalText: String,
        tint: Color,
        isPrimary: Bool,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Text(rating.title)
                    .font(.system(size: 14.5, weight: .semibold))
                Text(intervalText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .opacity(isPrimary ? 0.84 : 0.68)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isPrimary
                          ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                          : AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(isPrimary ? Color.clear : AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
            )
            .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var completionView: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 48, weight: .regular))
                .foregroundStyle(.primary)

            VStack(spacing: 6) {
                Text(isScopedSession ? "本篇巩固完成" : "今日复习完成")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("review.completedTitle")
                Text(
                    store.streakDays > 0
                        ? "已完成 \(reviewedCount) 次回忆评分 · 稳固 \(graduatedInSession) 词 · 连续 \(store.streakDays) 天"
                        : "已完成 \(reviewedCount) 次回忆评分 · 稳固 \(graduatedInSession) 词"
                )
                    .font(.system(size: 14).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if !undoStack.isEmpty {
                Button {
                    undoLastRating()
                } label: {
                    Label("撤销最后一题评分", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("z", modifiers: [.command])
                .background {
                    Button("") {
                        undoLastRating()
                    }
                    .keyboardShortcut("z", modifiers: [])
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }

            HStack(spacing: 12) {
                Button {
                    if isScopedSession {
                        let ids = Set(initialItems.map(\.id))
                        let refreshedScoped = store.vocabItems.filter { ids.contains($0.id) }
                        queue = FSRSEngine.buildReviewQueue(
                            from: refreshedScoped.isEmpty ? initialItems : refreshedScoped,
                            includeAheadFallback: true
                        )
                    } else {
                        queue = FSRSEngine.buildReviewQueue(from: store.vocabItems, includeAheadFallback: true)
                    }
                    if queue.isEmpty { queue = initialItems }
                    currentIndex = 0
                    isRevealed = false
                    encounterCursor = 0
                    reviewedCount = 0
                    graduatedInSession = 0
                    againRequeueCounts = [:]
                    undoStack = []
                    let trace = AppDiagnostics.newTraceId()
                    reviewTraceId = trace
                    reviewStartedAt = AppDiagnostics.nowMonotonic()
                    AppDiagnostics.logger.log(
                        .info,
                        module: "vocab",
                        event: "review_restarted",
                        traceId: trace,
                        fields: ["queue_count": .integer(Int64(queue.count))]
                    )
                } label: {
                    Text("继续加练")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        )
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                Button {
                    dismiss()
                } label: {
                    Text(isScopedSession ? "返回阅读" : "返回生词本")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        )
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("review.doneAfterComplete")
            }
            .padding(.horizontal, 28)
            .padding(.top, 8)

            Spacer()
        }
        .padding(20)
    }

    private func revealCard() {
        AppHaptics.impactSoft()
        let anim: Animation? = reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)
        withAnimation(anim) {
            isRevealed = true
        }
    }

    private func rateCurrent(item: VocabItem, rating: FSRSRating) {
        speech.stop()
        let preSnapshot = store.vocabItems.first(where: { $0.id == item.id }) ?? item
        let preCheckInDates = store.preferences.reviewCheckInDates
        let preIndex = currentIndex
        let preEncounterCursor = encounterCursor
        let preReviewedCount = reviewedCount
        let preGraduatedCount = graduatedInSession
        let preAgainCounts = againRequeueCounts

        let result = store.rateVocabFSRS(id: item.id, rating: rating, traceId: reviewTraceId)
        let updatedItem = result?.0 ?? item
        let outcome = result?.1
        reviewedCount += 1

        var didRequeueAgain = false
        if rating == .again {
            let countSoFar = againRequeueCounts[item.id, default: 0]
            if countSoFar < 2 {
                againRequeueCounts[item.id] = countSoFar + 1
                queue.append(updatedItem)
                didRequeueAgain = true
            }
        } else if rating == .good || rating == .easy {
            graduatedInSession += 1
        }

        undoStack.append(ReviewUndoEntry(
            previousItemSnapshot: preSnapshot,
            previousCheckInDates: preCheckInDates,
            previousIndex: preIndex,
            previousEncounterCursor: preEncounterCursor,
            previousReviewedCount: preReviewedCount,
            previousGraduatedCount: preGraduatedCount,
            previousAgainRequeueCounts: preAgainCounts,
            didAppendRequeue: didRequeueAgain
        ))

        let isLastCard = (currentIndex + 1) >= queue.count
        if rating == .easy || isLastCard {
            AppHaptics.success()
        } else {
            AppHaptics.selection()
        }

        AppDiagnostics.logger.log(
            .debug,
            module: "vocab",
            event: "review_rated",
            traceId: reviewTraceId,
            fields: [
                "index": .integer(Int64(currentIndex)),
                "queue_count": .integer(Int64(queue.count)),
                "rating": .string(rating.code),
                "next_status": .string((outcome?.derivedStatus ?? updatedItem.status).rawValue),
                "requeued": .bool(didRequeueAgain),
            ]
        )

        if isLastCard {
            AppDiagnostics.logger.log(
                .info,
                module: "vocab",
                event: "review_completed",
                traceId: reviewTraceId,
                fields: [
                    "reviewed_count": .integer(Int64(reviewedCount)),
                    "mastered_count": .integer(Int64(graduatedInSession)),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: reviewStartedAt)),
                ]
            )
        }

        let anim: Animation? = reduceMotion ? nil : .easeOut(duration: 0.20)
        withAnimation(anim) {
            isRevealed = false
            encounterCursor = 0
            currentIndex += 1
        }
    }

    private func undoLastRating() {
        guard let last = undoStack.popLast() else { return }
        speech.stop()
        AppHaptics.selection()
        store.restoreVocabSnapshot(last.previousItemSnapshot, previousCheckInDates: last.previousCheckInDates)
        if last.didAppendRequeue, !queue.isEmpty {
            queue.removeLast()
        }
        if last.previousIndex >= 0 && last.previousIndex < queue.count {
            queue[last.previousIndex] = last.previousItemSnapshot
        }
        let anim: Animation? = reduceMotion ? nil : .easeOut(duration: 0.18)
        withAnimation(anim) {
            againRequeueCounts = last.previousAgainRequeueCounts
            reviewedCount = last.previousReviewedCount
            graduatedInSession = last.previousGraduatedCount
            currentIndex = last.previousIndex
            encounterCursor = last.previousEncounterCursor
            isRevealed = true
        }
    }

    private func fsrsStatePill(_ state: FSRSState) -> some View {
        let isDark = AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme)
        let isUrgent = (state == .new || state == .relearning)
        return HStack(spacing: 4) {
            if isUrgent {
                Circle().fill(AppTheme.warmHighlight).frame(width: 5, height: 5)
            }
            Text(state.displayName)
                .font(AppFont.badge)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(
                isUrgent
                    ? AppTheme.warmHighlight.opacity(isDark ? 0.18 : 0.12)
                    : AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
            )
        )
        .foregroundStyle(isUrgent ? AppTheme.warmHighlight : .secondary)
    }

    private func clozeMaskedSentence(_ sentence: String, term: String) -> AttributedString {
        var masked = sentence
        // Replace ALL inflected occurrences (sorted longest-first, curly-apostrophe & non-word boundary safe)
        // so sentences containing contractions ("don’t") or multiple forms ("fail" + "failed") never leak the answer.
        for cand in VocabDetailSheet.inflectedHighlightCandidates(for: term) {
            guard let termPattern = LookupDetailSheet.wholeTermRegexPattern(for: cand) else { continue }
            let pattern = "(?<!______)" + termPattern
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let nsRange = NSRange(location: 0, length: (masked as NSString).length)
                if regex.firstMatch(in: masked, range: nsRange) != nil {
                    masked = regex.stringByReplacingMatches(in: masked, range: nsRange, withTemplate: "______")
                }
            }
        }
        // Handle separable phrasal verbs (e.g. "figure out" -> "She figured the whole problem out")
        if !masked.contains("______") && term.contains(" ") {
            let stopParticles: Set<String> = ["a", "an", "the", "of", "to", "in", "on", "at", "for", "with", "it", "one"]
            let parts = term.split(whereSeparator: \.isWhitespace).map(String.init)
            for part in parts where part.count >= 2 {
                let cands = stopParticles.contains(part.lowercased())
                    ? [part]
                    : VocabDetailSheet.inflectedHighlightCandidates(for: part)
                for cand in cands {
                    guard let pattern = LookupDetailSheet.wholeTermRegexPattern(for: cand) else { continue }
                    if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                        let nsRange = NSRange(location: 0, length: (masked as NSString).length)
                        if regex.firstMatch(in: masked, range: nsRange) != nil {
                            masked = regex.stringByReplacingMatches(in: masked, range: nsRange, withTemplate: "______")
                            break
                        }
                    }
                }
            }
        }
        if !masked.contains("______"),
           let fallbackPattern = LookupDetailSheet.wholeTermRegexPattern(for: term),
           let regex = try? NSRegularExpression(pattern: fallbackPattern, options: [.caseInsensitive]) {
            let nsRange = NSRange(location: 0, length: (masked as NSString).length)
            masked = regex.stringByReplacingMatches(in: masked, range: nsRange, withTemplate: "______")
        }
        var attr = AttributedString(masked)
        var searchStart = attr.startIndex
        while searchStart < attr.endIndex,
              let r = attr[searchStart..<attr.endIndex].range(of: "______") {
            attr[r].font = .system(size: 15, weight: .semibold)
            attr[r].foregroundColor = AppTheme.warmHighlight
            searchStart = r.upperBound
        }
        return attr
    }

    private func highlightedSentence(_ sentence: String, term: String) -> AttributedString {
        var attr = AttributedString(sentence)
        for cand in VocabDetailSheet.inflectedHighlightCandidates(for: term) {
            if let r = LookupDetailSheet.findHighlightRange(of: cand, in: sentence, attributed: attr) {
                attr[r].font = .system(size: 15, weight: .semibold)
                attr[r].foregroundColor = AppTheme.warmHighlight
                break
            }
        }
        return attr
    }
}
