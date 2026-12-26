import AnyDiagnostics
import SwiftUI
import UIKit

public enum VocabSortOrder: String, CaseIterable, Identifiable {
    case recent = "recent"
    case urgent = "urgent"
    case mostEncounters = "encounters"
    case alphabetical = "alpha"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .recent: return "最新动态"
        case .urgent: return "记忆紧迫度"
        case .mostEncounters: return "跨篇高频"
        case .alphabetical: return "字母 A–Z"
        }
    }
}

private struct ReaderJumpDestination: Identifiable {
    let id = UUID()
    let article: ReadArticle
    let paragraphIndex: Int?
    let sentenceText: String?
}

public struct VocabView: View {
    @Binding public var selectedTab: Int
    @Binding public var externalShowReview: Bool
    @Binding public var externalDetailItemId: String?
    public let dismissModalsToken: Int

    @ObservedObject private var store = ReadLibraryStore.shared
    @ObservedObject private var speech = SpeechService.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedStatus: String = "all"
    @State private var selectedType: String = "all" // all | word | phrase
    @State private var sortOrder: VocabSortOrder = .recent
    @State private var searchText: String = ""
    @State private var toastText: String? = nil
    @State private var showReviewSheet: Bool = false
    @State private var selectedDetailItemId: String? = nil
    @State private var queuedJumpDestination: ReaderJumpDestination? = nil
    @State private var jumpDestination: ReaderJumpDestination? = nil

    public init(
        selectedTab: Binding<Int> = .constant(1),
        externalShowReview: Binding<Bool> = .constant(false),
        externalDetailItemId: Binding<String?> = .constant(nil),
        dismissModalsToken: Int = 0
    ) {
        self._selectedTab = selectedTab
        self._externalShowReview = externalShowReview
        self._externalDetailItemId = externalDetailItemId
        self.dismissModalsToken = dismissModalsToken
    }

    private var nowMs: Int64 {
        FSRSEngine.currentEpochMS()
    }

    private var dueCount: Int {
        let now = nowMs
        return store.vocabItems.filter { $0.fsrsState != .new && $0.dueAt <= now }.count
    }

    private var newCount: Int {
        store.vocabItems.filter { $0.fsrsState == .new }.count
    }

    private var prioritizedReviewQueue: [VocabItem] {
        FSRSEngine.buildReviewQueue(from: store.vocabItems, at: nowMs, includeAheadFallback: true)
    }

    private var filteredItems: [VocabItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = store.vocabItems.filter { item in
            let statusOk = selectedStatus == "all" || item.status.rawValue == selectedStatus
            let typeOk = selectedType == "all" || item.itemType == selectedType
            let queryOk = q.isEmpty
                || item.term.lowercased().contains(q)
                || item.meaning.lowercased().contains(q)
                || item.contextSentence.lowercased().contains(q)
                || item.encounters.contains(where: { $0.sentence.lowercased().contains(q) || $0.articleTitle.lowercased().contains(q) })
            return statusOk && typeOk && queryOk
        }
        let now = nowMs
        switch sortOrder {
        case .recent:
            return base.sorted {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending
            }
        case .urgent:
            return base.sorted { a, b in
                let aDue = a.dueAt <= now
                let bDue = b.dueAt <= now
                if aDue != bDue { return aDue }
                let ra = FSRSEngine.retrievability(of: a, at: now)
                let rb = FSRSEngine.retrievability(of: b, at: now)
                if abs(ra - rb) > 0.0001 { return ra < rb }
                return a.dueAt < b.dueAt
            }
        case .mostEncounters:
            return base.sorted {
                if $0.encounters.count != $1.encounters.count { return $0.encounters.count > $1.encounters.count }
                return $0.updatedAt > $1.updatedAt
            }
        case .alphabetical:
            return base.sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
        }
    }

