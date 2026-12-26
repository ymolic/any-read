import AnyDiagnostics
import SwiftUI
import UIKit

/// Bridge to Apple's built-in system Oxford / bilingual dictionary (`UIReferenceLibraryViewController`).
public struct SystemDictionaryView: UIViewControllerRepresentable {
    public let term: String

    public init(term: String) {
        self.term = term
    }

    public func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }

    public func updateUIViewController(_ uiViewController: UIReferenceLibraryViewController, context: Context) {}
}

/// Proposes `maxHeight` vertically to its child (`ViewThatFits`) while reporting the child's exact intrinsic height (`<= maxHeight`)
/// back to parent stacks — preventing `.frame(maxHeight:)` from greedily expanding inside full-screen `ZStack` proposals.
@available(iOS 16.0, *)
private struct MaxHeightProposingLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let childSize = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: maxHeight))
        return CGSize(width: childSize.width, height: min(childSize.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: maxHeight)
        )
    }
}

private final class StreamDeltaCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: String = ""
    private var flushTask: Task<Void, Never>? = nil
    private var cancelled: Bool = false

    func enqueue(_ delta: String, flush: @escaping @MainActor @Sendable (String) -> Void) {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        pending += delta
        if flushTask == nil {
            flushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 33_000_000)
                guard !Task.isCancelled, let self else { return }
                if let batch = self.drainForFlush(), !batch.isEmpty {
                    flush(batch)
                }
            }
        }
        lock.unlock()
    }

    private func drainForFlush() -> String? {
        lock.lock()
        defer { lock.unlock() }
        flushTask = nil
        guard !cancelled else {
            pending = ""
            return nil
        }
        let batch = pending
        pending = ""
        return batch
    }

    func cancel() {
        lock.lock()
        cancelled = true
        pending = ""
        let task = flushTask
        flushTask = nil
        lock.unlock()
        task?.cancel()
    }
}

// MARK: - Compact In-Place Floating Popover Card (Anchors directly to tapped word without shifting body scroll)

