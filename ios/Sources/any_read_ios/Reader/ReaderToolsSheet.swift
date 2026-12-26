import AnyDiagnostics
import SwiftUI
import UIKit

/// Reader Power-Tools Sheet: In-Article Search + Paragraph Outline + Key Phrases & Article Vocab Drawer.
/// Strictly follows the monochrome Apple HIG card system.
public struct ReaderToolsSheet: View {
    public let article: ReadArticle
    public let phraseCache: [String: [DetectedPhraseSpan]]
    public let onJumpToParagraph: (Int) -> Void
    public let onJumpToPhrase: (_ paragraphIndex: Int, _ sentence: ArticleSentence, _ phrase: DetectedPhraseSpan) -> Void
    public let onStartScopedReview: ([VocabItem]) -> Void
    public let onPickVideoForAudio: () -> Void
    public let onPickFileForAudio: () -> Void
    public let onSynthesizeNeuralAudio: () -> Void
    public let onPlayAudioTrack: () -> Void
    public let onRealignAudioTrack: () -> Void
    public let onDeleteAudioTrack: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared

    @State private var activeTab: Int = 0 // 0 = Outline, 1 = Key Phrases, 2 = Article Vocab
    @State private var searchQuery: String = ""
    @State private var resolvedAllVocabMatches: [ArticleStudyVocabMatch] = []
    @State private var copiedStudySheet: Bool = false

    public init(
        article: ReadArticle,
        phraseCache: [String: [DetectedPhraseSpan]],
        onJumpToParagraph: @escaping (Int) -> Void,
        onJumpToPhrase: @escaping (_ paragraphIndex: Int, _ sentence: ArticleSentence, _ phrase: DetectedPhraseSpan) -> Void,
        onStartScopedReview: @escaping ([VocabItem]) -> Void = { _ in },
        onPickVideoForAudio: @escaping () -> Void = {},
        onPickFileForAudio: @escaping () -> Void = {},
        onSynthesizeNeuralAudio: @escaping () -> Void = {},
        onPlayAudioTrack: @escaping () -> Void = {},
        onRealignAudioTrack: @escaping () -> Void = {},
        onDeleteAudioTrack: @escaping () -> Void = {}
    ) {
        self.article = article
        self.phraseCache = phraseCache
        self.onJumpToParagraph = onJumpToParagraph
        self.onJumpToPhrase = onJumpToPhrase
        self.onStartScopedReview = onStartScopedReview
        self.onPickVideoForAudio = onPickVideoForAudio
        self.onPickFileForAudio = onPickFileForAudio
        self.onSynthesizeNeuralAudio = onSynthesizeNeuralAudio
        self.onPlayAudioTrack = onPlayAudioTrack
        self.onRealignAudioTrack = onRealignAudioTrack
        self.onDeleteAudioTrack = onDeleteAudioTrack
    }

    public struct IndexedPhraseItem: Identifiable {
        public let id: String
        public let paragraphIndex: Int
        public let sentence: ArticleSentence
        public let phrase: DetectedPhraseSpan
    }