    public var body: some View {
        let currentFilteredItems = filteredItems
        return CompatibleNavigationContainer {
            ZStack(alignment: .bottom) {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    UnifiedRootHeader(title: "生词本") {
                        HStack(spacing: 2) {
                            Menu {
                                Section("排序") {
                                    ForEach(VocabSortOrder.allCases) { order in
                                        Button {
                                            sortOrder = order
                                        } label: {
                                            if sortOrder == order {
                                                Label(order.title, systemImage: "checkmark")
                                            } else {
                                                Text(order.title)
                                            }
                                        }
                                    }
                                }
                                Section("类型") {
                                    typeFilterButton("all", "全部词条")
                                    typeFilterButton("word", "仅单词")
                                    typeFilterButton("phrase", "仅短语")
                                }
                            } label: {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 40, height: 38)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("排序与筛选")
                            .accessibilityIdentifier("vocab.sortMenu")

                            Button {
                                exportAllMarkdown()
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 15.5, weight: .medium))
                                    .foregroundStyle(currentFilteredItems.isEmpty ? .tertiary : .primary)
                                    .frame(width: 40, height: 38)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(currentFilteredItems.isEmpty)
                            .accessibilityLabel("导出")
                            .accessibilityIdentifier("vocab.exportButton")
                        }
                        .padding(.horizontal, 4)
                        .adaptiveGlass(in: Capsule(style: .continuous))
                    }

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 14) {
                            searchBar

                            if !store.vocabItems.isEmpty {
                                todayFSRSReviewFocusCard
                            }

                            filterPills

                            if currentFilteredItems.isEmpty {
                                emptyStateView
                            } else {
                                LazyVStack(spacing: 12) {
                                    ForEach(currentFilteredItems) { item in
                                        vocabCard(item)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: 700, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                        .padding(.top, 4)
                        .padding(.bottom, 108)
                    }
                    .compatibleScrollDismissesKeyboard()
                }

                VStack(spacing: 10) {
                    if let toastText {
                        Text(toastText)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .adaptiveGlass(in: Capsule(style: .continuous))
                            .transition(.opacity)
                    }

                    FloatingTabBar(selectedTab: $selectedTab)
                }
            }
            .compatibleHiddenNavBar()
            .sheet(isPresented: $showReviewSheet) {
                VocabReviewSheet(items: prioritizedReviewQueue)
            }
            .sheet(isPresented: Binding(
                get: { selectedDetailItemId != nil },
                set: { if !$0 { selectedDetailItemId = nil } }
            ), onDismiss: {
                if let pending = queuedJumpDestination {
                    queuedJumpDestination = nil
                    jumpDestination = pending
                }
            }) {
                if let itemId = selectedDetailItemId {
                    VocabDetailSheet(itemId: itemId) { article, paraIdx, sentenceText in
                        queuedJumpDestination = ReaderJumpDestination(article: article, paragraphIndex: paraIdx, sentenceText: sentenceText)
                    }
                }
            }
            .fullScreenCover(item: $jumpDestination) { dest in
                CompatibleNavigationContainer {
                    ReaderView(
                        article: dest.article,
                        initialJumpParagraphIndex: dest.paragraphIndex,
                        initialJumpSentenceText: dest.sentenceText
                    )
                }
            }
            .onChange(of: dismissModalsToken) { _ in
                queuedJumpDestination = nil
                showReviewSheet = false
                selectedDetailItemId = nil
                jumpDestination = nil
            }
            .onChange(of: externalShowReview) { triggered in
                if triggered {
                    externalShowReview = false
                    if !store.vocabItems.isEmpty {
                        showReviewSheet = true
                    }
                }
            }
            .onChange(of: externalDetailItemId) { targetId in
                if let targetId {
                    externalDetailItemId = nil
                    if let matched = store.vocabItems.first(where: { $0.id == targetId || $0.normalizedTerm == targetId.lowercased() }) {
                        selectedDetailItemId = matched.id
                    }
                }
            }
        }
    }

