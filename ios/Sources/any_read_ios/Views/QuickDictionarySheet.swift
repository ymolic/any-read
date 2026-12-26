import AnyDiagnostics
import SwiftUI
import UIKit

/// Standalone 0ms Offline Dictionary Quick-Lookup Studio backed by the bundled 123K ECDICT SQLite database.
/// Allows instant word/phrase lookup, prefix autocomplete, pronunciation, recent history, and 1-tap Vocab save.
public struct QuickDictionarySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared

    @State private var query: String = ""
    @State private var suggestions: [LocalDictEntry] = []
    @State private var selectedEntry: LocalDictEntry? = nil
    @State private var recentQueries: [String] = UserDefaults.standard.stringArray(forKey: "anyread_recent_dict_queries") ?? ["resonate", "boil down to", "slight", "rule of thumb"]
    @State private var showSystemDict: Bool = false
    @State private var liveSearchTask: Task<Void, Never>? = nil

    public init() {}

    private var stats: LocalDictStats {
        LocalDictionaryEngine.shared.stats()
    }

    public var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                VStack(spacing: 12) {
                    searchInputBar
                        .padding(.horizontal, 16)
                        .padding(.top, 10)

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 14) {
                            if let entry = selectedEntry {
                                entryDetailCard(entry)
                            }

                            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                recentHistorySection
                                offlineInfoCard
                            } else if !suggestions.isEmpty {
                                suggestionsSection
                            } else if selectedEntry == nil {
                                notFoundCard(trimmed)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .padding(.bottom, 32)
                    }
                    .compatibleScrollDismissesKeyboard()
                }
            }
            .compatibleInlineNavigationTitle("离线查词")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        AppTheme.hideKeyboard()
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("quickDict.doneButton")
                }
            }
            .sheet(isPresented: $showSystemDict) {
                if let term = selectedEntry?.word ?? (query.isEmpty ? nil : query) {
                    SystemDictionaryView(term: term)
                }
            }
        }
    }

    private var searchInputBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("输入英文单词或短语（0ms 离线）", text: $query)
                .font(.system(size: 15.5))
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .submitLabel(.search)
                .onSubmit {
                    performExactLookup(query)
                    AppTheme.hideKeyboard()
                }
                .onChange(of: query) { newValue in
                    runLiveSearch(newValue)
                }
                .accessibilityIdentifier("quickDict.searchField")

            if !query.isEmpty {
                Button {
                    query = ""
                    suggestions = []
                    selectedEntry = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.tertiary)
                        .frame(width: 42, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
                .accessibilityIdentifier("quickDict.clearSearchButton")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, query.isEmpty ? 13 : 0)
        .frame(height: 44)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
    }

    private func entryDetailCard(_ entry: LocalDictEntry) -> some View {
        let saved = store.matchingSavedVocab(for: entry.word, lemmaHint: entry.lemmaOf)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.word)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        if !entry.phonetic.isEmpty {
                            Text("/\(entry.phonetic)/")
                                .font(.system(size: 13.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if let base = entry.lemmaOf {
                            Text("\(entry.formLabel ?? "原型") · \(base)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        speech.speak(entry.word, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                    } label: {
                        Image(systemName: speech.isSpeaking ? "speaker.wave.3.fill" : "speaker.wave.2")
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("朗读 \(entry.word)")

                    Button {
                        AppHaptics.impactLight()
                        toggleSave(entry)
                    } label: {
                        Image(systemName: saved != nil ? "star.fill" : "star")
                            .font(.system(size: 15.5, weight: .medium))
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                            .foregroundStyle(saved != nil ? AppTheme.warmHighlight : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(saved != nil ? "取消收藏" : "收藏到生词本")
                    .accessibilityIdentifier("quickDict.starButton")
                }
            }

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

            if !entry.translation.isEmpty {
                Text(AnchoredLookupPopover.normalizeChinesePOS(entry.translation))
                    .font(.system(size: 15.5))
                    .lineSpacing(4.5)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }

            let engLines = LocalDictionaryEngine.formatEnglishDefinitions(entry.definition).prefix(4)
            if !engLines.isEmpty {
                Text(engLines.joined(separator: "\n"))
                    .font(.system(size: 12.5))
                    .lineSpacing(3.5)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: entry.word) {
                Button {
                    AppDiagnostics.logger.log(
                        .debug,
                        module: "lookup",
                        event: "system_dict_opened",
                        fields: ["source": .string("quick_dict"), "is_phrase": .bool(entry.isPhrase)]
                    )
                    showSystemDict = true
                } label: {
                    Label("打开系统牛津词典", systemImage: "book.closed")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private var displayedSuggestions: [LocalDictEntry] {
        guard let selWord = selectedEntry?.word.lowercased() else { return suggestions }
        return suggestions.filter { $0.word.lowercased() != selWord }
    }

    private var suggestionsSection: some View {
        Group {
            if !displayedSuggestions.isEmpty {
                UnifiedGroupSection("相关词条") {
                    ForEach(Array(displayedSuggestions.enumerated()), id: \.element.word) { idx, entry in
                        if idx > 0 {
                            UnifiedRowDivider(leadingInset: 16)
                        }
                        Button {
                            selectedEntry = entry
                            recordRecent(entry.word)
                            AppTheme.hideKeyboard()
                        } label: {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(entry.word)
                                            .font(.system(size: 15.5, weight: .semibold))
                                            .foregroundStyle(.primary)
                                        if !entry.phonetic.isEmpty {
                                            Text("/\(entry.phonetic)/")
                                                .font(.system(size: 12, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Text(AnchoredLookupPopover.normalizeChinesePOS(entry.translation).replacingOccurrences(of: "\n", with: "；"))
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var recentHistorySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("快捷试查")
                    .font(AppFont.sectionHeader)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                Spacer()
            }

            AdaptiveTagFlow(spacing: 8) {
                ForEach(recentQueries, id: \.self) { term in
                    Button {
                        query = term
                        performExactLookup(term)
                    } label: {
                        Text(term)
                            .font(.system(size: 13.5, weight: .medium))
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .background(Capsule().fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                            .overlay(Capsule().strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("quickDict.chip.\(term)")
                }
            }
        }
    }

    private var offlineInfoCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("内置 ECDICT 离线词库")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("已就绪 \(stats.entriesCount.formatted()) 词条 · \(stats.lemmasCount.formatted()) 词形还原 · \(stats.phrasesCount.formatted()) 高频短语，无网也能 0ms 毫秒查词并一键收藏进生词本。")
                .font(.system(size: 13.5).monospacedDigit())
                .lineSpacing(4)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous).strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5))
    }

    private func notFoundCard(_ q: String) -> some View {
        VStack(spacing: 10) {
            Text("离线词库未找到「\(q)」")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: q) {
                Button("查 Apple 系统词典") {
                    showSystemDict = true
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func runLiveSearch(_ raw: String) {
        liveSearchTask?.cancel()
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            suggestions = []
            selectedEntry = nil
            return
        }
        let debounceNs: UInt64 = q.count <= 2 ? 75_000_000 : 25_000_000
        liveSearchTask = Task {
            try? await Task.sleep(nanoseconds: debounceNs)
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> ([LocalDictEntry], LocalDictEntry?) in
                let hits = LocalDictionaryEngine.shared.searchSuggestions(q, limit: 14)
                let resolved: LocalDictEntry?
                if let first = hits.first, first.word.lowercased() == q.lowercased() {
                    resolved = first
                } else if q.contains(" "), let phraseHit = LocalDictionaryEngine.shared.lookupPhrase(q) {
                    resolved = phraseHit
                } else if hits.isEmpty, let fallbackHit = LocalDictionaryEngine.shared.lookupWord(q) {
                    resolved = fallbackHit
                } else if let wordHit = LocalDictionaryEngine.shared.lookupWord(q), wordHit.lemmaOf != nil {
                    resolved = wordHit
                } else {
                    resolved = nil
                }
                return (hits, resolved)
            }.value
            guard !Task.isCancelled else { return }
            suggestions = result.0
            selectedEntry = result.1
        }
    }

    private func performExactLookup(_ raw: String) {
        liveSearchTask?.cancel()
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let isPhrase = q.contains(" ")
        let hit = isPhrase
            ? LocalDictionaryEngine.shared.lookupPhrase(q)
            : LocalDictionaryEngine.shared.lookupWord(q)
        selectedEntry = hit
        suggestions = LocalDictionaryEngine.shared.searchSuggestions(q, limit: 14)
        AppDiagnostics.logger.log(
            .debug,
            module: "dict",
            event: "quick_lookup",
            fields: [
                "is_phrase": .bool(isPhrase),
                "hit": .bool(hit != nil),
                "query_len": .integer(Int64(q.count)),
                "suggestion_count": .integer(Int64(suggestions.count)),
            ]
        )
        if let hit {
            recordRecent(hit.word)
        }
    }

    private func recordRecent(_ term: String) {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        recentQueries.removeAll { $0.lowercased() == cleaned.lowercased() }
        recentQueries.insert(cleaned, at: 0)
        if recentQueries.count > 10 { recentQueries = Array(recentQueries.prefix(10)) }
        UserDefaults.standard.set(recentQueries, forKey: "anyread_recent_dict_queries")
    }

    private func toggleSave(_ entry: LocalDictEntry) {
        if let existing = store.matchingSavedVocab(for: entry.word, lemmaHint: entry.lemmaOf) {
            store.deleteVocab(id: existing.id)
            return
        }
        store.saveVocabItem(VocabItem(
            term: entry.word,
            itemType: entry.isPhrase ? "phrase" : "word",
            phonetic: entry.phonetic,
            meaning: AnchoredLookupPopover.normalizeChinesePOS(entry.translation),
            status: .new,
            sourceTitle: "离线查词",
            sourcePlatform: "manual"
        ))
    }
}
