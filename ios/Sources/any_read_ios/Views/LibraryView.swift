import AnyDiagnostics
import SwiftUI
import UIKit

public enum ImportLaunchMode: String, Identifiable, Sendable {
    case paste = "paste"
    case cameraScan = "camera"
    case photoLibrary = "photo"

    public var id: String { rawValue }
}

public struct LibraryView: View {
    @Binding public var selectedTab: Int
    @Binding public var externalOpenScanner: Bool
    public let dismissModalsToken: Int

    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText: String = ""
    @State private var selectedFilter: String = "all"
    @State private var importSheetMode: ImportLaunchMode? = nil
    @State private var showQuickDict: Bool = false
    @State private var queuedImportedReaderArticle: ReadArticle? = nil
    @State private var newlyImportedReaderArticle: ReadArticle? = nil
    @State private var showOfflineSyncHintBanner: Bool = false
    @State private var dismissedSyncErrorMessage: String? = nil
    #if DEBUG
    @State private var debugAutoOpenArticle: ReadArticle? = nil
    #endif

    private static let canonicalPlatformOrder: [String] = [
        "douyin", "tiktok", "youtube", "bilibili", "podcast", "photo", "book", "web", "manual",
    ]
    private static let fixedFilterIds: Set<String> = ["all", "unread", "starred"]