    private func typeFilterButton(_ value: String, _ label: String) -> some View {
        Button {
            selectedType = value
        } label: {
            if selectedType == value {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    /// Minimal monochrome Today FSRS-5 Focus Card.
    private var todayFSRSReviewFocusCard: some View {
        let due = dueCount
        let unseen = newCount
        let activeToday = due + unseen
        let estMinutes = activeToday > 0 ? max(1, Int(ceil(Double(activeToday) * 8.0 / 60.0))) : 1
        let streak = store.streakDays
        let total = store.vocabItems.count
        let mastered = count(of: .mastered)
        let ratio = total > 0 ? Double(mastered) / Double(total) : 0

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("今日复习")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                Text("FSRS-5")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                    .foregroundStyle(.secondary)

                Spacer()

                if streak > 0 {
                    HStack(spacing: 3.5) {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(AppTheme.warmHighlight)
                        Text("连续 \(streak) 天")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                    }
                } else {
                    Text("已掌握 \(mastered)/\(total)")
                        .font(AppFont.meta)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    if activeToday > 0 {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("\(due)")
                                    .font(.system(size: 24, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("到期")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }

                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("\(unseen)")
                                    .font(.system(size: 24, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.primary)
                                Text("新词")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text("预计 \(estMinutes) 分钟 · 按记忆提取率紧迫度出队")
                            .font(AppFont.meta)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("今日到期词条已全部清零")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("已掌握 \(mastered)/\(total) · 可随时提前巩固薄弱词")
                            .font(AppFont.meta)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    AppHaptics.impactLight()
                    showReviewSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "rectangle.stack.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(activeToday > 0 ? "开始复习" : "提前巩固")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .padding(.horizontal, 15)
                    .frame(height: 38)
                    .background(
                        Capsule(style: .continuous)
                            .fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    )
                    .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("vocab.startReviewButton")
            }

            GeometryReader { geo in
                let w = geo.size.width.isFinite ? max(0, geo.size.width) : 0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: ratio > 0 ? max(8, w * ratio) : 0)
                }
            }
            .frame(height: 3)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.65)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vocab.todayFocusCard")
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: store.vocabItems.isEmpty ? "star" : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text(store.vocabItems.isEmpty ? "暂无收藏生词" : "未找到匹配词条")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            if !store.vocabItems.isEmpty {
                Button("重置筛选") {
                    searchText = ""
                    selectedStatus = "all"
                    selectedType = "all"
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("搜索词条、释义或跨篇原句", text: $searchText)
                .font(.system(size: 15))
                .submitLabel(.search)
                .onSubmit { AppTheme.hideKeyboard() }
                .accessibilityIdentifier("vocab.searchField")

            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
                .accessibilityIdentifier("vocab.clearSearchButton")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, searchText.isEmpty ? 12 : 0)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
    }

    private var filterPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                statusPill(id: "all", title: "全部 \(store.vocabItems.count)")
                statusPill(id: "new", title: "生词 \(count(of: .new))")
                statusPill(id: "learning", title: "学习中 \(count(of: .learning))")
                statusPill(id: "mastered", title: "已掌握 \(count(of: .mastered))")
            }
        }
    }

    private func count(of status: VocabStatus) -> Int {
        store.vocabItems.filter { $0.status == status }.count
    }

    private func statusPill(id: String, title: String) -> some View {
        let active = selectedStatus == id
        return Button {
            AppHaptics.selection()
            AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) { selectedStatus = id }
        } label: {
            Text(title)
                .font(.system(size: 13, weight: active ? .semibold : .regular).monospacedDigit())
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(
                    Capsule(style: .continuous).fill(
                        active
                            ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                            : AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    )
                )
                .foregroundStyle(
                    active
                        ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme)
                        : .primary
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("vocab.filter.\(id)")
    }

    private func vocabCard(_ item: VocabItem) -> some View {
        let primarySentence = item.encounters.first?.sentence.isEmpty == false
            ? (item.encounters.first?.sentence ?? "")
            : item.contextSentence
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(item.term)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)

                if !item.phonetic.isEmpty {
                    Text("/\(item.phonetic)/")
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                if item.encounters.count > 1 {
                    Text("\(item.encounters.count) 处")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    speech.speak(item.term, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
                } label: {
                    Image(systemName: "speaker.wave.2")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("朗读 \(item.term)")

                Menu {
                    vocabActionMenuItems(for: item)
                } label: {
                    statusBadgeView(item)
                }
                .accessibilityLabel("词条状态与操作")
            }

            if !item.meaning.isEmpty {
                Text(AnchoredLookupPopover.normalizeChinesePOS(item.meaning))
                    .font(AppFont.cardSubtitle)
                    .lineSpacing(3.5)
                    .foregroundStyle(.primary)
            }

            if !primarySentence.isEmpty {
                Text(highlightedContextSentence(primarySentence, term: item.term))
                    .font(.system(size: 13.5))
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                let titleText = item.encounters.first?.articleTitle.isEmpty == false
                    ? (item.encounters.first?.articleTitle ?? "")
                    : item.sourceTitle
                let platformText = item.encounters.first?.sourcePlatform.isEmpty == false
                    ? (item.encounters.first?.sourcePlatform ?? "")
                    : item.sourcePlatform
                if !titleText.isEmpty {
                    Text([platformText.isEmpty ? nil : AppTheme.platformLabel(platformText), titleText].compactMap { $0 }.joined(separator: " · "))
                        .font(AppFont.meta)
                        .foregroundStyle(Color.primary.opacity(0.45))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !item.aiNote.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("笔记")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
        .onTapGesture {
            selectedDetailItemId = item.id
        }
        .contextMenu {
            Button {
                selectedDetailItemId = item.id
            } label: {
                Label("查看详情与语境", systemImage: "text.book.closed")
            }
            Button {
                speech.speak(item.term, accent: store.preferences.speechAccent, rate: store.preferences.speechRate)
            } label: {
                Label("朗读发音", systemImage: "speaker.wave.2")
            }
            Divider()
            vocabActionMenuItems(for: item)
        }
        .accessibilityIdentifier("vocab.card.\(item.normalizedTerm)")
    }

    @ViewBuilder
    private func vocabActionMenuItems(for item: VocabItem) -> some View {
        ForEach(VocabStatus.allCases) { st in
            Button {
                store.updateVocabStatus(id: item.id, status: st)
            } label: {
                Label(st.displayName, systemImage: item.status == st ? "checkmark" : "circle")
            }
        }
        Divider()
        Button {
            UIPasteboard.general.string = item.toKnowledgeBaseMarkdown()
            showToast("已复制 Markdown")
        } label: {
            Label("复制笔记", systemImage: "doc.on.doc")
        }
        Button(role: .destructive) {
            store.deleteVocab(id: item.id)
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private func statusBadgeView(_ item: VocabItem) -> some View {
        let status = item.status
        let isDark = AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme)
        let isDue = item.fsrsState != .new && item.dueAt <= nowMs
        return HStack(spacing: 3.5) {
            if status == .mastered && !isDue {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
            } else if status == .new || isDue {
                Circle()
                    .fill(AppTheme.warmHighlight)
                    .frame(width: 5, height: 5)
            }
            Text(isDue && status != .new ? "待复习" : status.displayName)
                .font(AppFont.badge)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            Capsule().fill(
                (status == .new || isDue)
                    ? AppTheme.warmHighlight.opacity(isDark ? 0.18 : 0.12)
                    : (status == .learning
                       ? AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                       : Color.primary.opacity(isDark ? 0.05 : 0.035))
            )
        )
        .foregroundStyle(
            (status == .new || isDue)
                ? AppTheme.warmHighlight
                : (status == .learning ? Color.primary.opacity(0.8) : Color.secondary.opacity(0.75))
        )
    }

    private func highlightedContextSentence(_ sentence: String, term: String) -> AttributedString {
        var attr = AttributedString(sentence)
        for cand in VocabDetailSheet.inflectedHighlightCandidates(for: term) {
            if let range = LookupDetailSheet.findHighlightRange(of: cand, in: sentence, attributed: attr) {
                attr[range].font = .system(size: 13.5, weight: .semibold)
                attr[range].foregroundColor = .primary
                break
            }
        }
        return attr
    }

    private func exportAllMarkdown() {
        let md = filteredItems.map { $0.toKnowledgeBaseMarkdown() }.joined(separator: "\n\n---\n\n")
        UIPasteboard.general.string = md
        AppDiagnostics.logger.log(
            .info,
            module: "vocab",
            event: "markdown_exported",
            fields: ["item_count": .integer(Int64(filteredItems.count))]
        )
        showToast("已复制 \(filteredItems.count) 条笔记")
    }

    private func showToast(_ msg: String) {
        withAnimation { toastText = msg }
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            withAnimation { toastText = nil }
        }
    }
}