    private var filteredParagraphs: [(index: Int, paragraph: ArticleParagraph)] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return article.paragraphs.enumerated().compactMap { idx, p in
            if q.isEmpty { return (idx, p) }
            let enMatch = p.fullText.lowercased().contains(q)
            let zhMatch = p.combinedZh.lowercased().contains(q)
            return (enMatch || zhMatch) ? (idx, p) : nil
        }
    }

    private var collectedPhrases: [IndexedPhraseItem] {
        var seen = Set<String>()
        var aiItems: [IndexedPhraseItem] = []
        var dictItems: [IndexedPhraseItem] = []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        for (pIdx, p) in article.paragraphs.enumerated() {
            for s in p.sentences {
                for ph in phraseCache[s.id] ?? [] {
                    let key = ph.text.lowercased()
                    guard !seen.contains(key) else { continue }
                    if !q.isEmpty && !key.contains(q) && !ph.zh.lowercased().contains(q) {
                        continue
                    }
                    seen.insert(key)
                    let item = IndexedPhraseItem(
                        id: "\(pIdx)_\(s.id)_\(key)",
                        paragraphIndex: pIdx,
                        sentence: s,
                        phrase: ph
                    )
                    if ph.isFromAI {
                        aiItems.append(item)
                    } else {
                        dictItems.append(item)
                    }
                }
            }
        }
        return aiItems + dictItems
    }

    private var effectiveArticle: ReadArticle {
        var resolved = article
        if let live = store.articles.first(where: { $0.id == article.id }), !live.annotations.isEmpty {
            var seenIds = Set<String>()
            var merged: [ReadAnnotation] = []
            for ann in live.annotations + article.annotations {
                if seenIds.insert(ann.id).inserted {
                    merged.append(ann)
                }
            }
            resolved.annotations = merged
        }
        return resolved
    }

    private var aiExplainAnnotations: [ReadAnnotation] {
        effectiveArticle.annotations.filter {
            $0.kind == "ai_explain" && !$0.resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var articleVocabMatches: [ArticleStudyVocabMatch] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return resolvedAllVocabMatches }
        return resolvedAllVocabMatches.filter { match in
            match.item.term.lowercased().contains(q)
                || match.item.meaning.lowercased().contains(q)
                || match.matchedSentence.lowercased().contains(q)
        }
    }

    private var searchPlaceholder: String {
        switch activeTab {
        case 0: return "搜索本文英文或中文译文"
        case 1: return "筛选核心短语"
        default: return "筛选本篇生词或原句"
        }
    }

    public var body: some View {
        let currentPhrases = collectedPhrases
        return CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                VStack(spacing: 12) {
                    tabSwitcher(phraseCount: currentPhrases.count)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .frame(maxWidth: 700)

                    searchBar
                        .padding(.horizontal, 16)
                        .frame(maxWidth: 700)

                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if activeTab == 0 {
                                outlineContent
                            } else if activeTab == 1 {
                                phrasesContent(currentPhrases)
                            } else {
                                vocabContent
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 32)
                        .frame(maxWidth: 700, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .compatibleScrollDismissesKeyboard()
                }
            }
            .compatibleInlineNavigationTitle("文章索引")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        AppTheme.hideKeyboard()
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("readerTools.doneButton")
                }
            }
        }
        .onAppear {
            rebuildArticleVocabMatches()
        }
        .onChange(of: store.vocabItems) { _ in
            rebuildArticleVocabMatches()
        }
    }

    private func tabSwitcher(phraseCount: Int) -> some View {
        HStack(spacing: 4) {
            tabPill(index: 0, title: "目录 (\(article.paragraphs.count))", id: "readerTools.tab.outline")
            tabPill(index: 1, title: "短语 (\(phraseCount))", id: "readerTools.tab.phrases")
            tabPill(index: 2, title: "生词 (\(articleVocabMatches.count))", id: "readerTools.tab.vocab")
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
    }

    private func tabPill(index: Int, title: String, id: String) -> some View {
        let active = activeTab == index
        return Button {
            AppHaptics.selection()
            AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) { activeTab = index }
        } label: {
            Text(title)
                .font(.system(size: 13.5, weight: active ? .semibold : .regular).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.88)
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
        .accessibilityIdentifier(id)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(searchPlaceholder, text: $searchQuery)
                .font(.system(size: 15))
                .submitLabel(.search)
                .onSubmit { AppTheme.hideKeyboard() }
                .accessibilityIdentifier("readerTools.searchField")
            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
                .accessibilityIdentifier("readerTools.clearSearchButton")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, searchQuery.isEmpty ? 12 : 0)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
    }

    @ViewBuilder
    private var outlineContent: some View {
        if searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            audioTrackManagementCard
        }

        if !article.summary.isEmpty && searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("文章摘要")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(article.summary)
                    .font(.system(size: 14))
                    .lineSpacing(4)
                    .foregroundStyle(.primary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
            )
        }

        if filteredParagraphs.isEmpty {
            VStack(spacing: 10) {
                Text("未找到匹配段落")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("清除搜索") { searchQuery = "" }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 56)
        } else {
            ForEach(filteredParagraphs, id: \.index) { entry in
                paragraphOutlineCard(index: entry.index, paragraph: entry.paragraph)
            }
        }
    }

    private var hasArticleAudioTrack: Bool {
        article.hasRemoteAudioReference
            || article.resolvedAudioSource != .none
            || AudioDiskCache.shared.hasCachedAudio(articleId: article.audioCacheKey, origin: store.currentServerOrigin)
    }

    private var audioTrackManagementCard: some View {
        let isCached = AudioDiskCache.shared.hasCachedAudio(articleId: article.audioCacheKey, origin: store.currentServerOrigin)
        let src = article.resolvedAudioSource == .none && isCached ? .original : article.resolvedAudioSource

        return VStack(alignment: .leading, spacing: 11) {
            if hasArticleAudioTrack {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(AppTheme.warmHighlight)

                            Text(src.detailTitle)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }

                        if article.formattedDuration != nil || isCached {
                            HStack(spacing: 6) {
                                if let dur = article.formattedDuration {
                                    Text(dur)
                                        .font(AppFont.meta.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                if isCached {
                                    Text("离线已缓存")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    Menu {
                        Button {
                            onRealignAudioTrack()
                            dismiss()
                        } label: {
                            Label("重新对齐时间轴", systemImage: "waveform.badge.magnifyingglass")
                        }
                        Button {
                            onPickVideoForAudio()
                            dismiss()
                        } label: {
                            Label("替换原声（相册视频）", systemImage: "video")
                        }
                        Button {
                            onPickFileForAudio()
                            dismiss()
                        } label: {
                            Label("替换原声（选取音视频）", systemImage: "folder")
                        }
                        Button {
                            onSynthesizeNeuralAudio()
                            dismiss()
                        } label: {
                            Label("重新生成 Deepgram 拟真音轨", systemImage: "sparkles")
                        }
                        Button(role: .destructive) {
                            onDeleteAudioTrack()
                            dismiss()
                        } label: {
                            Label("删除当前音轨", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("readerTools.audioMoreMenu")

                    Button {
                        AppHaptics.impactLight()
                        onPlayAudioTrack()
                        dismiss()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text("播放精听")
                                .font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 13)
                        .frame(height: 34)
                        .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("readerTools.playAudioButton")
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("原声与拟真精听")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                HStack(spacing: 10) {
                    Menu {
                        Button {
                            onPickVideoForAudio()
                            dismiss()
                        } label: {
                            Label("从相册选择视频抽轨", systemImage: "video")
                        }
                        Button {
                            onPickFileForAudio()
                            dismiss()
                        } label: {
                            Label("从文件选择音视频", systemImage: "folder")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform.badge.plus")
                                .font(.system(size: 13, weight: .semibold))
                            Text("绑定原声")
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        )
                        .foregroundStyle(.primary)
                        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .accessibilityIdentifier("readerTools.bindOriginalAudioMenu")

                    Button {
                        AppHaptics.impactLight()
                        onSynthesizeNeuralAudio()
                        dismiss()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 13, weight: .semibold))
                            Text("生成拟真音轨")
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        )
                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("readerTools.generateNeuralAudioButton")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
    }

    private func paragraphOutlineCard(index: Int, paragraph: ArticleParagraph) -> some View {
        let wordCount = paragraph.sentences.reduce(0) { acc, sent in
            acc + sent.text.split(whereSeparator: \.isWhitespace).count
        }
        let phraseCount = paragraph.sentences.reduce(0) { $0 + (phraseCache[$1.id]?.count ?? 0) }
        return Button {
            AppHaptics.selection()
            AppTheme.hideKeyboard()
            onJumpToParagraph(index)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(String(format: "第 %02d 段", index + 1))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                    Text("\(wordCount) 词")
                        .font(AppFont.meta)
                        .foregroundStyle(.secondary)
                    if phraseCount > 0 {
                        Text("· \(phraseCount) 短语")
                            .font(AppFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }

                Text(highlightedSnippet(paragraph.fullText, query: searchQuery, baseSize: 14.5))
                    .font(.system(size: 14.5))
                    .lineSpacing(3.5)
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)

                let zh = paragraph.combinedZh
                if !zh.isEmpty {
                    Text(highlightedSnippet(zh, query: searchQuery, baseSize: 13.0))
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("readerTools.paragraph.\(index)")
    }

    @ViewBuilder
    private func phrasesContent(_ phrases: [IndexedPhraseItem]) -> some View {
        if phrases.isEmpty {
            Text(searchQuery.isEmpty ? "本文暂未检测到重点短语" : "未找到匹配短语")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
        } else {
            ForEach(phrases) { item in
                phraseRowCard(item)
            }
        }
    }

    private func phraseRowCard(_ item: IndexedPhraseItem) -> some View {
        let saved = store.isTermSaved(item.phrase.text)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    AppHaptics.selection()
                    AppTheme.hideKeyboard()
                    onJumpToPhrase(item.paragraphIndex, item.sentence, item.phrase)
                    dismiss()
                } label: {
                    HStack(spacing: 6) {
                        Text(item.phrase.text)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(String(format: "P%02d", item.paragraphIndex + 1))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    speech.speak(item.phrase.text, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                } label: {
                    Image(systemName: "speaker.wave.2")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("朗读 \(item.phrase.text)")

                Button {
                    AppHaptics.impactLight()
                    toggleSavePhrase(item)
                } label: {
                    Image(systemName: saved != nil ? "star.fill" : "star")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(saved != nil ? AppTheme.warmHighlight : .secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(saved != nil ? "取消收藏" : "收藏短语")
            }

            if !item.phrase.zh.isEmpty {
                Text(item.phrase.zh)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
            }

            if !item.phrase.note.isEmpty {
                Text(item.phrase.note)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
    }

    private func toggleSavePhrase(_ item: IndexedPhraseItem) {
        if let existing = store.isTermSaved(item.phrase.text) {
            store.deleteVocab(id: existing.id)
            return
        }
        let dictMeaning = LocalDictionaryEngine.shared.lookupPhrase(item.phrase.text)?.translation ?? ""
        store.saveVocabItem(VocabItem(
            term: item.phrase.text,
            itemType: "phrase",
            meaning: item.phrase.zh.isEmpty ? dictMeaning : item.phrase.zh,
            status: .new,
            contextSentence: item.sentence.text,
            sourceArticleId: article.id,
            sourceTitle: article.title,
            sourcePlatform: article.sourcePlatform,
            sourceAuthor: article.sourceAuthor,
            paragraphIndex: item.paragraphIndex
        ))
    }

    private func highlightedSnippet(_ text: String, query: String, baseSize: CGFloat = 14.5) -> AttributedString {
        var attr = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty, let range = attr.range(of: q, options: [.caseInsensitive]) {
            attr[range].font = .system(size: baseSize, weight: .semibold)
            attr[range].foregroundColor = AppTheme.warmHighlight
        }
        return attr
    }

    // MARK: - Article Vocab Tab & Study Digest Export

    @ViewBuilder
    private var vocabContent: some View {
        let canShowActions = !resolvedAllVocabMatches.isEmpty || !aiExplainAnnotations.isEmpty
        if canShowActions {
            vocabActionHeader
        }

        if articleVocabMatches.isEmpty {
            VStack(spacing: 10) {
                Text(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? "本篇暂未收录生词，点按正文任意词句即可星标积累"
                     : "未找到匹配生词")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if !searchQuery.isEmpty {
                    Button("清除搜索") { searchQuery = "" }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 52)
        } else {
            ForEach(articleVocabMatches) { match in
                vocabRowCard(match)
            }
        }
    }

    private var vocabActionHeader: some View {
        let canReview = !articleVocabMatches.isEmpty
        return HStack(spacing: 10) {
            Button {
                guard canReview else { return }
                AppHaptics.impactLight()
                AppTheme.hideKeyboard()
                let reviewItems = FSRSEngine.buildReviewQueue(
                    from: articleVocabMatches.map(\.item),
                    includeAheadFallback: true
                )
                guard !reviewItems.isEmpty else { return }
                onStartScopedReview(reviewItems)
                dismiss()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 13, weight: .semibold))
                    Text("巩固本篇 (\(articleVocabMatches.count))")
                        .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(canReview
                              ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                              : AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                )
                .foregroundStyle(canReview
                                 ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                 : .secondary)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!canReview)
            .accessibilityIdentifier("readerTools.reviewArticleVocabButton")

            Button {
                exportStudySheetMarkdown()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedStudySheet ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 13, weight: .semibold))
                    Text(copiedStudySheet ? "已复制笔记" : "复制精读笔记")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
                )
                .foregroundStyle(.primary)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("readerTools.exportStudySheetButton")
        }
    }

    private func exportStudySheetMarkdown() {
        let md = effectiveArticle.toStudySheetMarkdown(vocabMatches: resolvedAllVocabMatches)
        UIPasteboard.general.string = md
        AppHaptics.success()
        copiedStudySheet = true
        AppDiagnostics.logger.log(
            .info,
            module: "reader",
            event: "study_sheet_exported",
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                "vocab_count": .integer(Int64(resolvedAllVocabMatches.count)),
                "ai_note_count": .integer(Int64(aiExplainAnnotations.count)),
            ]
        )
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedStudySheet = false
        }
    }

    private func vocabRowCard(_ match: ArticleStudyVocabMatch) -> some View {
        let isDark = AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme)
        let displayMeaning = !match.item.meaning.isEmpty
            ? AnchoredLookupPopover.normalizeChinesePOS(match.item.meaning)
            : ""

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    guard let pIdx = match.paragraphIndex else { return }
                    AppHaptics.selection()
                    AppTheme.hideKeyboard()
                    onJumpToParagraph(pIdx)
                    dismiss()
                } label: {
                    HStack(spacing: 6) {
                        Text(match.item.term)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if !match.item.phonetic.isEmpty {
                            Text("/\(match.item.phonetic)/")
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if let pIdx = match.paragraphIndex {
                            Text(String(format: "P%02d", pIdx + 1))
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                .foregroundStyle(.secondary)
                        }

                        if match.isCrossArticleReencounter {
                            Text("跨篇重逢")
                                .font(.system(size: 10.5, weight: .semibold))
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(AppTheme.warmHighlight.opacity(isDark ? 0.18 : 0.12)))
                                .foregroundStyle(AppTheme.warmHighlight)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(match.paragraphIndex == nil)

                Button {
                    speech.speak(match.item.term, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                } label: {
                    Image(systemName: "speaker.wave.2")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("朗读词条")
            }

            if !displayMeaning.isEmpty {
                Text(displayMeaning)
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }

            if !match.matchedSentence.isEmpty {
                Button {
                    guard let pIdx = match.paragraphIndex else { return }
                    AppHaptics.selection()
                    AppTheme.hideKeyboard()
                    onJumpToParagraph(pIdx)
                    dismiss()
                } label: {
                    Text(highlightedVocabSentence(match.matchedSentence, term: match.item.term))
                        .font(.system(size: 13.5))
                        .lineSpacing(3.5)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(match.paragraphIndex == nil)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
        .accessibilityIdentifier("readerTools.vocab.\(match.item.id)")
    }

    private func highlightedVocabSentence(_ sentence: String, term: String) -> AttributedString {
        var attr = AttributedString(sentence)
        for cand in VocabDetailSheet.inflectedHighlightCandidates(for: term) {
            if let r = LookupDetailSheet.findHighlightRange(of: cand, in: sentence, attributed: attr) {
                attr[r].font = .system(size: 13.5, weight: .semibold)
                attr[r].foregroundColor = AppTheme.warmHighlight
                break
            }
        }
        return attr
    }

    private func rebuildArticleVocabMatches() {
        struct IndexedArticleSentence {
            let paragraphIndex: Int
            let text: String
            let lowerText: String
        }

        let indexedSentences: [IndexedArticleSentence] = article.paragraphs.enumerated().flatMap { pIdx, para in
            para.sentences.map { sent in
                IndexedArticleSentence(
                    paragraphIndex: pIdx,
                    text: sent.text,
                    lowerText: sent.text.lowercased().replacingOccurrences(of: "’", with: "'")
                )
            }
        }

        func locateWholeWordMatch(for term: String) -> (paragraphIndex: Int, sentence: String)? {
            let candidates = VocabDetailSheet.inflectedHighlightCandidates(for: term)
            for sent in indexedSentences {
                for cand in candidates {
                    let lowerCand = cand
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                        .replacingOccurrences(of: "’", with: "'")
                    guard !lowerCand.isEmpty, sent.lowerText.contains(lowerCand) else { continue }
                    if let pattern = LookupDetailSheet.wholeTermRegexPattern(for: lowerCand),
                       let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                       regex.firstMatch(in: sent.text, range: NSRange(location: 0, length: (sent.text as NSString).length)) != nil {
                        return (sent.paragraphIndex, sent.text)
                    }
                }
            }
            return nil
        }

        var results: [ArticleStudyVocabMatch] = []
        for item in store.vocabItems {
            let directEncounter = item.encounters.first(where: { $0.articleId == article.id })
            let isDirect = (item.sourceArticleId == article.id) || (directEncounter != nil)

            if isDirect {
                var pIdx = directEncounter?.paragraphIndex
                var sentence = directEncounter?.sentence ?? item.contextSentence
                if pIdx == nil || sentence.isEmpty {
                    if !sentence.isEmpty,
                       let exactSent = indexedSentences.first(where: { $0.text.caseInsensitiveCompare(sentence) == .orderedSame }) {
                        pIdx = exactSent.paragraphIndex
                    } else if let hit = locateWholeWordMatch(for: item.term) {
                        if pIdx == nil { pIdx = hit.paragraphIndex }
                        if sentence.isEmpty { sentence = hit.sentence }
                    }
                }
                results.append(ArticleStudyVocabMatch(
                    item: item,
                    paragraphIndex: pIdx,
                    matchedSentence: sentence,
                    isCrossArticleReencounter: false
                ))
            } else if let crossHit = locateWholeWordMatch(for: item.term) {
                results.append(ArticleStudyVocabMatch(
                    item: item,
                    paragraphIndex: crossHit.paragraphIndex,
                    matchedSentence: crossHit.sentence,
                    isCrossArticleReencounter: true
                ))
            }
        }

        results.sort { a, b in
            let pa = a.paragraphIndex ?? Int.max
            let pb = b.paragraphIndex ?? Int.max
            if pa != pb { return pa < pb }
            if a.isCrossArticleReencounter != b.isCrossArticleReencounter {
                return !a.isCrossArticleReencounter
            }
            return a.item.term.localizedCaseInsensitiveCompare(b.item.term) == .orderedAscending
        }

        resolvedAllVocabMatches = results
    }
}