    private var presentPlatformSet: Set<String> {
        Set(
            store.articles
                .map { $0.sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    private var filterOptions: [(id: String, title: String)] {
        var out: [(id: String, title: String)] = [
            ("all", "全部"),
            ("unread", "未读"),
            ("starred", "置顶"),
        ]
        let present = presentPlatformSet
        var appended = Self.fixedFilterIds

        for platform in Self.canonicalPlatformOrder where present.contains(platform) {
            out.append((platform, AppTheme.platformLabel(platform)))
            appended.insert(platform)
        }
        for custom in present.subtracting(appended).sorted() {
            out.append((custom, AppTheme.platformLabel(custom)))
            appended.insert(custom)
        }
        if !selectedFilter.isEmpty && !appended.contains(selectedFilter) {
            out.append((selectedFilter, AppTheme.platformLabel(selectedFilter)))
        }
        return out
    }

    public init(
        selectedTab: Binding<Int> = .constant(0),
        externalOpenScanner: Binding<Bool> = .constant(false),
        dismissModalsToken: Int = 0
    ) {
        self._selectedTab = selectedTab
        self._externalOpenScanner = externalOpenScanner
        self.dismissModalsToken = dismissModalsToken
    }

    private var isUnfilteredHome: Bool {
        selectedFilter == "all" && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Most recently active in-progress article for the top Continue-Reading spotlight card.
    private var continueReadingArticle: ReadArticle? {
        guard isUnfilteredHome else { return nil }
        return store.articles.first(where: { $0.readProgress > 0.02 && $0.readProgress < 0.98 })
    }

    private var filteredArticles: [ReadArticle] {
        let base = store.articles.filter { a in
            let matchFilter: Bool
            switch selectedFilter {
            case "all": matchFilter = true
            case "unread": matchFilter = a.readProgress < 0.98
            case "starred": matchFilter = a.isStarred
            default: matchFilter = a.sourcePlatform.lowercased() == selectedFilter
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let matchQuery = q.isEmpty
                || a.title.lowercased().contains(q)
                || a.titleZh.lowercased().contains(q)
                || a.sourceAuthor.lowercased().contains(q)
                || a.submittedBy.lowercased().contains(q)
                || a.tags.contains(where: { $0.lowercased().contains(q) })
            return matchFilter && matchQuery
        }
        // Apple HIG zero first-screen duplication: exclude the Hero article from the regular feed directly below
        if let heroId = continueReadingArticle?.id {
            return base.filter { $0.id != heroId }
        }
        return base
    }

    public var body: some View {
        CompatibleNavigationContainer {
            ZStack(alignment: .bottom) {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    UnifiedRootHeader(title: "Any Read") {
                        HStack(spacing: 2) {
                            Button {
                                showQuickDict = true
                            } label: {
                                Image(systemName: "character.book.closed")
                                    .font(.system(size: 15.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 40, height: 38)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("离线查词")
                            .accessibilityIdentifier("library.quickDictButton")

                            Button {
                                AppHaptics.selection()
                                if store.hasServerToken {
                                    dismissedSyncErrorMessage = nil
                                    Task { await store.syncAllFromServer(trigger: "toolbar_button") }
                                } else {
                                    AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                                        showOfflineSyncHintBanner = true
                                    }
                                }
                            } label: {
                                Group {
                                    if store.isSyncing {
                                        ProgressView().scaleEffect(0.75)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 15.5, weight: .medium))
                                            .foregroundStyle(.primary)
                                    }
                                }
                                .frame(width: 40, height: 38)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("同步")
                            .accessibilityIdentifier("library.syncButton")

                            Menu {
                                Button {
                                    importSheetMode = .cameraScan
                                } label: {
                                    Label("拍照扫描", systemImage: "doc.viewfinder")
                                }
                                .accessibilityIdentifier("library.importMenu.scan")

                                Button {
                                    importSheetMode = .photoLibrary
                                } label: {
                                    Label("相册选图", systemImage: "photo.on.rectangle")
                                }
                                .accessibilityIdentifier("library.importMenu.photo")

                                Button {
                                    importSheetMode = .paste
                                } label: {
                                    Label("粘贴文本", systemImage: "doc.on.clipboard")
                                }
                                .accessibilityIdentifier("library.importMenu.paste")
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 40, height: 38)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("导入")
                            .accessibilityIdentifier("library.importButton")
                        }
                        .padding(.horizontal, 4)
                        .adaptiveGlass(in: Capsule(style: .continuous))
                    }

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 14) {
                            searchBar
                            platformFilterBar

                            if showOfflineSyncHintBanner && !store.hasServerToken {
                                HStack(spacing: 10) {
                                    Image(systemName: "icloud.slash")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Text("当前为离线单机模式，登录自托管服务端后即可多端同步")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    Button {
                                        showOfflineSyncHintBanner = false
                                        selectedTab = 2
                                    } label: {
                                        Text("去登录")
                                            .font(.system(size: 12, weight: .semibold))
                                            .padding(.horizontal, 10)
                                            .frame(height: 28)
                                            .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                            .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                    }
                                    .buttonStyle(.plain)
                                    Button {
                                        showOfflineSyncHintBanner = false
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                            .frame(width: 28, height: 28)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("关闭提示")
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
                                )
                            } else if let syncErr = store.lastSyncError, !syncErr.isEmpty, dismissedSyncErrorMessage != syncErr {
                                HStack(spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.orange)
                                    Text(syncErr)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    if !store.hasServerToken {
                                        Button {
                                            dismissedSyncErrorMessage = syncErr
                                            selectedTab = 2
                                        } label: {
                                            Text("账号设置")
                                                .font(.system(size: 12, weight: .semibold))
                                                .padding(.horizontal, 10)
                                                .frame(height: 28)
                                                .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                                .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    Button {
                                        dismissedSyncErrorMessage = syncErr
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                            .frame(width: 28, height: 28)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("关闭错误提示")
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
                                )
                            }

                            if let hero = continueReadingArticle {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("继续精读")
                                        .font(AppFont.sectionHeader)
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 4)

                                    NavigationLink {
                                        ReaderView(article: hero)
                                    } label: {
                                        continueReadingCard(hero)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("library.articleCard.\(hero.id)")
                                    .contextMenu { articleContextMenu(hero) }
                                }
                                .padding(.top, 2)
                            }

                            if filteredArticles.isEmpty && continueReadingArticle == nil {
                                emptyStateView
                            } else if !filteredArticles.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    if continueReadingArticle != nil {
                                        Text("全部文库")
                                            .font(AppFont.sectionHeader)
                                            .foregroundStyle(.secondary)
                                            .padding(.leading, 4)
                                            .padding(.top, 4)
                                    }

                                    LazyVStack(spacing: 12) {
                                        ForEach(filteredArticles) { article in
                                            NavigationLink {
                                                ReaderView(article: article)
                                            } label: {
                                                articleCard(article)
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityIdentifier("library.articleCard.\(article.id)")
                                            .contextMenu { articleContextMenu(article) }
                                        }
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
                    .refreshable {
                        await store.syncAllFromServer(trigger: "pull_to_refresh")
                    }
                }

                FloatingTabBar(selectedTab: $selectedTab)
            }
            .compatibleHiddenNavBar()
            .sheet(item: $importSheetMode, onDismiss: {
                if let pending = queuedImportedReaderArticle {
                    queuedImportedReaderArticle = nil
                    newlyImportedReaderArticle = pending
                }
            }) { launchMode in
                ManualImportArticleSheet(initialMode: launchMode) { createdArticle in
                    queuedImportedReaderArticle = createdArticle
                }
            }
            .sheet(isPresented: $showQuickDict) {
                QuickDictionarySheet()
            }
            .fullScreenCover(item: $newlyImportedReaderArticle) { created in
                CompatibleNavigationContainer {
                    ReaderView(article: created)
                }
            }
            .onChange(of: dismissModalsToken) { _ in
                queuedImportedReaderArticle = nil
                importSheetMode = nil
                showQuickDict = false
                newlyImportedReaderArticle = nil
                #if DEBUG
                debugAutoOpenArticle = nil
                #endif
            }
            .onChange(of: externalOpenScanner) { triggered in
                if triggered {
                    externalOpenScanner = false
                    importSheetMode = DocumentOCRService.isDocumentScannerSupported ? .cameraScan : .photoLibrary
                }
            }
            .onChange(of: store.articles.count) { _ in
                if !Self.fixedFilterIds.contains(selectedFilter) && !presentPlatformSet.contains(selectedFilter) {
                    selectedFilter = "all"
                }
            }
            #if DEBUG
            .fullScreenCover(item: $debugAutoOpenArticle) { art in
                CompatibleNavigationContainer {
                    ReaderView(article: art)
                }
            }
            .onAppear {
                let mode = ProcessInfo.processInfo.environment["ANYREAD_DEBUG_DEMO_LOOKUP"] ?? ""
                if mode == "ocr_preview" && importSheetMode == nil {
                    importSheetMode = .paste
                } else if (mode == "word" || mode == "phrase" || mode == "bilingual" || mode == "reader" || mode == "detail_ai" || mode == "reader_audio_tools" || mode == "reader_audio_tools_empty" || mode == "reader_audio_bar"),
                   debugAutoOpenArticle == nil,
                   let first = store.articles.first(where: { $0.id == "local_demo_douyin_01" }) ?? store.articles.first {
                    debugAutoOpenArticle = first
                }
            }
            #endif
        }
    }

    @ViewBuilder
    private func articleContextMenu(_ article: ReadArticle) -> some View {
        Button {
            Task { await store.toggleStar(articleId: article.id) }
        } label: {
            Label(article.isStarred ? "取消置顶" : "置顶", systemImage: article.isStarred ? "bookmark.slash" : "bookmark")
        }
        Button {
            let markAsRead = article.readProgress < 0.98
            let nextProg: Double = markAsRead ? 1.0 : 0.0
            let nextPara: Int = markAsRead ? max(0, article.paragraphs.count - 1) : 0
            store.updateReadProgress(
                articleId: article.id,
                progress: nextProg,
                lastParagraphIndex: nextPara,
                allowDecrease: true
            )
        } label: {
            Label(article.readProgress >= 0.98 ? "标为未读" : "标为已读", systemImage: article.readProgress >= 0.98 ? "circle" : "checkmark.circle")
        }
        Button(role: .destructive) {
            Task { await store.deleteArticle(id: article.id) }
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: store.articles.isEmpty ? "books.vertical" : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text(store.articles.isEmpty ? "文库暂无文章" : "未找到匹配文章")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            if !store.articles.isEmpty {
                Button("清除筛选") {
                    searchText = ""
                    selectedFilter = "all"
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
            } else {
                HStack(spacing: 10) {
                    Button("拍照 / 选图入库") {
                        importSheetMode = DocumentOCRService.isDocumentScannerSupported ? .cameraScan : .photoLibrary
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))

                    Button("粘贴文本") {
                        importSheetMode = .paste
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                }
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

            TextField("搜索标题、作者或标签", text: $searchText)
                .font(.system(size: 15))
                .submitLabel(.search)
                .onSubmit { AppTheme.hideKeyboard() }
                .accessibilityIdentifier("library.searchField")

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
                .accessibilityIdentifier("library.clearSearchButton")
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

    private var platformFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(filterOptions, id: \.id) { item in
                    let isSelected = selectedFilter == item.id
                    Button {
                        AppHaptics.selection()
                        AppMotion.animate(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                            selectedFilter = item.id
                        }
                        AppDiagnostics.logger.log(
                            .debug,
                            module: "library",
                            event: "filter_changed",
                            fields: ["filter": .string(AppDiagnostics.safeLabel(item.id))]
                        )
                    } label: {
                        Text(item.title)
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(
                                Capsule(style: .continuous).fill(
                                    isSelected
                                        ? AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                        : AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                )
                            )
                            .foregroundStyle(
                                isSelected
                                    ? AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme)
                                    : .primary
                            )
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.filter.\(item.id)")
                }
            }
        }
    }

    private func continueReadingCard(_ article: ReadArticle) -> some View {
        let pct = Int((article.readProgress * 100).rounded())
        let estMin = max(1, Int(ceil(Double(max(1, article.wordCount)) / 150.0)))
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Image(systemName: AppTheme.platformIcon(article.sourcePlatform))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(AppTheme.platformLabel(article.sourcePlatform))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                if !article.cefrLevel.isEmpty {
                    Text(article.cefrLevel)
                        .font(AppFont.badge)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("已读 \(pct)%")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(AppTheme.warmHighlight)
            }

            Text(article.title)
                .font(.system(size: 18, weight: .bold))
                .tracking(-0.3)
                .lineSpacing(3)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(2)

            if !article.titleZh.isEmpty {
                Text(article.titleZh)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            GeometryReader { geo in
                let w = geo.size.width.isFinite ? max(0, geo.size.width) : 0
                let ratio = article.readProgress.isFinite ? min(1, max(0, article.readProgress)) : 0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: w > 0 ? max(8, w * ratio) : 0)
                }
            }
            .frame(height: 3.5)

            HStack(spacing: 8) {
                if let author = AppTheme.displayAuthor(article.sourceAuthor) {
                    Text(author)
                        .lineLimit(1)
                    Text("·")
                }
                Text("\(article.wordCount) 词 · 约 \(estMin) 分钟")
                Spacer()
                HStack(spacing: 3) {
                    Text("继续阅读")
                        .font(.system(size: 12.5, weight: .semibold))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.primary)
            }
            .font(AppFont.meta)
            .foregroundStyle(Color.primary.opacity(0.48))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 17)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.75)
        )
    }

    private func articleCard(_ article: ReadArticle) -> some View {
        let estMin = max(1, Int(ceil(Double(max(1, article.wordCount)) / 150.0)))
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: AppTheme.platformIcon(article.sourcePlatform))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(AppTheme.platformLabel(article.sourcePlatform))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                if !article.cefrLevel.isEmpty {
                    Text(article.cefrLevel)
                        .font(AppFont.badge)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                        .foregroundStyle(.secondary)
                }
                if article.isStarred {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(AppTheme.warmHighlight)
                }
                if article.resolvedAudioSource != .none {
                    HStack(spacing: 2.5) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(article.resolvedAudioSource.badgeTitle)
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(AppTheme.pillUnselectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                    .foregroundStyle(.secondary)
                }
                if article.readProgress >= 0.98 {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(article.submittedBy)
                    .font(AppFont.meta)
                    .foregroundStyle(Color.primary.opacity(0.42))
            }

            Text(article.title)
                .font(AppFont.cardTitle)
                .tracking(-0.2)
                .lineSpacing(2.5)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(2)

            if !article.titleZh.isEmpty {
                Text(article.titleZh)
                    .font(AppFont.cardSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                if let author = AppTheme.displayAuthor(article.sourceAuthor) {
                    Text(author)
                        .lineLimit(1)
                    Text("·")
                }
                Text(article.publishedAt)
                Spacer()
                Text("\(article.wordCount) 词 · 约 \(estMin) 分钟")
            }
            .font(AppFont.meta)
            .foregroundStyle(Color.primary.opacity(0.45))
            .padding(.top, 2)

            if article.readProgress > 0 && article.readProgress < 0.98 {
                ProgressView(value: article.readProgress)
                    .tint(.primary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
        )
    }
}

// MARK: - Unified Article Import Sheet (Camera Multi-Page Scan + Photo OCR + Paste + Optional AI Polish)

private struct ManualImportArticleSheet: View {
    let initialMode: ImportLaunchMode
    let onOpenInReader: ((ReadArticle) -> Void)?

    @ObservedObject private var store = ReadLibraryStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var title: String
    @State private var titleZh: String = ""
    @State private var sourcePlatform: String
    @State private var sourceAuthor: String = ""
    @State private var sourceUrl: String = ""
    @State private var publishedAt: String = Self.todayString()
    @State private var submittedBy: String = ReadLibraryStore.shared.preferences.loggedInUsername.isEmpty ? "reader" : ReadLibraryStore.shared.preferences.loggedInUsername
    @State private var cefrLevel: String = ""
    @State private var summary: String = ""
    @State private var tagsText: String = ""
    @State private var rawText: String = ""
    @State private var showMoreMetadata: Bool = false
    @State private var autoInferredHeadingLine: String? = nil

    @State private var showDocumentScanner: Bool = false
    @State private var showPhotoPicker: Bool = false
    @State private var isRunningOCR: Bool = false
    @State private var ocrProgressLabel: String = ""
    @State private var ocrPagesRecognized: Int = 0
    @State private var ocrTask: Task<Void, Never>? = nil

    @State private var isPolishingWithAI: Bool = false
    @State private var aiPolishTask: Task<Void, Never>? = nil
    @State private var polishedParagraphs: [ArticleParagraph]? = nil
    @State private var polishedTextSnapshot: String = ""
    @State private var statusBannerText: String? = nil

    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String? = nil
    @State private var didHandleInitialLaunch: Bool = false

    private let platformOptions = ["photo", "book", "manual", "douyin", "youtube", "bilibili", "tiktok", "podcast", "web"]
    private let cefrOptions = ["", "A1", "A2", "B1", "B2", "C1", "C2"]

    init(
        initialMode: ImportLaunchMode = .paste,
        onOpenInReader: ((ReadArticle) -> Void)? = nil
    ) {
        self.initialMode = initialMode
        self.onOpenInReader = onOpenInReader
        self._title = State(initialValue: "")
        self._sourcePlatform = State(initialValue: (initialMode == .cameraScan || initialMode == .photoLibrary) ? "photo" : "manual")
    }

    private var effectiveBodyForImport: String {
        OCRTextPostProcessor.stripLeadingInferredHeading(
            from: rawText,
            finalTitle: title,
            inferredHeading: autoInferredHeadingLine
        )
    }

    private var hasNonDefaultExtraMetadata: Bool {
        !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !tagsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var liveWordCount: Int {
        LocalDictionaryEngine.tokenizeWords(effectiveBodyForImport).count
    }

    private var liveParagraphCount: Int {
        effectiveBodyForImport.isEmpty
            ? 0
            : ReadLibraryStore.splitPlainTextLocally(effectiveBodyForImport).count
    }

    private var readyLLMProvider: LLMProviderConfig? {
        if let active = store.activeLLMProvider, active.hasAPIKey {
            return active
        }
        return store.llmProviders.first(where: { $0.hasAPIKey })
    }

    private var canImport: Bool {
        !isSubmitting
            && !isRunningOCR
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme)
                    .ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 18) {
                        UnifiedGroupSection("采集与英文正文") {
                            VStack(alignment: .leading, spacing: 12) {
                                // 3-path capture bar (Camera Scan / Photo Picker / Clipboard Paste)
                                HStack(spacing: 8) {
                                    captureActionPill(
                                        icon: "doc.viewfinder",
                                        title: "拍照扫描",
                                        id: "import.scanCameraButton"
                                    ) {
                                        startCameraScan()
                                    }

                                    captureActionPill(
                                        icon: "photo.on.rectangle",
                                        title: "相册选图",
                                        id: "import.pickPhotosButton"
                                    ) {
                                        sourcePlatform = "photo"
                                        showPhotoPicker = true
                                    }

                                    captureActionPill(
                                        icon: "doc.on.clipboard",
                                        title: "粘贴",
                                        id: "import.pasteClipboard"
                                    ) {
                                        if let clip = UIPasteboard.general.string, !clip.isEmpty {
                                            rawText = clip
                                            polishedParagraphs = nil
                                            autoInferTitleIfNeeded(from: clip)
                                            AppHaptics.selection()
                                        }
                                    }
                                }

                                HStack(spacing: 8) {
                                    if isRunningOCR {
                                        ProgressView().scaleEffect(0.75)
                                        Text(ocrProgressLabel.isEmpty ? "正在离线识别英文…" : ocrProgressLabel)
                                            .font(AppFont.meta)
                                            .foregroundStyle(.primary)
                                    } else {
                                        Text(
                                            liveWordCount > 0
                                                ? "已识别 \(liveWordCount) 词 · \(liveParagraphCount) 段" + (ocrPagesRecognized > 0 ? "（共 \(ocrPagesRecognized) 页）" : "")
                                                : "端上离线 OCR，原图识别后即刻销毁不上传"
                                        )
                                        .font(AppFont.meta)
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer(minLength: 4)

                                    if let llm = readyLLMProvider, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Button {
                                            runAIPolish(provider: llm)
                                        } label: {
                                            HStack(spacing: 4) {
                                                if isPolishingWithAI {
                                                    ProgressView().scaleEffect(0.68)
                                                } else {
                                                    Image(systemName: "sparkles")
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                }
                                                Text(isPolishingWithAI ? "整理中…" : "AI 智能整理")
                                                    .font(.system(size: 12, weight: .semibold))
                                            }
                                            .padding(.horizontal, 10)
                                            .frame(height: 28)
                                            .background(Capsule().fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme)))
                                            .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isPolishingWithAI || isRunningOCR)
                                        .accessibilityIdentifier("import.aiPolishButton")
                                    }
                                }

                                if let banner = statusBannerText, !banner.isEmpty {
                                    Text(banner)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }

                                ZStack(alignment: .topLeading) {
                                    TextEditor(text: $rawText)
                                        .font(.system(size: 15))
                                        .compatibleHiddenScrollBackground()
                                        .frame(height: 186)
                                        .padding(8)
                                        .onChange(of: rawText) { next in
                                            if polishedParagraphs != nil && next != polishedTextSnapshot {
                                                polishedParagraphs = nil
                                            }
                                        }
                                        .accessibilityIdentifier("import.bodyEditor")

                                    if rawText.isEmpty {
                                        Text("拍摄书页/屏幕、从相册选多张图或粘贴英文正文，自动修复断词并保留自然分段…")
                                            .font(.system(size: 14.5))
                                            .lineSpacing(3)
                                            .foregroundStyle(Color(UIColor.placeholderText))
                                            .padding(.horizontal, 13)
                                            .padding(.vertical, 16)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .background(
                                    RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                                        .fill(AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                )
                                .clipShape(RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                            }
                            .padding(14)
                        }

                        UnifiedGroupSection("基础信息") {
                            UnifiedLabeledFieldRow(
                                label: "主标题",
                                placeholder: "英文或主标题（必填）",
                                text: $title,
                                autocapitalization: .words,
                                disableAutocorrection: false,
                                accessibilityId: "import.titleField"
                            )

                            UnifiedRowDivider(leadingInset: 16)

                            UnifiedLabeledFieldRow(
                                label: "副标题",
                                placeholder: "中文副标题（可选）",
                                text: $titleZh,
                                disableAutocorrection: false,
                                accessibilityId: "import.titleZhField"
                            )

                            UnifiedRowDivider(leadingInset: 16)

                            HStack(alignment: .center, spacing: 12) {
                                Text("来源平台")
                                    .font(AppFont.rowTitle)
                                    .foregroundStyle(.primary)
                                    .frame(width: 72, alignment: .leading)
                                Spacer()
                                Picker("来源", selection: $sourcePlatform) {
                                    ForEach(platformOptions, id: \.self) { p in
                                        Text(AppTheme.platformLabel(p)).tag(p)
                                    }
                                }
                                .pickerStyle(.menu)
                                .tint(.primary)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 50)

                            UnifiedRowDivider(leadingInset: 16)

                            HStack(alignment: .center, spacing: 12) {
                                Text("难度分级")
                                    .font(AppFont.rowTitle)
                                    .foregroundStyle(.primary)
                                    .frame(width: 72, alignment: .leading)
                                Spacer()
                                Picker("CEFR", selection: $cefrLevel) {
                                    ForEach(cefrOptions, id: \.self) { level in
                                        Text(level.isEmpty ? "自动 / 未设" : level).tag(level)
                                    }
                                }
                                .pickerStyle(.menu)
                                .tint(.primary)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 50)

                            UnifiedRowDivider(leadingInset: 16)

                            UnifiedLabeledFieldRow(
                                label: "作者",
                                placeholder: "作者 / 书名 / 博主（可选）",
                                text: $sourceAuthor,
                                autocapitalization: .words,
                                disableAutocorrection: false
                            )

                            UnifiedRowDivider(leadingInset: 16)

                            let expanded = showMoreMetadata || hasNonDefaultExtraMetadata
                            Button {
                                AppHaptics.selection()
                                AppMotion.animate(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                                    showMoreMetadata = !expanded
                                }
                            } label: {
                                HStack(alignment: .center, spacing: 12) {
                                    Text("更多元数据")
                                        .font(AppFont.rowTitle)
                                        .foregroundStyle(.primary)
                                    Spacer(minLength: 8)
                                    Text(hasNonDefaultExtraMetadata ? "已填写" : "导读 · 链接 · 标签")
                                        .font(AppFont.rowValue)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 50)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("import.moreMetadataToggle")

                            if expanded {
                                UnifiedRowDivider(leadingInset: 16)

                                UnifiedLabeledFieldRow(
                                    label: "简短导读",
                                    placeholder: "一句话摘要（可选）",
                                    text: $summary,
                                    disableAutocorrection: false
                                )

                                UnifiedRowDivider(leadingInset: 16)

                                UnifiedLabeledFieldRow(
                                    label: "原链接",
                                    placeholder: "https://...（可选）",
                                    text: $sourceUrl,
                                    isURL: true
                                )

                                UnifiedRowDivider(leadingInset: 16)

                                UnifiedLabeledFieldRow(
                                    label: "标签",
                                    placeholder: "逗号分隔，如 ai, essay",
                                    text: $tagsText
                                )

                                UnifiedRowDivider(leadingInset: 16)

                                UnifiedLabeledFieldRow(
                                    label: "发布日期",
                                    placeholder: "YYYY-MM-DD",
                                    text: $publishedAt,
                                    isCode: true
                                )

                                UnifiedRowDivider(leadingInset: 16)

                                UnifiedLabeledFieldRow(
                                    label: "提交人",
                                    placeholder: "如 alex",
                                    text: $submittedBy
                                )
                            }
                        }

                        if let err = errorMessage {
                            Text(err)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.red)
                                .padding(.horizontal, 6)
                        }

                        Button {
                            AppTheme.hideKeyboard()
                            submit(openImmediately: true)
                        } label: {
                            HStack(spacing: 6) {
                                if isSubmitting {
                                    ProgressView()
                                        .tint(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                        .scaleEffect(0.85)
                                } else {
                                    Text("导入并开始精读")
                                        .font(.system(size: 15.5, weight: .semibold))
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(
                                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                                    .fill(AppTheme.pillSelectedBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
                                    .opacity(canImport ? 1.0 : 0.35)
                            )
                            .foregroundStyle(AppTheme.pillSelectedForeground(theme: store.preferences.colorTheme, scheme: colorScheme))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canImport)
                        .accessibilityIdentifier("import.submitAndReadButton")
                    }
                    .frame(maxWidth: 700, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, AppTheme.isPad ? 24 : 16)
                    .padding(.top, 14)
                    .padding(.bottom, 28)
                }
                .compatibleScrollDismissesKeyboard()
            }
            .compatibleInlineNavigationTitle("导入精读")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") {
                        ocrTask?.cancel()
                        aiPolishTask?.cancel()
                        AppTheme.hideKeyboard()
                        dismiss()
                    }
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("import.cancelButton")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        AppTheme.hideKeyboard()
                        submit(openImmediately: false)
                    } label: {
                        if isSubmitting {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Text("导入")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(canImport ? Color.primary : Color.secondary.opacity(0.5))
                        }
                    }
                    .disabled(!canImport)
                    .accessibilityIdentifier("import.submitButton")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { AppTheme.hideKeyboard() }
                }
            }
            .fullScreenCover(isPresented: $showDocumentScanner) {
                DocumentCameraScannerSheet(
                    onScanCompleted: { cgImages in
                        showDocumentScanner = false
                        runOfflineOCR(on: cgImages, source: "camera")
                    },
                    onCancel: {
                        showDocumentScanner = false
                    },
                    onError: { err in
                        showDocumentScanner = false
                        errorMessage = err.localizedDescription
                    }
                )
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showPhotoPicker) {
                MultiPhotoOCRPickerSheet(
                    maxSelection: 12,
                    onImagesLoaded: { cgImages in
                        showPhotoPicker = false
                        runOfflineOCR(on: cgImages, source: "photo_library")
                    },
                    onCancel: {
                        showPhotoPicker = false
                    }
                )
            }
            .onAppear {
                guard !didHandleInitialLaunch else { return }
                didHandleInitialLaunch = true
                #if DEBUG
                if ProcessInfo.processInfo.environment["ANYREAD_DEBUG_DEMO_LOOKUP"] == "ocr_preview" {
                    runDebugSyntheticBookPageOCR()
                    return
                }
                #endif
                switch initialMode {
                case .cameraScan:
                    startCameraScan()
                case .photoLibrary:
                    showPhotoPicker = true
                case .paste:
                    break
                }
            }
            .onDisappear {
                ocrTask?.cancel()
                aiPolishTask?.cancel()
            }
        }
    }

    private func captureActionPill(
        icon: String,
        title: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(AppTheme.canvasBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
            )
            .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .disabled(isRunningOCR || isSubmitting)
        .accessibilityIdentifier(id)
    }

    private func startCameraScan() {
        sourcePlatform = "photo"
        errorMessage = nil
        if DocumentOCRService.isDocumentScannerSupported {
            showDocumentScanner = true
        } else {
            statusBannerText = "当前设备不支持相机文档扫描，已切换为从相册选图识别"
            showPhotoPicker = true
        }
    }

    private func runOfflineOCR(on cgImages: [CGImage], source: String) {
        guard !cgImages.isEmpty else { return }
        ocrTask?.cancel()
        errorMessage = nil
        statusBannerText = nil
        isRunningOCR = true
        ocrProgressLabel = "正在离线识别第 1 / \(cgImages.count) 页…"

        ocrTask = Task {
            do {
                let res = try await DocumentOCRService.recognizePages(
                    cgImages: cgImages,
                    source: source
                ) { current, total in
                    self.ocrProgressLabel = "正在离线识别第 \(current) / \(total) 页…"
                }
                guard !Task.isCancelled else { return }
                isRunningOCR = false
                ocrProgressLabel = ""
                ocrPagesRecognized += res.pageCount
                polishedParagraphs = nil

                let existingTrimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if existingTrimmed.isEmpty {
                    rawText = res.cleanedText
                } else {
                    rawText = existingTrimmed + "\n\n" + res.cleanedText
                }
                autoInferTitleIfNeeded(from: rawText)
                statusBannerText = "已完成 \(res.pageCount) 页端上离线识别（\(res.wordCount) 词），可直接入库或点按 AI 智能整理"
                AppHaptics.success()
            } catch {
                guard !Task.isCancelled else { return }
                isRunningOCR = false
                ocrProgressLabel = ""
                errorMessage = error.localizedDescription
            }
        }
    }

    private func autoInferTitleIfNeeded(from body: String) {
        guard title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let inferred = OCRTextPostProcessor.inferTitleAndStandaloneHeading(from: body) else { return }
        title = inferred.inferredTitle
        autoInferredHeadingLine = inferred.standaloneHeading
    }

    private func runAIPolish(provider: LLMProviderConfig) {
        aiPolishTask?.cancel()
        errorMessage = nil
        statusBannerText = nil
        isPolishingWithAI = true
        let inputBody = effectiveBodyForImport
        let currentTitle = title

        aiPolishTask = Task {
            do {
                let draft = try await LLMExplainService.shared.polishImportedArticle(
                    rawText: inputBody,
                    existingTitle: currentTitle,
                    provider: provider
                )
                guard !Task.isCancelled else { return }
                isPolishingWithAI = false
                if !draft.title.isEmpty { title = draft.title }
                if !draft.titleZh.isEmpty { titleZh = draft.titleZh }
                if !draft.summary.isEmpty { summary = draft.summary }
                if !draft.cefrLevel.isEmpty { cefrLevel = draft.cefrLevel }
                if !draft.tags.isEmpty && tagsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    tagsText = draft.tags.joined(separator: ", ")
                }
                if !draft.reconstructedText.isEmpty {
                    rawText = draft.reconstructedText
                    polishedTextSnapshot = draft.reconstructedText
                    autoInferredHeadingLine = nil
                }
                polishedParagraphs = draft.paragraphs.isEmpty ? nil : draft.paragraphs
                let phraseTotal = draft.paragraphs.reduce(0) { acc, p in
                    acc + p.sentences.reduce(0) { $0 + $1.phrases.count }
                }
                statusBannerText = "AI 智能整理完成：已生成双语分段与 \(phraseTotal) 处核心短语标注"
                AppHaptics.success()
            } catch {
                guard !Task.isCancelled else { return }
                isPolishingWithAI = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func submit(openImmediately: Bool) {
        errorMessage = nil
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = OCRTextPostProcessor.stripLeadingInferredHeading(
            from: rawText,
            finalTitle: cleanTitle,
            inferredHeading: autoInferredHeadingLine
        )
        guard !cleanTitle.isEmpty else { errorMessage = "请填写标题"; return }
        guard !cleanBody.isEmpty else { errorMessage = "请填写正文"; return }

        let tags = tagsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let structured = (polishedParagraphs != nil && rawText == polishedTextSnapshot) ? polishedParagraphs : nil

        isSubmitting = true
        Task {
            do {
                let created = try await store.createArticleLocallyOrRemote(
                    title: cleanTitle,
                    titleZh: titleZh.trimmingCharacters(in: .whitespacesAndNewlines),
                    sourcePlatform: sourcePlatform,
                    sourceAuthor: sourceAuthor.trimmingCharacters(in: .whitespacesAndNewlines),
                    sourceUrl: sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                    publishedAt: publishedAt.trimmingCharacters(in: .whitespacesAndNewlines),
                    submittedBy: submittedBy.trimmingCharacters(in: .whitespacesAndNewlines),
                    summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
                    cefrLevel: cefrLevel,
                    tags: tags,
                    rawText: cleanBody,
                    structuredParagraphs: structured
                )
                isSubmitting = false
                AppHaptics.success()
                if openImmediately {
                    onOpenInReader?(created)
                }
                dismiss()
            } catch {
                isSubmitting = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func todayString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    #if DEBUG
    private func runDebugSyntheticBookPageOCR() {
        sourcePlatform = "photo"
        sourceAuthor = "Paul Graham"
        let size = CGSize(width: 1120, height: 1480)
        let renderer = UIGraphicsImageRenderer(size: size)
        let sampleImg = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            let headerAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24, weight: .regular),
                .foregroundColor: UIColor.darkGray,
            ]
            ("- 42 -" as NSString).draw(at: CGPoint(x: 510, y: 54), withAttributes: headerAttr)

            let titleAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 38, weight: .bold),
                .foregroundColor: UIColor.black,
            ]
            ("The Craft of Deep Reading" as NSString).draw(at: CGPoint(x: 84, y: 140), withAttributes: titleAttr)

            let bodyFont = UIFont.systemFont(ofSize: 31, weight: .regular)
            let paraStyle = NSMutableParagraphStyle()
            paraStyle.lineSpacing = 14
            let bodyAttr: [NSAttributedString.Key: Any] = [
                .font: bodyFont,
                .foregroundColor: UIColor.black,
                .paragraphStyle: paraStyle,
            ]

            let p1 = "Reading great essays slowly is an ex-\ntraordinary habit. At the end of the day,\nhigh-agency learners notice subtle idioms\nthat skim readers miss."
            (p1 as NSString).draw(in: CGRect(x: 84, y: 240, width: 952, height: 340), withAttributes: bodyAttr)

            let p2 = "When an unfamiliar phrase boils down to\na vivid mental picture, your memory holds\non to it effortlessly across months."
            (p2 as NSString).draw(in: CGRect(x: 84, y: 640, width: 952, height: 320), withAttributes: bodyAttr)
        }
        if let cg = sampleImg.cgImage {
            runOfflineOCR(on: [cg], source: "photo_library")
        }
    }
    #endif
}
