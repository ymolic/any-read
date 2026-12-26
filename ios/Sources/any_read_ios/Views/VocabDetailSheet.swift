import AnyDiagnostics
import SwiftUI
import UIKit

/// Rich editorial detail view for any saved Vocabulary item.
/// Renders FSRS memory state, offline dictionary enrichment, all cross-article encounters grouped by article
/// with 1-tap jump to the exact paragraph in ReaderView, and editable Markdown AI study notes.
public struct VocabDetailSheet: View {
    public let itemId: String
    public let onOpenSourceArticle: ((ReadArticle, Int?, String?) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared

    @State private var localEntry: LocalDictEntry? = nil
    @State private var isEditingNote: Bool = false
    @State private var draftNote: String = ""
    @State private var copiedToast: String? = nil

    public init(itemId: String, onOpenSourceArticle: ((ReadArticle, Int?, String?) -> Void)? = nil) {
        self.itemId = itemId
        self.onOpenSourceArticle = onOpenSourceArticle
    }

    private var item: VocabItem? {
        store.vocabItems.first(where: { $0.id == itemId })
    }

    private struct EncounterArticleGroup: Identifiable {
        let id: String
        let article: ReadArticle?
        let title: String
        let platform: String
        let author: String
        let encounters: [VocabEncounter]
    }

    private func groupedEncounters(for item: VocabItem) -> [EncounterArticleGroup] {
        let rawList: [VocabEncounter]
        if !item.encounters.isEmpty {
            rawList = item.encounters
        } else if !item.contextSentence.isEmpty || item.sourceArticleId != nil || !item.sourceTitle.isEmpty {
            rawList = [
                VocabEncounter(
                    articleId: item.sourceArticleId,
                    articleTitle: item.sourceTitle,
                    sourcePlatform: item.sourcePlatform,
                    sourceAuthor: item.sourceAuthor,
                    sentence: item.contextSentence,
                    seenAt: item.createdAt
                ),
            ]
        } else {
            rawList = []
        }

        var orderedKeys: [String] = []
        var buckets: [String: [VocabEncounter]] = [:]
        for enc in rawList {
            let key: String
            if let aid = enc.articleId, !aid.isEmpty {
                key = "id:\(aid)"
            } else if !enc.articleTitle.isEmpty {
                key = "title:\(enc.articleTitle.lowercased())"
            } else {
                key = "misc"
            }
            if buckets[key] == nil {
                orderedKeys.append(key)
            }
            buckets[key, default: []].append(enc)
        }

        return orderedKeys.compactMap { key in
            guard let list = buckets[key], let first = list.first else { return nil }
            let matchedArticle: ReadArticle? = {
                if let aid = first.articleId, let found = store.articles.first(where: { $0.id == aid }) {
                    return found
                }
                if !first.articleTitle.isEmpty {
                    return store.articles.first(where: { $0.title.caseInsensitiveCompare(first.articleTitle) == .orderedSame })
                }
                return nil
            }()
            return EncounterArticleGroup(
                id: key,
                article: matchedArticle,
                title: matchedArticle?.title ?? (first.articleTitle.isEmpty ? "手动记录语境" : first.articleTitle),
                platform: matchedArticle?.sourcePlatform ?? first.sourcePlatform,
                author: matchedArticle?.sourceAuthor ?? first.sourceAuthor,
                encounters: list
            )
        }
    }

    private func resolveParagraphIndex(for encounter: VocabEncounter, in article: ReadArticle) -> Int? {
        if let explicit = encounter.paragraphIndex, explicit >= 0, explicit < article.paragraphs.count {
            return explicit
        }
        let target = encounter.sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        for (pIdx, para) in article.paragraphs.enumerated() {
            if para.sentences.contains(where: { $0.text.caseInsensitiveCompare(target) == .orderedSame }) {
                return pIdx
            }
            if para.fullText.localizedCaseInsensitiveContains(target) {
                return pIdx
            }
        }
        return nil
    }

    public var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                if let item {
                    let groups = groupedEncounters(for: item)
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 14) {
                            headwordCard(item)
                            meaningAndDictCard(item)
                            if !groups.isEmpty {
                                crossArticleEncountersCard(item: item, groups: groups)
                            }
                            aiNoteCard(item)
                            bottomActionsCard(item)
                        }
                        .padding(16)
                    }
                    .compatibleScrollDismissesKeyboard()
                } else {
                    Text("词条已删除")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .compatibleInlineNavigationTitle("词条详情")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        if isEditingNote, let item {
                            commitNoteEdit(for: item)
                        }
                        AppTheme.hideKeyboard()
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("vocabDetail.doneButton")
                }
            }
        }
        .onAppear {
            if let item {
                draftNote = item.aiNote
                localEntry = item.itemType == "phrase"
                    ? LocalDictionaryEngine.shared.lookupPhrase(item.term)
                    : LocalDictionaryEngine.shared.lookupWord(item.term)
                AppDiagnostics.logger.log(
                    .debug,
                    module: "vocab",
                    event: "detail_opened",
                    fields: [
                        "item_ref": .string(AppDiagnostics.shortRef(itemId)),
                        "item_type": .string(AppDiagnostics.safeLabel(item.itemType)),
                        "encounter_count": .integer(Int64(item.encounters.count)),
                        "has_ai_note": .bool(!item.aiNote.isEmpty),
                        "dict_hit": .bool(localEntry != nil),
                    ]
                )
            }
        }
    }

    private func headwordCard(_ item: VocabItem) -> some View {
        let nowMs = FSRSEngine.currentEpochMS()
        let rPct = item.fsrsState == .new ? 0 : Int((FSRSEngine.retrievability(of: item, at: nowMs) * 100.0).rounded())

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.term)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        let ph = item.phonetic.isEmpty ? (localEntry?.phonetic ?? "") : item.phonetic
                        if !ph.isEmpty {
                            Text("/\(ph)/")
                                .font(.system(size: 13.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Text("见过 \(max(1, item.encounters.count)) 次 · 复习 \(item.reviewCount) 次")
                            .font(AppFont.meta)
                            .foregroundStyle(.secondary)
                        if item.fsrsState != .new {
                            Text("· 提取率 \(rPct)%")
                                .font(AppFont.meta)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                Button {
                    speech.speak(item.term, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                } label: {
                    Image(systemName: speech.isSpeaking ? "speaker.wave.3.fill" : "speaker.wave.2")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 42, height: 42)
                        .background(Circle().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("朗读")
            }

            // 3-state mastery capsule selector (kept backward-compatible & synchronized with FSRS)
            HStack(spacing: 4) {
                ForEach(VocabStatus.allCases) { st in
                    let active = item.status == st
                    Button {
                        AppHaptics.selection()
                        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                            store.updateVocabStatus(id: item.id, status: st)
                        }
                    } label: {
                        Text(st.displayName)
                            .font(.system(size: 13, weight: active ? .semibold : .regular))
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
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
            .padding(3)
            .background(
                Capsule(style: .continuous)
                    .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
            )
        }
        .padding(16)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private func meaningAndDictCard(_ item: VocabItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("释义与词频")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let entry = localEntry, (!entry.examBadges.isEmpty || entry.collins > 0) {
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

            let displayMeaning = !item.meaning.isEmpty ? item.meaning : (localEntry?.translation ?? "暂无释义")
            Text(AnchoredLookupPopover.normalizeChinesePOS(displayMeaning))
                .font(.system(size: 15.5))
                .lineSpacing(4.5)
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            if let def = localEntry?.definition, !def.isEmpty {
                let firstTwo = LocalDictionaryEngine.formatEnglishDefinitions(def).prefix(2)
                if !firstTwo.isEmpty {
                    Text(firstTwo.joined(separator: "\n"))
                        .font(.system(size: 12.5))
                        .lineSpacing(3.5)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private func crossArticleEncountersCard(item: VocabItem, groups: [EncounterArticleGroup]) -> some View {
        let totalCount = groups.reduce(0) { $0 + $1.encounters.count }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("跨文章真实语境 (\(totalCount))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if groups.count > 1 {
                    Text("\(groups.count) 篇文章")
                        .font(AppFont.meta)
                        .foregroundStyle(.tertiary)
                }
            }

            ForEach(Array(groups.enumerated()), id: \.element.id) { gIdx, group in
                if gIdx > 0 {
                    Rectangle()
                        .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
                        .frame(height: 0.5)
                        .padding(.vertical, 2)
                }

                VStack(alignment: .leading, spacing: 8) {
                    // Article provenance header
                    HStack(spacing: 6) {
                        if !group.platform.isEmpty {
                            Image(systemName: AppTheme.platformIcon(group.platform))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(AppTheme.platformLabel(group.platform))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        if let author = AppTheme.displayAuthor(group.author) {
                            Text("· \(author)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }

                    Text(group.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    ForEach(Array(group.encounters.enumerated()), id: \.element.id) { eIdx, enc in
                        let resolvedPara = group.article.flatMap { resolveParagraphIndex(for: enc, in: $0) } ?? enc.paragraphIndex
                        VStack(alignment: .leading, spacing: 7) {
                            if !enc.sentence.isEmpty {
                                HStack(alignment: .top, spacing: 8) {
                                    Text(highlightedSentence(enc.sentence, term: item.term))
                                        .font(.system(size: 14.5))
                                        .lineSpacing(4)
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .fixedSize(horizontal: false, vertical: true)

                                    Button {
                                        speech.speak(enc.sentence, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                                    } label: {
                                        Image(systemName: "speaker.wave.1")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 32, height: 30)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            if let art = group.article, let onOpenSourceArticle {
                                HStack {
                                    if let pIdx = resolvedPara {
                                        Text(String(format: "第 %02d 段", pIdx + 1))
                                            .font(AppFont.meta)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button {
                                        AppHaptics.selection()
                                        AppDiagnostics.logger.log(
                                            .info,
                                            module: "vocab",
                                            event: "encounter_jumped",
                                            fields: [
                                                "item_ref": .string(AppDiagnostics.shortRef(item.id)),
                                                "article_ref": .string(AppDiagnostics.shortRef(art.id)),
                                                "para_index": .integer(Int64(resolvedPara ?? -1)),
                                            ]
                                        )
                                        dismiss()
                                        onOpenSourceArticle(art, resolvedPara, enc.sentence)
                                    } label: {
                                        HStack(spacing: 3) {
                                            Text(resolvedPara != nil ? String(format: "定位第 %02d 段", (resolvedPara ?? 0) + 1) : "打开原文")
                                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                            Image(systemName: "arrow.up.right")
                                                .font(.system(size: 9.5, weight: .semibold))
                                        }
                                        .padding(.horizontal, 11)
                                        .frame(height: 32)
                                        .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                        .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                        .frame(minHeight: 38)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier(gIdx == 0 && eIdx == 0 ? "vocabDetail.jumpToArticle" : "vocabDetail.jumpEncounter.\(gIdx)_\(eIdx)")
                                }
                            }
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme).opacity(0.68))
                        )
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private func aiNoteCard(_ item: VocabItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("AI 精讲与笔记")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(isEditingNote ? "保存" : (item.aiNote.isEmpty ? "添加笔记" : "编辑")) {
                    if isEditingNote {
                        commitNoteEdit(for: item)
                        AppTheme.hideKeyboard()
                        isEditingNote = false
                    } else {
                        draftNote = item.aiNote
                        isEditingNote = true
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            }

            if isEditingNote {
                TextEditor(text: $draftNote)
                    .font(.system(size: 14.5))
                    .compatibleHiddenScrollBackground()
                    .frame(minHeight: 130)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if !item.aiNote.isEmpty {
                RichMarkdownView(markdown: item.aiNote, fontSize: 14.5)
            } else {
                Text("暂无 AI 精讲或学习笔记。在阅读页打开 AI 精讲后会自动同步，也可以点击右上角手动添加。")
                    .font(.system(size: 13.5))
                    .lineSpacing(3.5)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private func commitNoteEdit(for item: VocabItem) {
        let trimmed = draftNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != item.aiNote.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        store.updateVocabNote(id: item.id, aiNote: trimmed)
        AppDiagnostics.logger.log(
            .info,
            module: "vocab",
            event: "note_edited",
            fields: [
                "item_ref": .string(AppDiagnostics.shortRef(item.id)),
                "note_chars": .integer(Int64(trimmed.count)),
            ]
        )
    }

    private func bottomActionsCard(_ item: VocabItem) -> some View {
        HStack(spacing: 12) {
            Button {
                UIPasteboard.general.string = item.toKnowledgeBaseMarkdown()
                AppDiagnostics.logger.log(
                    .info,
                    module: "vocab",
                    event: "markdown_exported",
                    fields: ["item_count": .integer(1), "encounter_count": .integer(Int64(item.encounters.count))]
                )
                copiedToast = "已复制 Markdown"
                Task {
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    copiedToast = nil
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(copiedToast ?? "复制知识库笔记")
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vocabDetail.copyMarkdownButton")

            Button(role: .destructive) {
                store.deleteVocab(id: item.id)
                dismiss()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 48, height: 46)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除词条")
        }
    }

    private func highlightedSentence(_ sentence: String, term: String) -> AttributedString {
        var attr = AttributedString(sentence)
        let candidates = Self.inflectedHighlightCandidates(for: term)
        for cand in candidates {
            if let r = LookupDetailSheet.findHighlightRange(of: cand, in: sentence, attributed: attr) {
                attr[r].font = .system(size: 14.5, weight: .semibold)
                attr[r].foregroundColor = AppTheme.warmHighlight
                break
            }
        }
        return attr
    }

    static func inflectedHighlightCandidates(for term: String) -> [String] {
        LocalDictionaryEngine.shared.surfaceFormCandidates(for: term)
    }
}