public struct AnchoredLookupPopover: View {
    public let article: ReadArticle
    @Binding public var selection: LookupSelection
    public let onDismiss: () -> Void
    public let onOpenDetail: (_ autoStartAI: Bool) -> Void
    public let onPlaySentenceAudio: ((_ sentenceId: String, _ paragraphIndex: Int) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared

    @State private var localEntry: LocalDictEntry? = nil
    @State private var translatedText: String = ""
    @State private var isTranslating: Bool = false
    @State private var translationError: String? = nil
    @State private var translateTask: Task<Void, Never>? = nil
    @State private var lookupTraceId: String = AppDiagnostics.newTraceId()
    @State private var showPastEncounters: Bool = false

    public init(
        article: ReadArticle,
        selection: Binding<LookupSelection>,
        onDismiss: @escaping () -> Void,
        onOpenDetail: @escaping (_ autoStartAI: Bool) -> Void,
        onPlaySentenceAudio: ((_ sentenceId: String, _ paragraphIndex: Int) -> Void)? = nil
    ) {
        self.article = article
        self._selection = selection
        self.onDismiss = onDismiss
        self.onOpenDetail = onOpenDetail
        self.onPlaySentenceAudio = onPlaySentenceAudio
    }

    private var selectionIdentity: String {
        "\(article.id)|\(selection.activeScope.rawValue)|\(selection.rangeKey)"
    }

    private var savedVocabItem: VocabItem? {
        guard selection.activeScope == .word || selection.activeScope == .phrase else { return nil }
        return store.matchingSavedVocab(for: selection.activeText, lemmaHint: localEntry?.lemmaOf)
    }

    private var isDark: Bool {
        AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Cross-article linkage bar when tapping an already-saved vocabulary word/phrase (or its inflection)
            if let saved = savedVocabItem, (selection.activeScope == .word || selection.activeScope == .phrase) {
                savedEncounterLinkageBar(saved)
            }

            // Row 1: Term / Scope title + single concise exam badge + favorite / speak
            topRow

            // Row 2: Phonetic & audio pill (+ quick phrase jump pill when tapping a word inside a phrase)
            if selection.activeScope == .word || selection.activeScope == .phrase {
                phoneticAndPhraseRow
            }

            // Row 3: Concise primary meaning or translation (strictly zero verbose prose)
            primaryMeaningBlock

            Divider()
                .background(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))

            // Row 4: Clean single-row footer — Detail link + 4-level micro switcher + AI pill
            footerBar
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(AppTheme.popoverBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.75)
        )
        .shadow(
            color: isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.10),
            radius: isDark ? 18 : 16,
            x: 0,
            y: 6
        )
        .onAppear { loadQuickLookup() }
        .onChange(of: selectionIdentity) { _ in
            showPastEncounters = false
            loadQuickLookup()
        }
        .onDisappear { translateTask?.cancel() }
    }

    @ViewBuilder
    private func savedEncounterLinkageBar(_ saved: VocabItem) -> some View {
        let count = max(1, saved.encounters.count)
        let hasCurrentSentence = selection.sentence.text.isEmpty
            || saved.containsEncounter(articleId: article.id, sentence: selection.sentence.text)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    guard !saved.encounters.isEmpty else { return }
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                        showPastEncounters.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(AppTheme.warmHighlight)
                            .frame(width: 5.5, height: 5.5)
                        Text("已收录 · 见过 \(count) 次")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        if !saved.encounters.isEmpty {
                            Image(systemName: showPastEncounters ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    )
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("popover.encounterToggle")

                Spacer(minLength: 4)

                if !hasCurrentSentence {
                    Button {
                        AppHaptics.success()
                        let enc = VocabEncounter(
                            articleId: article.id,
                            articleTitle: article.title,
                            sourcePlatform: article.sourcePlatform,
                            sourceAuthor: article.sourceAuthor,
                            sentence: selection.sentence.text,
                            paragraphIndex: selection.paragraphIndex
                        )
                        _ = store.appendVocabEncounter(vocabId: saved.id, encounter: enc, traceId: lookupTraceId)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("收入本句")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(
                            Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        )
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("popover.appendEncounterButton")
                } else {
                    Text("已含本句")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }

            if showPastEncounters && !saved.encounters.isEmpty {
                if #available(iOS 16.0, *) {
                    MaxHeightProposingLayout(maxHeight: 128) {
                        ViewThatFits(in: .vertical) {
                            pastEncountersRows(saved.encounters)
                            ScrollView(.vertical, showsIndicators: true) {
                                pastEncountersRows(saved.encounters)
                            }
                            .frame(height: 128)
                        }
                    }
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        pastEncountersRows(saved.encounters)
                    }
                    .frame(height: saved.encounters.count <= 1 ? 62 : 128)
                }
            }
        }
    }

    private func pastEncountersRows(_ encounters: [VocabEncounter]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(encounters) { enc in
                VStack(alignment: .leading, spacing: 2) {
                    let meta = [
                        enc.sourcePlatform.isEmpty ? nil : AppTheme.platformLabel(enc.sourcePlatform),
                        enc.articleTitle.isEmpty ? nil : enc.articleTitle,
                    ].compactMap { $0 }.joined(separator: " · ")
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(enc.sentence)
                        .font(.system(size: 12.5))
                        .lineSpacing(2)
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                )
            }
        }
    }

    private var topRow: some View {
        HStack(alignment: .center, spacing: 8) {
            if selection.activeScope == .word || selection.activeScope == .phrase {
                Text(selection.activeText)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(AppTheme.warmHighlight)
                    .lineLimit(2)

                if let firstBadge = localEntry?.examBadges.first(where: { $0 != "Oxford 3000" }) ?? localEntry?.examBadges.first {
                    Text(firstBadge)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        )
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button {
                    AppHaptics.impactLight()
                    toggleSaveVocab()
                } label: {
                    let isSaved = savedVocabItem != nil
                    Image(systemName: isSaved ? "star.fill" : "star")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(isSaved ? AppTheme.warmHighlight : .secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收藏")
                .accessibilityIdentifier("popover.starButton")
            } else {
                Text(selection.activeScope == .sentence ? "整句译文" : "整段译文")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer()

                if let playTrack = onPlaySentenceAudio {
                    Button {
                        AppHaptics.impactLight()
                        playTrack(selection.sentence.id, selection.paragraphIndex)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text(article.resolvedAudioSource.badgeTitle)
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("popover.playTrackSentenceButton")
                }

                Button {
                    speech.speak(selection.activeText, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                } label: {
                    Image(systemName: speech.isSpeaking ? "speaker.wave.3.fill" : "speaker.wave.2")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("朗读")
                .accessibilityIdentifier("popover.speakScopeButton")
            }
        }
    }

    private var phoneticAndPhraseRow: some View {
        let showPhraseControls = selection.activeScope == .phrase
            && (selection.canExpandLeft || selection.canExpandRight || selection.isExpandedPhrase)
        let hasPhoneticOrAudioMeta = onPlaySentenceAudio != nil
            || (localEntry?.phonetic.isEmpty == false)
            || (localEntry?.lemmaOf?.isEmpty == false)

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Button {
                    speech.speak(selection.activeText, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                } label: {
                    HStack(spacing: 5) {
                        HStack(spacing: 2) {
                            Text(store.preferences.speechAccent == .us ? "美" : "英")
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 9))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.secondary)

                        if let ph = localEntry?.phonetic, !ph.isEmpty {
                            Text("/\(ph)/")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .buttonStyle(.plain)

                if let base = localEntry?.lemmaOf, !base.isEmpty {
                    Text("← \(base)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                if let playTrack = onPlaySentenceAudio {
                    Button {
                        AppHaptics.impactLight()
                        playTrack(selection.sentence.id, selection.paragraphIndex)
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9, weight: .bold))
                            Text("播原句")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("popover.playOriginalSentencePill")
                }

                if selection.activeScope == .word, let ph = selection.matchedPhrase {
                    Button {
                        AppHaptics.selection()
                        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                            selection.activateScope(.phrase)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(ph.text)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                } else if showPhraseControls && !hasPhoneticOrAudioMeta {
                    popoverPhraseSpanButtons
                }
            }

            if showPhraseControls && hasPhoneticOrAudioMeta {
                HStack(spacing: 6) {
                    popoverPhraseSpanButtons
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var popoverPhraseSpanButtons: some View {
        HStack(spacing: 4) {
            if selection.canExpandLeft {
                Button {
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                        selection.expandLeft()
                    }
                } label: {
                    Text("‹左扩")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("向左扩词")
                .accessibilityIdentifier("popover.expandLeft")
            }
            if selection.canExpandRight {
                Button {
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                        selection.expandRight()
                    }
                } label: {
                    Text("右扩›")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("向右扩词")
                .accessibilityIdentifier("popover.expandRight")
            }
            if selection.isExpandedPhrase {
                Button {
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                        selection.shrinkSelection()
                    }
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("缩回选词")
                .accessibilityIdentifier("popover.shrinkPhrase")
            }
        }
    }

    @ViewBuilder
    private var primaryMeaningBlock: some View {
        switch selection.activeScope {
        case .word:
            if let entry = localEntry, !entry.translation.isEmpty {
                Text(Self.normalizeChinesePOS(entry.translation))
                    .font(.system(size: 15, weight: .regular))
                    .lineSpacing(4)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !translatedText.isEmpty {
                Text(translatedText)
                    .font(.system(size: 15))
                    .lineSpacing(4)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
            } else if isTranslating {
                ProgressView().scaleEffect(0.8)
            } else {
                Text(translationError ?? "—")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }

        case .phrase:
            let prebuilt = selection.prebuiltZh
            let dictTrans = localEntry?.translation ?? ""
            let display = !prebuilt.isEmpty ? prebuilt : (!dictTrans.isEmpty ? dictTrans : translatedText)
            if !display.isEmpty {
                Text(display)
                    .font(.system(size: 15))
                    .lineSpacing(4)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            } else if isTranslating {
                ProgressView().scaleEffect(0.8)
            } else {
                Text(translationError ?? "—")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }

        case .sentence, .paragraph:
            if !translatedText.isEmpty {
                if #available(iOS 16.0, *) {
                    MaxHeightProposingLayout(maxHeight: 136) {
                        ViewThatFits(in: .vertical) {
                            Text(translatedText)
                                .font(.system(size: 15))
                                .lineSpacing(4)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)

                            ScrollView(.vertical, showsIndicators: true) {
                                Text(translatedText)
                                    .font(.system(size: 15))
                                    .lineSpacing(4)
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(height: 136)
                        }
                    }
                } else if translatedText.count <= 140 {
                    Text(translatedText)
                        .font(.system(size: 15))
                        .lineSpacing(4)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(translatedText)
                            .font(.system(size: 15))
                            .lineSpacing(4)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(height: 136)
                }
            } else if isTranslating {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text(store.primaryTranslationConfig.kind.shortName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Text(translationError ?? "未配置翻译引擎")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重试") {
                        runQuickTranslation()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Button {
                onOpenDetail(false)
            } label: {
                HStack(spacing: 3) {
                    Text("详细释义")
                        .font(.system(size: 13.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.primary.opacity(0.75))
                .padding(.trailing, 4)
                .frame(height: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("popover.detailButton")

            Spacer(minLength: 4)

            // Compact monochrome 4-scope segmented switcher
            HStack(spacing: 2) {
                ForEach(LookupScope.allCases) { scope in
                    let isSelected = selection.activeScope == scope
                    let hasPhraseDot = (scope == .phrase && selection.matchedPhrase != nil && !isSelected)
                    Button {
                        AppHaptics.selection()
                        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                            selection.activateScope(scope)
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(shortScopeTitle(scope))
                                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            if hasPhraseDot {
                                Circle()
                                    .fill(AppTheme.warmHighlight)
                                    .frame(width: 4, height: 4)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(
                                isSelected
                                    ? AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                    : Color.clear
                            )
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isSelected ? AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme) : Color.clear,
                                lineWidth: 0.5
                            )
                        )
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("popover.scope.\(scope.rawValue)")
                }
            }
            .padding(2.5)
            .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))

            Button {
                onOpenDetail(true)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("AI")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 11)
                .frame(height: 32)
                .background(
                    Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                )
                .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("popover.aiButton")
        }
    }

    private func shortScopeTitle(_ scope: LookupScope) -> String {
        switch scope {
        case .word: return "词"
        case .phrase: return "语"
        case .sentence: return "句"
        case .paragraph: return "段"
        }
    }

    private func loadQuickLookup() {
        translateTask?.cancel()
        isTranslating = false
        translationError = nil
        let trace = AppDiagnostics.newTraceId()
        lookupTraceId = trace

        let resolvedEntry: LocalDictEntry?
        switch selection.activeScope {
        case .word:
            resolvedEntry = LocalDictionaryEngine.shared.lookupWord(selection.activeText)
        case .phrase:
            resolvedEntry = LocalDictionaryEngine.shared.lookupPhrase(selection.activeText)
        case .sentence, .paragraph:
            resolvedEntry = nil
        }
        localEntry = resolvedEntry

        if let cached = store.cachedAnnotation(
            articleId: article.id,
            scope: selection.activeScope,
            rangeKey: selection.rangeKey,
            kind: "translation",
            engineId: store.preferences.primaryTranslationEngine.rawValue
        ) ?? store.cachedAnnotation(
            articleId: article.id,
            scope: selection.activeScope,
            rangeKey: selection.rangeKey,
            kind: "translation",
            engineId: nil
        ) {
            translatedText = cached.resultText
            AppDiagnostics.logger.log(
                .debug,
                module: "lookup",
                event: "quick_resolved",
                traceId: trace,
                fields: [
                    "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                    "scope": .string(selection.activeScope.rawValue),
                    "dict_hit": .bool(resolvedEntry != nil),
                    "lemma_hit": .bool(resolvedEntry?.lemmaOf != nil),
                    "source": .string("cache"),
                ]
            )
            return
        }

        if !selection.prebuiltZh.isEmpty {
            translatedText = selection.prebuiltZh
            AppDiagnostics.logger.log(
                .debug,
                module: "lookup",
                event: "quick_resolved",
                traceId: trace,
                fields: [
                    "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                    "scope": .string(selection.activeScope.rawValue),
                    "dict_hit": .bool(resolvedEntry != nil),
                    "lemma_hit": .bool(resolvedEntry?.lemmaOf != nil),
                    "source": .string("prebuilt"),
                ]
            )
            return
        }

        translatedText = ""
        let needsAutoTranslate = (selection.activeScope == .sentence || selection.activeScope == .paragraph)
            || (selection.activeScope == .phrase && (resolvedEntry?.translation.isEmpty ?? true))
            || (selection.activeScope == .word && resolvedEntry == nil)
        let willAutoTranslate = needsAutoTranslate && store.preferences.autoTranslateSelection

        AppDiagnostics.logger.log(
            .debug,
            module: "lookup",
            event: "quick_resolved",
            traceId: trace,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                "scope": .string(selection.activeScope.rawValue),
                "dict_hit": .bool(resolvedEntry != nil),
                "lemma_hit": .bool(resolvedEntry?.lemmaOf != nil),
                "source": .string(willAutoTranslate ? "auto_translate" : "dict_only"),
            ]
        )

        if willAutoTranslate {
            runQuickTranslation()
        }
    }

    private func runQuickTranslation() {
        translateTask?.cancel()
        let cfg = store.primaryTranslationConfig
        guard cfg.isReady && (cfg.kind != .llm || (store.activeLLMProvider?.hasAPIKey == true)) else {
            return
        }
        let targetText = selection.activeText
        let ctxText = selection.contextText
        let scope = selection.activeScope
        let rangeKey = selection.rangeKey
        let articleId = article.id
        let activeLLM = store.activeLLMProvider
        let trace = lookupTraceId

        isTranslating = true
        translationError = nil
        translateTask = Task {
            do {
                let res = try await TranslationService.shared.translate(
                    text: targetText,
                    context: ctxText,
                    config: cfg,
                    activeLLM: activeLLM,
                    traceId: trace
                )
                guard !Task.isCancelled else { return }
                translatedText = res.translatedText
                isTranslating = false
                store.saveAnnotation(
                    articleId: articleId,
                    scope: scope,
                    rangeKey: rangeKey,
                    kind: "translation",
                    engineId: res.engineId,
                    sourceText: targetText,
                    resultText: res.translatedText,
                    traceId: trace
                )
            } catch {
                guard !Task.isCancelled else { return }
                isTranslating = false
                translationError = error.localizedDescription
            }
        }
    }

    public static func normalizeChinesePOS(_ raw: String) -> String {
        raw.components(separatedBy: "\n")
            .map { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("a. ") { return "adj. " + t.dropFirst(3) }
                if t.hasPrefix("a.") { return "adj. " + t.dropFirst(2).trimmingCharacters(in: .whitespaces) }
                return line
            }
            .joined(separator: "\n")
    }

    private func toggleSaveVocab() {
        if let existing = savedVocabItem {
            store.deleteVocab(id: existing.id, traceId: lookupTraceId)
            return
        }
        let meaning = localEntry?.translation.isEmpty == false
            ? Self.normalizeChinesePOS(localEntry?.translation ?? "")
            : (translatedText.isEmpty ? selection.prebuiltZh : translatedText)
        store.saveVocabItem(VocabItem(
            term: selection.activeText,
            itemType: selection.activeScope == .phrase ? "phrase" : "word",
            phonetic: localEntry?.phonetic ?? "",
            meaning: meaning,
            status: .new,
            contextSentence: selection.sentence.text,
            sourceArticleId: article.id,
            sourceTitle: article.title,
            sourcePlatform: article.sourcePlatform,
            sourceAuthor: article.sourceAuthor,
            paragraphIndex: selection.paragraphIndex
        ), traceId: lookupTraceId)
    }
}

// MARK: - Full Detail Inspector Sheet (Opened on tap "详细释义 >" or "✨ AI", never moves body scroll)

public struct LookupDetailSheet: View {
    public let article: ReadArticle
    @Binding public var selection: LookupSelection
    public let autoStartAI: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared

    @State private var localEntry: LocalDictEntry? = nil
    @State private var activeTranslator: TranslationEngineKind = ReadLibraryStore.shared.preferences.primaryTranslationEngine
    @State private var translationText: String = ""
    @State private var translationSourceLabel: String = ""
    @State private var isTranslating: Bool = false
    @State private var translationError: String? = nil

    @State private var aiText: String = ""
    @State private var aiEngineLabel: String = ""
    @State private var aiFocusMode: AIExplainFocusMode = .context
    @State private var isExplaining: Bool = false
    @State private var aiError: String? = nil
    @State private var explainTask: Task<Void, Never>? = nil
    @State private var translateTask: Task<Void, Never>? = nil
    @State private var showSystemDict: Bool = false
    @State private var copiedToast: String? = nil
    @State private var expandAllEnglishDefs: Bool = false
    @State private var detailTraceId: String = AppDiagnostics.newTraceId()
    @State private var activeExplainTraceId: String = ""

    public init(article: ReadArticle, selection: Binding<LookupSelection>, autoStartAI: Bool = false) {
        self.article = article
        self._selection = selection
        self.autoStartAI = autoStartAI
    }

    private var selectionIdentity: String {
        "\(article.id)|\(selection.activeScope.rawValue)|\(selection.rangeKey)"
    }

    private var savedVocabItem: VocabItem? {
        guard selection.activeScope == .word || selection.activeScope == .phrase else { return nil }
        return store.matchingSavedVocab(for: selection.activeText, lemmaHint: localEntry?.lemmaOf)
    }

    public var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 14) {
                        scopeSegmentedBar
                        targetCard
                        if let saved = savedVocabItem, (selection.activeScope == .word || selection.activeScope == .phrase) {
                            detailEncountersCard(saved)
                        }
                        if selection.activeScope == .word || selection.activeScope == .phrase {
                            dictionaryCard
                        }
                        translationCard
                        aiExplainCard
                    }
                    .padding(16)
                }
            }
            .compatibleInlineNavigationTitle("详细释义")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("detail.doneButton")
                }
            }
            .sheet(isPresented: $showSystemDict) {
                SystemDictionaryView(term: selection.activeText)
            }
        }
        .onAppear {
            activeTranslator = store.preferences.primaryTranslationEngine
            refreshState(triggerAI: autoStartAI)
        }
        .onChange(of: selectionIdentity) { _ in
            expandAllEnglishDefs = false
            aiFocusMode = .context
            refreshState(triggerAI: false)
        }
        .onDisappear {
            activeExplainTraceId = ""
            explainTask?.cancel()
            translateTask?.cancel()
        }
        .onChange(of: store.activeSessionResetToken) { _ in
            activeExplainTraceId = ""
            explainTask?.cancel()
            translateTask?.cancel()
            dismiss()
        }
    }

    private var scopeSegmentedBar: some View {
        HStack(spacing: 4) {
            ForEach(LookupScope.allCases) { scope in
                let active = selection.activeScope == scope
                Button {
                    AppHaptics.selection()
                    AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                        selection.activateScope(scope)
                    }
                } label: {
                    Text(scope.title)
                        .font(.system(size: 13.5, weight: active ? .semibold : .regular))
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(
                            Capsule(style: .continuous)
                                .fill(active ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme) : Color.clear)
                        )
                        .foregroundStyle(active ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme) : .secondary)
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("detail.scope.\(scope.rawValue)")
            }
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
    }

    private var targetCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(selection.activeText)
                        .font(selection.activeScope == .word || selection.activeScope == .phrase
                              ? .system(size: 22, weight: .bold)
                              : .system(size: 16, weight: .medium))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)

                    if let entry = localEntry, (selection.activeScope == .word || selection.activeScope == .phrase) {
                        HStack(spacing: 8) {
                            if !entry.phonetic.isEmpty {
                                Text("/\(entry.phonetic)/")
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if let base = entry.lemmaOf {
                                Text("\(entry.formLabel ?? "原型") · \(base)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    Button {
                        speech.speak(selection.activeText, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                    } label: {
                        Image(systemName: speech.isSpeaking ? "speaker.wave.3.fill" : "speaker.wave.2")
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("朗读")

                    if selection.activeScope == .word || selection.activeScope == .phrase {
                        let isSaved = savedVocabItem != nil
                        Button {
                            AppHaptics.impactLight()
                            toggleSaveVocab()
                        } label: {
                            Image(systemName: isSaved ? "star.fill" : "star")
                                .font(.system(size: 15, weight: .medium))
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(isSaved ? AppTheme.warmHighlight : .primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isSaved ? "取消收藏" : "收藏到生词本")
                    }
                }
            }

            if selection.activeScope == .word || selection.activeScope == .phrase {
                HStack(spacing: 8) {
                    if selection.canExpandLeft {
                        Button {
                            AppHaptics.selection()
                            selection.expandLeft()
                            logSpanAdjustment("expand_left")
                        } label: {
                            Label("左扩词", systemImage: "arrow.left")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail.expandLeft")
                    }
                    if selection.canExpandRight {
                        Button {
                            AppHaptics.selection()
                            selection.expandRight()
                            logSpanAdjustment("expand_right")
                        } label: {
                            Label("右扩词", systemImage: "arrow.right")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail.expandRight")
                    }
                    if selection.isExpandedPhrase {
                        Button {
                            AppHaptics.selection()
                            selection.shrinkSelection()
                            logSpanAdjustment("shrink")
                        } label: {
                            Label("缩回", systemImage: "arrow.uturn.backward")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail.shrinkPhrase")

                        Button {
                            AppHaptics.selection()
                            selection.resetToTappedWord()
                            logSpanAdjustment("reset")
                        } label: {
                            Text("重置")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 9)
                                .frame(height: 30)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }

                // Highlighted original context sentence with 1-tap speak sentence button
                if !selection.sentence.text.isEmpty {
                    Rectangle()
                        .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                        .frame(height: 0.5)
                        .padding(.top, 2)

                    HStack(alignment: .top, spacing: 8) {
                        Text(highlightedContextSentence(selection.sentence.text, terms: [selection.activeText]))
                            .font(.system(size: 13.5))
                            .lineSpacing(3.5)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            speech.speak(selection.sentence.text, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                        } label: {
                            Image(systemName: "speaker.wave.1")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("朗读原句")
                    }
                }
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private var dictionaryCard: some View {
        let matchedPhrase: DetectedPhraseSpan? = {
            guard let ph = selection.matchedPhrase,
                  selection.activeScope == .phrase,
                  ph.text.lowercased() == selection.activeText.lowercased()
            else { return nil }
            return ph
        }()
        let hasHeaderLemma = (localEntry?.lemmaOf != nil)
        let cleanedNote = Self.cleanRedundantLemmaNote(matchedPhrase?.note ?? "", hasHeaderLemma: hasHeaderLemma)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("词典")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: selection.activeText) {
                    Button("系统词典") {
                        AppDiagnostics.logger.log(
                            .debug,
                            module: "lookup",
                            event: "system_dict_opened",
                            traceId: detailTraceId,
                            fields: ["source": .string("detail_sheet"), "scope": .string(selection.activeScope.rawValue)]
                        )
                        showSystemDict = true
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                }
            }

            if let entry = localEntry {
                if !entry.examBadges.isEmpty || entry.collins > 0 {
                    AdaptiveTagFlow(spacing: 6) {
                        if entry.collins > 0 {
                            Text("Collins " + String(repeating: "★", count: min(5, entry.collins)))
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(entry.examBadges, id: \.self) { badge in
                            Text(badge)
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                let unifiedZh = Self.mergePhraseAndDictTranslation(
                    phraseZh: matchedPhrase?.zh ?? "",
                    dictTranslation: AnchoredLookupPopover.normalizeChinesePOS(entry.translation),
                    hasHeaderLemma: hasHeaderLemma
                )
                if !unifiedZh.isEmpty {
                    Text(unifiedZh)
                        .font(.system(size: 15, weight: .regular))
                        .lineSpacing(4)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }

                if !cleanedNote.isEmpty {
                    Text(cleanedNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                let engLines = LocalDictionaryEngine.formatEnglishDefinitions(entry.definition)
                if !engLines.isEmpty {
                    let visibleLines = expandAllEnglishDefs ? engLines : Array(engLines.prefix(3))
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(visibleLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 12.5))
                                .lineSpacing(3)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if engLines.count > 3 {
                            Button {
                                AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                                    expandAllEnglishDefs.toggle()
                                }
                            } label: {
                                Text(expandAllEnglishDefs ? "收起英文释义" : "展开全部 \(engLines.count) 条英文释义")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.7))
                                    .padding(.top, 2)
                                    .frame(minHeight: 30, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if let ph = matchedPhrase, !ph.zh.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(ph.zh)
                        .font(.system(size: 15, weight: .regular))
                        .lineSpacing(4)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                    if !cleanedNote.isEmpty {
                        Text(cleanedNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("词库未收录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private var translationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("翻译")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !translationSourceLabel.isEmpty {
                    Text(translationSourceLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isTranslating {
                    ProgressView().scaleEffect(0.75)
                } else {
                    Button {
                        runTranslation(engine: activeTranslator, forceRefresh: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重新翻译")
                }
            }

            let engines = store.enabledTranslationConfigs.isEmpty ? [store.primaryTranslationConfig] : store.enabledTranslationConfigs
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(engines) { cfg in
                        let isCur = activeTranslator == cfg.kind
                        Button {
                            activeTranslator = cfg.kind
                            runTranslation(engine: cfg.kind, forceRefresh: false)
                        } label: {
                            Text(cfg.kind.shortName)
                                .font(.caption2.weight(isCur ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(
                                        isCur
                                            ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                            : AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                    )
                                )
                                .foregroundStyle(
                                    isCur
                                        ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                        : .secondary
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !translationText.isEmpty {
                Text(translationText)
                    .font(.system(size: 14.5))
                    .lineSpacing(4.5)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            } else if let err = translationError {
                Text(err)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
            } else if !isTranslating {
                Button {
                    runTranslation(engine: activeTranslator, forceRefresh: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("点按获取 \(activeTranslator.shortName) 语境译文")
                            .font(.system(size: 13))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private var aiExplainCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("AI 精讲")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !aiEngineLabel.isEmpty {
                    Text(aiEngineLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isExplaining {
                    Button("停止") {
                        activeExplainTraceId = ""
                        explainTask?.cancel()
                        isExplaining = false
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(minHeight: 32)
                } else {
                    Button {
                        runAIExplain(forceRefresh: !aiText.isEmpty)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                            Text(aiText.isEmpty ? "生成精讲" : "重新生成")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("detail.aiButton")
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(AIExplainFocusMode.allCases) { mode in
                        let isSelected = aiFocusMode == mode
                        Button {
                            guard aiFocusMode != mode else { return }
                            AppHaptics.selection()
                            aiFocusMode = mode
                            loadCachedOrTriggerFocusMode(mode)
                        } label: {
                            Text(mode.title)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(
                                    Capsule().fill(
                                        isSelected
                                            ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                            : AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                    )
                                )
                                .foregroundStyle(
                                    isSelected
                                        ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                        : .secondary
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail.aiMode.\(mode.rawValue)")
                    }
                }
            }

            if !aiText.isEmpty {
                RichMarkdownView(markdown: aiText, fontSize: 14.5, isStreaming: isExplaining)

                Rectangle()
                    .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                    .frame(height: 0.5)
                    .padding(.top, 2)

                HStack(spacing: 16) {
                    Button {
                        UIPasteboard.general.string = aiText
                        flashToast("已复制")
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("detail.copyAI")

                    Button {
                        UIPasteboard.general.string = buildKBMarkdown()
                        AppDiagnostics.logger.log(
                            .info,
                            module: "lookup",
                            event: "kb_markdown_copied",
                            traceId: detailTraceId,
                            fields: ["scope": .string(selection.activeScope.rawValue)]
                        )
                        flashToast("已复制 Markdown")
                    } label: {
                        Label("知识库笔记", systemImage: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("detail.copyKB")

                    if selection.activeScope == .word || selection.activeScope == .phrase {
                        Button {
                            syncAINoteToVocab()
                        } label: {
                            Label(savedVocabItem != nil ? "同步生词" : "存为生词", systemImage: savedVocabItem != nil ? "checkmark.circle" : "star")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail.syncVocabNote")
                    }

                    Spacer()
                    if let copiedToast {
                        Text(copiedToast)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let err = aiError {
                Text(err)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
            } else if isExplaining {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.85)
                    Text("正在生成语境精讲…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    // MARK: - Actions

    private func logSpanAdjustment(_ action: String) {
        let span = max(1, selection.selectedEndTokenIndex - selection.selectedStartTokenIndex + 1)
        AppDiagnostics.logger.log(
            .debug,
            module: "lookup",
            event: "span_adjusted",
            traceId: detailTraceId,
            fields: [
                "action": .string(action),
                "scope": .string(selection.activeScope.rawValue),
                "word_span": .integer(Int64(span)),
            ]
        )
    }

    private func refreshState(triggerAI: Bool) {
        activeExplainTraceId = ""
        explainTask?.cancel()
        translateTask?.cancel()
        isTranslating = false
        isExplaining = false
        translationError = nil
        aiError = nil
        let trace = AppDiagnostics.newTraceId()
        detailTraceId = trace

        let resolvedEntry: LocalDictEntry?
        switch selection.activeScope {
        case .word: resolvedEntry = LocalDictionaryEngine.shared.lookupWord(selection.activeText)
        case .phrase: resolvedEntry = LocalDictionaryEngine.shared.lookupPhrase(selection.activeText)
        case .sentence, .paragraph: resolvedEntry = nil
        }
        localEntry = resolvedEntry

        let hasCachedTrans: Bool
        if let cached = store.cachedAnnotation(
            articleId: article.id,
            scope: selection.activeScope,
            rangeKey: selection.rangeKey,
            kind: "translation",
            engineId: activeTranslator.rawValue
        ) ?? store.cachedAnnotation(
            articleId: article.id,
            scope: selection.activeScope,
            rangeKey: selection.rangeKey,
            kind: "translation",
            engineId: nil
        ) {
            translationText = cached.resultText
            translationSourceLabel = cached.engineId
            hasCachedTrans = true
        } else if !selection.prebuiltZh.isEmpty {
            translationText = selection.prebuiltZh
            translationSourceLabel = "随文"
            hasCachedTrans = true
        } else {
            hasCachedTrans = false
            translationText = ""
            translationSourceLabel = ""
            if store.preferences.autoTranslateSelection && selection.activeScope != .word {
                let cfg = store.translationProviders.first(where: { $0.kind == activeTranslator }) ?? store.primaryTranslationConfig
                if cfg.isReady && (cfg.kind != .llm || (store.activeLLMProvider?.hasAPIKey == true)) {
                    runTranslation(engine: cfg.kind, forceRefresh: false)
                }
            }
        }

        let hasCachedAI: Bool
        if let cachedAI = store.cachedAnnotation(
            articleId: article.id,
            scope: selection.activeScope,
            rangeKey: selection.rangeKey,
            kind: "ai_explain"
        ) {
            aiText = cachedAI.resultText
            aiEngineLabel = cachedAI.engineId
            hasCachedAI = true
        } else {
            hasCachedAI = false
            aiText = ""
            aiEngineLabel = store.activeLLMProvider?.model ?? ""
            if triggerAI {
                runAIExplain(forceRefresh: false)
            }
        }

        AppDiagnostics.logger.log(
            .info,
            module: "lookup",
            event: "detail_opened",
            traceId: trace,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                "scope": .string(selection.activeScope.rawValue),
                "auto_ai": .bool(triggerAI),
                "dict_hit": .bool(resolvedEntry != nil),
                "cached_translation": .bool(hasCachedTrans),
                "cached_ai": .bool(hasCachedAI),
            ]
        )
    }

    private func runTranslation(engine: TranslationEngineKind, forceRefresh: Bool) {
        translateTask?.cancel()
        translationError = nil
        if !forceRefresh,
           let cached = store.cachedAnnotation(
               articleId: article.id,
               scope: selection.activeScope,
               rangeKey: selection.rangeKey,
               kind: "translation",
               engineId: engine.rawValue
           ) {
            translationText = cached.resultText
            translationSourceLabel = engine.shortName
            AppDiagnostics.logger.log(
                .debug,
                module: "lookup",
                event: "translation_cache_hit",
                traceId: detailTraceId,
                fields: ["engine": .string(engine.rawValue), "scope": .string(selection.activeScope.rawValue)]
            )
            return
        }

        let cfg = store.translationProviders.first(where: { $0.kind == engine }) ?? TranslationProviderConfig(kind: engine, enabled: true)
        let targetText = selection.activeText
        let ctxText = selection.contextText
        let scope = selection.activeScope
        let rangeKey = selection.rangeKey
        let articleId = article.id
        let activeLLM = store.activeLLMProvider
        let trace = detailTraceId

        isTranslating = true
        translateTask = Task {
            do {
                let res = try await TranslationService.shared.translate(
                    text: targetText,
                    context: ctxText,
                    config: cfg,
                    activeLLM: activeLLM,
                    traceId: trace
                )
                guard !Task.isCancelled else { return }
                translationText = res.translatedText
                translationSourceLabel = res.engineName
                isTranslating = false
                store.saveAnnotation(
                    articleId: articleId,
                    scope: scope,
                    rangeKey: rangeKey,
                    kind: "translation",
                    engineId: res.engineId,
                    sourceText: targetText,
                    resultText: res.translatedText,
                    traceId: trace
                )
            } catch {
                guard !Task.isCancelled else { return }
                isTranslating = false
                translationError = error.localizedDescription
            }
        }
    }

    private func runAIExplain(forceRefresh: Bool) {
        explainTask?.cancel()
        aiError = nil
        guard let provider = store.activeLLMProvider else {
            aiError = "未配置 AI Provider"
            AppDiagnostics.logger.log(
                .warning,
                module: "lookup",
                event: "ai_provider_missing",
                traceId: detailTraceId,
                fields: ["scope": .string(selection.activeScope.rawValue)]
            )
            return
        }
        let scope = selection.activeScope
        let mode = aiFocusMode
        let rangeKey = selection.rangeKey + mode.cacheSuffix
        let targetText = selection.activeText
        let contextSent = selection.contextText
        let articleId = article.id
        let title = article.title

        if !forceRefresh,
           let cached = store.cachedAnnotation(articleId: articleId, scope: scope, rangeKey: rangeKey, kind: "ai_explain") {
            aiText = cached.resultText
            aiEngineLabel = cached.engineId
            AppDiagnostics.logger.log(
                .debug,
                module: "lookup",
                event: "ai_cache_hit",
                traceId: detailTraceId,
                fields: [
                    "scope": .string(scope.rawValue),
                    "focus_mode": .string(mode.rawValue),
                    "engine": .string(AppDiagnostics.safeLabel(cached.engineId)),
                ]
            )
            return
        }

        let explainTrace = AppDiagnostics.newTraceId()
        let capturedSessionEpoch = store.currentSessionEpoch
        let capturedLemmaHint = localEntry?.lemmaOf
        activeExplainTraceId = explainTrace
        aiText = ""
        aiEngineLabel = provider.model
        isExplaining = true
        explainTask?.cancel()

        let coalescer = StreamDeltaCoalescer()
        explainTask = Task {
            defer { coalescer.cancel() }
            do {
                let full = try await LLMExplainService.shared.streamExplain(
                    scope: scope,
                    focusMode: mode,
                    targetText: targetText,
                    contextSentence: contextSent,
                    articleTitle: title,
                    provider: provider,
                    traceId: explainTrace,
                    onDelta: { delta in
                        coalescer.enqueue(delta) { @MainActor batch in
                            guard self.activeExplainTraceId == explainTrace else { return }
                            self.aiText += batch
                        }
                    }
                )
                coalescer.cancel()
                guard !Task.isCancelled,
                      activeExplainTraceId == explainTrace,
                      store.currentSessionEpoch == capturedSessionEpoch else { return }
                aiText = full
                isExplaining = false
                store.saveAnnotation(
                    articleId: articleId,
                    scope: scope,
                    rangeKey: rangeKey,
                    kind: "ai_explain",
                    engineId: provider.engineIdentifier,
                    sourceText: targetText,
                    resultText: full,
                    traceId: explainTrace
                )
                // Auto-sync AI note if this word/phrase (or its base lemma) is already in the user's vocabulary book
                if (scope == .word || scope == .phrase),
                   let existing = store.matchingSavedVocab(for: targetText, lemmaHint: capturedLemmaHint) {
                    var updated = existing
                    updated.aiNote = full
                    store.saveVocabItem(updated, traceId: explainTrace)
                }
            } catch {
                coalescer.cancel()
                guard !Task.isCancelled, activeExplainTraceId == explainTrace else { return }
                isExplaining = false
                aiError = error.localizedDescription
            }
        }
    }

    private func loadCachedOrTriggerFocusMode(_ mode: AIExplainFocusMode) {
        activeExplainTraceId = ""
        explainTask?.cancel()
        isExplaining = false
        aiError = nil
        let key = selection.rangeKey + mode.cacheSuffix
        if let cached = store.cachedAnnotation(articleId: article.id, scope: selection.activeScope, rangeKey: key, kind: "ai_explain") {
            aiText = cached.resultText
            aiEngineLabel = cached.engineId
        } else {
            aiText = ""
            aiEngineLabel = store.activeLLMProvider?.model ?? ""
            if store.activeLLMProvider?.hasAPIKey == true {
                runAIExplain(forceRefresh: false)
            }
        }
    }

    private func detailEncountersCard(_ saved: VocabItem) -> some View {
        let hasCurrent = selection.sentence.text.isEmpty
            || saved.containsEncounter(articleId: article.id, sentence: selection.sentence.text)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("跨文章语境 · 见过 \(max(1, saved.encounters.count)) 次")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if !hasCurrent {
                    Button {
                        AppHaptics.success()
                        let enc = VocabEncounter(
                            articleId: article.id,
                            articleTitle: article.title,
                            sourcePlatform: article.sourcePlatform,
                            sourceAuthor: article.sourceAuthor,
                            sentence: selection.sentence.text,
                            paragraphIndex: selection.paragraphIndex
                        )
                        _ = store.appendVocabEncounter(vocabId: saved.id, encounter: enc, traceId: detailTraceId)
                        flashToast("已追加本句语境")
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .bold))
                            Text("追加本句语境")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("detail.appendEncounterButton")
                }
            }

            ForEach(saved.encounters.prefix(6)) { enc in
                VStack(alignment: .leading, spacing: 4) {
                    let meta = [
                        enc.sourcePlatform.isEmpty ? nil : AppTheme.platformLabel(enc.sourcePlatform),
                        AppTheme.displayAuthor(enc.sourceAuthor),
                        enc.articleTitle.isEmpty ? nil : enc.articleTitle,
                    ].compactMap { $0 }.joined(separator: " · ")
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(
                        highlightedContextSentence(
                            enc.sentence,
                            terms: [selection.activeText, saved.term, localEntry?.lemmaOf].compactMap { $0 }
                        )
                    )
                        .font(.system(size: 13.5))
                        .lineSpacing(3.5)
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme).opacity(0.65))
                )
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private func syncAINoteToVocab() {
        let existing = savedVocabItem
        let fallbackMeaning = localEntry?.translation.isEmpty == false
            ? AnchoredLookupPopover.normalizeChinesePOS(localEntry?.translation ?? "")
            : (translationText.isEmpty ? selection.prebuiltZh : translationText)
        let preservedMeaning = (existing?.meaning.isEmpty == false) ? (existing?.meaning ?? fallbackMeaning) : fallbackMeaning
        let preservedPhonetic = (existing?.phonetic.isEmpty == false) ? (existing?.phonetic ?? "") : (localEntry?.phonetic ?? "")
        let targetTerm = existing?.term ?? selection.activeText
        store.saveVocabItem(VocabItem(
            id: existing?.id ?? UUID().uuidString,
            term: targetTerm,
            itemType: existing?.itemType ?? (selection.activeScope == .phrase ? "phrase" : "word"),
            phonetic: preservedPhonetic,
            meaning: preservedMeaning,
            aiNote: aiText,
            status: existing?.status ?? .new,
            contextSentence: selection.sentence.text,
            sourceArticleId: article.id,
            sourceTitle: article.title,
            sourcePlatform: article.sourcePlatform,
            sourceAuthor: article.sourceAuthor,
            paragraphIndex: selection.paragraphIndex
        ), traceId: detailTraceId)
        flashToast("已同步至生词本")
    }

    private func highlightedContextSentence(_ sentence: String, terms: [String]) -> AttributedString {
        var attr = AttributedString(sentence)
        var seen = Set<String>()
        var candidates: [String] = []
        for seed in terms {
            let cleanSeed = seed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanSeed.isEmpty else { continue }
            if seen.insert(cleanSeed.lowercased()).inserted {
                candidates.append(cleanSeed)
            }
            for cand in VocabDetailSheet.inflectedHighlightCandidates(for: cleanSeed) {
                if seen.insert(cand.lowercased()).inserted {
                    candidates.append(cand)
                }
            }
        }
        candidates.sort {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0 < $1
        }

        for cand in candidates {
            if let range = Self.findHighlightRange(of: cand, in: sentence, attributed: attr) {
                attr[range].font = .system(size: 13.5, weight: .semibold)
                attr[range].foregroundColor = AppTheme.warmHighlight
                break
            }
        }
        return attr
    }

    /// Builds a curly-apostrophe (`'`/`’`), multi-whitespace, and non-word-edge safe regex pattern
    /// for highlighting or cloze-masking English words, contractions (`don’t`), and phrases (`rule of thumb`).
    public nonisolated static func wholeTermRegexPattern(for candidate: String) -> String? {
        let target = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }

        var body = ""
        var prevWasSpace = false
        for ch in target {
            if ch.isWhitespace {
                if !prevWasSpace {
                    body += "\\s+"
                    prevWasSpace = true
                }
            } else {
                prevWasSpace = false
                if ch == "'" || ch == "’" {
                    body += "['’]"
                } else {
                    body += NSRegularExpression.escapedPattern(for: String(ch))
                }
            }
        }
        guard !body.isEmpty else { return nil }

        func isWordChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_"
        }
        let lead = target.first.map(isWordChar) == true ? "\\b" : "(?<!\\w)"
        let trail = target.last.map(isWordChar) == true ? "\\b" : "(?!\\w)"
        return lead + body + trail
    }

    static func findHighlightRange(
        of candidate: String,
        in sentence: String,
        attributed attr: AttributedString
    ) -> Range<AttributedString.Index>? {
        let target = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        if let pattern = wholeTermRegexPattern(for: target),
           let strRange = sentence.range(of: pattern, options: [.regularExpression, .caseInsensitive]),
           let attrRange = Range(strRange, in: attr) {
            return attrRange
        }
        return attr.range(of: target, options: [.caseInsensitive])
    }

    public static func cleanRedundantLemmaNote(_ rawNote: String, hasHeaderLemma: Bool) -> String {
        let trimmed = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed
            .components(separatedBy: CharacterSet(charactersIn: "\n；;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { segment in
                if hasHeaderLemma && (segment.hasPrefix("原形") || segment.hasPrefix("原型")) {
                    return false
                }
                if segment.range(of: "^(?:原形|原型)[:：\\s]+[A-Za-z0-9'\\- ]+$", options: .regularExpression) != nil {
                    return false
                }
                return true
            }
        return parts.joined(separator: "；")
    }

    public static func cleanRedundantLemmaLines(_ rawText: String, hasHeaderLemma: Bool) -> String {
        rawText
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty else { return false }
                if hasHeaderLemma {
                    if line.hasPrefix("原形") || line.hasPrefix("原型") {
                        return false
                    }
                    if LocalDictionaryEngine.isPureInflectionStub(line) {
                        return false
                    }
                }
                return true
            }
            .joined(separator: "\n")
    }

    public static func mergePhraseAndDictTranslation(
        phraseZh: String,
        dictTranslation: String,
        hasHeaderLemma: Bool
    ) -> String {
        let cleanPhrase = cleanRedundantLemmaLines(phraseZh, hasHeaderLemma: hasHeaderLemma)
        let cleanDict = cleanRedundantLemmaLines(dictTranslation, hasHeaderLemma: hasHeaderLemma)
        if cleanPhrase.isEmpty { return cleanDict }
        if cleanDict.isEmpty { return cleanPhrase }

        func normGloss(_ s: String) -> String {
            s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "；;,，。！!？?·")))
                .lowercased()
        }

        if normGloss(cleanPhrase) == normGloss(cleanDict) {
            return cleanPhrase
        }

        let hasStructuredPOS = cleanDict.components(separatedBy: "\n").contains { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.range(of: "^(?:[a-z]+\\.|\\[|复合词：)", options: [.regularExpression, .caseInsensitive]) != nil
        }
        if hasStructuredPOS {
            return cleanDict.contains(cleanPhrase) ? cleanDict : "\(cleanPhrase)\n\(cleanDict)"
        }

        let splitSet = CharacterSet(charactersIn: "；;，,\n")
        var seen = Set<String>()
        var merged: [String] = []
        for rawItem in cleanPhrase.components(separatedBy: splitSet) + cleanDict.components(separatedBy: splitSet) {
            let item = rawItem.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = normGloss(item)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            merged.append(item)
            if merged.count >= 4 { break }
        }
        return merged.joined(separator: "；")
    }

    private func toggleSaveVocab() {
        if let existing = savedVocabItem {
            store.deleteVocab(id: existing.id, traceId: detailTraceId)
            return
        }
        let meaning = localEntry?.translation.isEmpty == false
            ? AnchoredLookupPopover.normalizeChinesePOS(localEntry?.translation ?? "")
            : (translationText.isEmpty ? selection.prebuiltZh : translationText)
        store.saveVocabItem(VocabItem(
            term: selection.activeText,
            itemType: selection.activeScope == .phrase ? "phrase" : "word",
            phonetic: localEntry?.phonetic ?? "",
            meaning: meaning,
            aiNote: aiText,
            status: .new,
            contextSentence: selection.sentence.text,
            sourceArticleId: article.id,
            sourceTitle: article.title,
            sourcePlatform: article.sourcePlatform,
            sourceAuthor: article.sourceAuthor,
            paragraphIndex: selection.paragraphIndex
        ), traceId: detailTraceId)
    }

    private func buildKBMarkdown() -> String {
        var base = savedVocabItem ?? VocabItem(
            term: selection.activeText,
            itemType: selection.activeScope == .phrase ? "phrase" : "word",
            phonetic: localEntry?.phonetic ?? "",
            meaning: translationText.isEmpty ? (localEntry?.translation ?? "") : translationText,
            aiNote: aiText,
            contextSentence: selection.sentence.text,
            sourceArticleId: article.id,
            sourceTitle: article.title,
            sourcePlatform: article.sourcePlatform,
            sourceAuthor: article.sourceAuthor,
            paragraphIndex: selection.paragraphIndex
        )
        if !aiText.isEmpty { base.aiNote = aiText }
        if !selection.sentence.text.isEmpty {
            base.addOrMergeEncounter(VocabEncounter(
                articleId: article.id,
                articleTitle: article.title,
                sourcePlatform: article.sourcePlatform,
                sourceAuthor: article.sourceAuthor,
                sentence: selection.sentence.text,
                paragraphIndex: selection.paragraphIndex
            ))
        }
        return base.toKnowledgeBaseMarkdown()
    }

    private func flashToast(_ msg: String) {
        copiedToast = msg
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedToast == msg { copiedToast = nil }
        }
    }
}
