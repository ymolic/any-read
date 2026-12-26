import CoreGraphics
import Foundation

public struct ArticlePhrase: Codable, Hashable, Identifiable, Sendable {
    public var id: String { "\(startChar)_\(endChar)_\(text.lowercased())" }
    public let text: String
    public let startChar: Int
    public let endChar: Int
    public let zh: String
    public let note: String

    enum CodingKeys: String, CodingKey {
        case text
        case startChar = "start_char"
        case endChar = "end_char"
        case zh
        case note
    }

    public init(text: String, startChar: Int, endChar: Int, zh: String = "", note: String = "") {
        self.text = text
        self.startChar = startChar
        self.endChar = endChar
        self.zh = zh
        self.note = note
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try c.decode(String.self, forKey: .text)
        self.startChar = (try? c.decode(Int.self, forKey: .startChar)) ?? 0
        self.endChar = (try? c.decode(Int.self, forKey: .endChar)) ?? text.count
        self.zh = (try? c.decode(String.self, forKey: .zh)) ?? ""
        self.note = (try? c.decode(String.self, forKey: .note)) ?? ""
    }
}

public struct ArticleSentence: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let index: Int
    public let text: String
    public let zh: String
    public let startMs: Int?
    public let endMs: Int?
    public let phrases: [ArticlePhrase]

    enum CodingKeys: String, CodingKey {
        case id, index, text, zh
        case startMs = "start_ms"
        case endMs = "end_ms"
        case phrases
    }

    public init(
        id: String,
        index: Int,
        text: String,
        zh: String = "",
        startMs: Int? = nil,
        endMs: Int? = nil,
        phrases: [ArticlePhrase] = []
    ) {
        self.id = id
        self.index = index
        self.text = text
        self.zh = zh
        self.startMs = startMs
        self.endMs = endMs
        self.phrases = phrases
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.index = (try? c.decode(Int.self, forKey: .index)) ?? 0
        self.text = try c.decode(String.self, forKey: .text)
        self.zh = (try? c.decode(String.self, forKey: .zh)) ?? ""
        self.startMs = try? c.decode(Int.self, forKey: .startMs)
        self.endMs = try? c.decode(Int.self, forKey: .endMs)
        self.phrases = (try? c.decode([ArticlePhrase].self, forKey: .phrases)) ?? []
    }
}

public struct ArticleParagraph: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let index: Int
    public let zh: String
    public let sentences: [ArticleSentence]

    public var fullText: String {
        sentences.map(\.text).joined(separator: " ")
    }

    public var combinedZh: String {
        if !zh.isEmpty { return zh }
        let joined = sentences.map(\.zh).filter { !$0.isEmpty }.joined(separator: "")
        return joined
    }

    public init(id: String, index: Int, zh: String = "", sentences: [ArticleSentence]) {
        self.id = id
        self.index = index
        self.zh = zh
        self.sentences = sentences
    }

    enum CodingKeys: String, CodingKey {
        case id, index, zh, sentences
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.index = (try? c.decode(Int.self, forKey: .index)) ?? 0
        self.zh = (try? c.decode(String.self, forKey: .zh)) ?? ""
        self.sentences = (try? c.decode([ArticleSentence].self, forKey: .sentences)) ?? []
    }
}

public struct ReadAnnotation: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let articleId: String
    public let scopeType: String   // word | phrase | sentence | paragraph
    public let rangeKey: String
    public let kind: String        // translation | ai_explain
    public let engineId: String
    public let sourceText: String
    public let resultText: String
    public let updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case articleId = "article_id"
        case scopeType = "scope_type"
        case rangeKey = "range_key"
        case kind
        case engineId = "engine_id"
        case sourceText = "source_text"
        case resultText = "result_text"
        case updatedAt = "updated_at"
    }

    public init(
        id: String = UUID().uuidString,
        articleId: String,
        scopeType: String,
        rangeKey: String,
        kind: String,
        engineId: String,
        sourceText: String,
        resultText: String,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.articleId = articleId
        self.scopeType = scopeType
        self.rangeKey = rangeKey
        self.kind = kind
        self.engineId = engineId
        self.sourceText = sourceText
        self.resultText = resultText
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.articleId = (try? c.decode(String.self, forKey: .articleId)) ?? ""
        self.scopeType = try c.decode(String.self, forKey: .scopeType)
        self.rangeKey = try c.decode(String.self, forKey: .rangeKey)
        self.kind = try c.decode(String.self, forKey: .kind)
        self.engineId = try c.decode(String.self, forKey: .engineId)
        self.sourceText = (try? c.decode(String.self, forKey: .sourceText)) ?? ""
        self.resultText = try c.decode(String.self, forKey: .resultText)
        self.updatedAt = (try? c.decode(Int64.self, forKey: .updatedAt)) ?? 0
    }
}

public enum ArticleAudioSource: String, Codable, CaseIterable, Sendable {
    case none = ""
    case original = "original"
    case deepgramTTS = "deepgram_tts"
    case external = "external"

    public init(storedValue: String) {
        switch storedValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "original": self = .original
        case "deepgram_tts": self = .deepgramTTS
        case "external": self = .external
        default: self = .none
        }
    }

    public var badgeTitle: String {
        switch self {
        case .original: return "原声"
        case .deepgramTTS: return "拟真"
        case .external, .none: return "音轨"
        }
    }

    public var detailTitle: String {
        switch self {
        case .original: return "视频/音频原声"
        case .deepgramTTS: return "Deepgram 拟真音轨"
        case .external: return "外部音轨"
        case .none: return "未绑定"
        }
    }
}

public struct ReadArticle: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let externalId: String?
    public let title: String
    public let titleZh: String
    public let sourcePlatform: String
    public let sourceAuthor: String
    public let sourceUrl: String
    public let publishedAt: String
    public let submittedBy: String
    public let summary: String
    public let language: String
    public let cefrLevel: String
    public let tags: [String]
    public var durationSec: Int?
    public var audioUrl: String
    public var audioRevision: Int64?
    public var audioCacheKey: String {
        audioRevision.map { "\(id)_v\($0)" } ?? id
    }
    public var audioSource: String
    public var paragraphs: [ArticleParagraph]
    public var annotations: [ReadAnnotation]
    public let wordCount: Int
    public let sentenceCount: Int
    public var readProgress: Double
    public var lastParagraphIndex: Int
    public var isArchived: Bool
    public var isStarred: Bool
    public let createdAt: Int64
    public var updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case externalId = "external_id"
        case title
        case titleZh = "title_zh"
        case sourcePlatform = "source_platform"
        case sourceAuthor = "source_author"
        case sourceUrl = "source_url"
        case publishedAt = "published_at"
        case submittedBy = "submitted_by"
        case summary, language
        case cefrLevel = "cefr_level"
        case tags
        case durationSec = "duration_sec"
        case audioUrl = "audio_url"
        case audioRevision = "audio_revision"
        case audioSource = "audio_source"
        case paragraphs, annotations
        case wordCount = "word_count"
        case sentenceCount = "sentence_count"
        case readProgress = "read_progress"
        case lastParagraphIndex = "last_paragraph_index"
        case isArchived = "is_archived"
        case isStarred = "is_starred"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        externalId: String? = nil,
        title: String,
        titleZh: String = "",
        sourcePlatform: String,
        sourceAuthor: String,
        sourceUrl: String = "",
        publishedAt: String,
        submittedBy: String,
        summary: String = "",
        language: String = "en",
        cefrLevel: String = "",
        tags: [String] = [],
        durationSec: Int? = nil,
        audioUrl: String = "",
        audioSource: String = "",
        paragraphs: [ArticleParagraph] = [],
        annotations: [ReadAnnotation] = [],
        wordCount: Int = 0,
        sentenceCount: Int = 0,
        readProgress: Double = 0,
        lastParagraphIndex: Int = 0,
        isArchived: Bool = false,
        isStarred: Bool = false,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.externalId = externalId
        self.title = title
        self.titleZh = titleZh
        self.sourcePlatform = sourcePlatform
        self.sourceAuthor = sourceAuthor
        self.sourceUrl = sourceUrl
        self.publishedAt = publishedAt
        self.submittedBy = submittedBy
        self.summary = summary
        self.language = language
        self.cefrLevel = cefrLevel
        self.tags = tags
        self.durationSec = durationSec
        self.audioUrl = audioUrl
        self.audioSource = audioSource
        self.paragraphs = paragraphs
        self.annotations = annotations
        self.wordCount = wordCount
        self.sentenceCount = sentenceCount
        self.readProgress = readProgress
        self.lastParagraphIndex = lastParagraphIndex
        self.isArchived = isArchived
        self.isStarred = isStarred
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.externalId = try? c.decode(String.self, forKey: .externalId)
        self.title = try c.decode(String.self, forKey: .title)
        self.titleZh = (try? c.decode(String.self, forKey: .titleZh)) ?? ""
        self.sourcePlatform = (try? c.decode(String.self, forKey: .sourcePlatform)) ?? "manual"
        self.sourceAuthor = (try? c.decode(String.self, forKey: .sourceAuthor)) ?? "Unknown"
        self.sourceUrl = (try? c.decode(String.self, forKey: .sourceUrl)) ?? ""
        self.publishedAt = (try? c.decode(String.self, forKey: .publishedAt)) ?? ""
        self.submittedBy = (try? c.decode(String.self, forKey: .submittedBy)) ?? "manual"
        self.summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        self.language = (try? c.decode(String.self, forKey: .language)) ?? "en"
        self.cefrLevel = (try? c.decode(String.self, forKey: .cefrLevel)) ?? ""
        self.tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        self.durationSec = try? c.decode(Int.self, forKey: .durationSec)
        self.audioUrl = (try? c.decode(String.self, forKey: .audioUrl)) ?? ""
        self.audioRevision = try c.decodeIfPresent(Int64.self, forKey: .audioRevision)
        self.audioSource = (try? c.decode(String.self, forKey: .audioSource)) ?? ""
        self.paragraphs = (try? c.decode([ArticleParagraph].self, forKey: .paragraphs)) ?? []
        self.annotations = (try? c.decode([ReadAnnotation].self, forKey: .annotations)) ?? []
        self.wordCount = (try? c.decode(Int.self, forKey: .wordCount)) ?? 0
        self.sentenceCount = (try? c.decode(Int.self, forKey: .sentenceCount)) ?? 0
        self.readProgress = (try? c.decode(Double.self, forKey: .readProgress)) ?? 0
        self.lastParagraphIndex = (try? c.decode(Int.self, forKey: .lastParagraphIndex)) ?? 0
        self.isArchived = (try? c.decode(Bool.self, forKey: .isArchived)) ?? false
        self.isStarred = (try? c.decode(Bool.self, forKey: .isStarred)) ?? false
        self.createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        self.updatedAt = (try? c.decode(Int64.self, forKey: .updatedAt)) ?? 0
    }

    public var resolvedAudioSource: ArticleAudioSource {
        let explicit = ArticleAudioSource(storedValue: audioSource)
        if explicit != .none { return explicit }
        return audioUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .none : .external
    }

    public var hasRemoteAudioReference: Bool {
        !audioUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var hasSentenceTimestamps: Bool {
        paragraphs.contains { para in
            para.sentences.contains { sent in
                if let s = sent.startMs, let e = sent.endMs {
                    return e > s && s >= 0
                }
                return false
            }
        }
    }

    public var formattedDuration: String? {
        guard let sec = durationSec, sec > 0 else { return nil }
        let m = sec / 60
        let s = sec % 60
        return String(format: "%d:%02d", m, s)
    }

    public var hasBodyLoaded: Bool {
        !paragraphs.isEmpty
    }

    public func toStudySheetMarkdown(vocabMatches: [ArticleStudyVocabMatch]) -> String {
        Self.buildStudySheetMarkdown(article: self, vocabMatches: vocabMatches)
    }

    public func buildStudySheetMarkdown(vocabMatches: [ArticleStudyVocabMatch]) -> String {
        Self.buildStudySheetMarkdown(article: self, vocabMatches: vocabMatches)
    }

    /// Deterministic Markdown study digest builder for personal Markdown notes export.
    public static func buildStudySheetMarkdown(
        article: ReadArticle,
        vocabMatches: [ArticleStudyVocabMatch]
    ) -> String {
        var lines: [String] = []
        let cleanTitle = article.title.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("# \(cleanTitle.isEmpty ? "Untitled" : cleanTitle)")

        let cleanTitleZh = article.titleZh.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitleZh.isEmpty {
            lines.append("> \(cleanTitleZh)")
        }

        var metaParts: [String] = []
        let cleanPlatform = article.sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPlatform.isEmpty {
            metaParts.append(AppTheme.platformLabel(cleanPlatform))
        }
        if let author = AppTheme.displayAuthor(article.sourceAuthor) {
            metaParts.append(author)
        }
        let cleanDate = article.publishedAt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDate.isEmpty {
            metaParts.append(cleanDate)
        }
        let cleanCefr = article.cefrLevel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCefr.isEmpty {
            metaParts.append(cleanCefr)
        }
        if article.wordCount > 0 {
            metaParts.append("\(article.wordCount) 词")
        }
        if !metaParts.isEmpty {
            lines.append("")
            lines.append("- **来源**：\(metaParts.joined(separator: " · "))")
        }

        let cleanSummary = article.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSummary.isEmpty {
            lines.append("")
            lines.append("## 核心导读")
            lines.append(cleanSummary)
        }

        if !vocabMatches.isEmpty {
            lines.append("")
            lines.append("## 重点生词与表达 (\(vocabMatches.count))")
            for match in vocabMatches {
                var head = "- **\(match.item.term)**"
                let cleanPhonetic = match.item.phonetic.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanPhonetic.isEmpty {
                    head += " /\(cleanPhonetic)/"
                }
                if let pIdx = match.paragraphIndex {
                    head += String(format: " (P%02d)", pIdx + 1)
                }
                if match.isCrossArticleReencounter {
                    head += " · `跨篇重逢`"
                }
                let cleanMeaning = match.item.meaning
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "；")
                if !cleanMeaning.isEmpty {
                    head += " — \(cleanMeaning)"
                }
                lines.append(head)

                let cleanSentence = match.matchedSentence.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanSentence.isEmpty {
                    lines.append("  > \(cleanSentence)")
                }
            }
        }

        let aiNotes = article.annotations.filter {
            $0.kind == "ai_explain" && !$0.resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !aiNotes.isEmpty {
            lines.append("")
            lines.append("## AI 语境精讲摘录 (\(aiNotes.count))")
            for note in aiNotes {
                let targetLabel = note.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("### \(targetLabel.isEmpty ? note.rangeKey : targetLabel)")
                lines.append(note.resultText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        return lines.joined(separator: "\n")
    }
}

public enum VocabStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case new = "new"
    case learning = "learning"
    case mastered = "mastered"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .new: return "生词"
        case .learning: return "学习中"
        case .mastered: return "已掌握"
        }
    }
}

public struct VocabEncounter: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var articleId: String?
    public var articleTitle: String
    public var sourcePlatform: String
    public var sourceAuthor: String
    public var sentence: String
    public var paragraphIndex: Int?
    public var seenAt: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case articleId = "article_id"
        case articleTitle = "article_title"
        case sourcePlatform = "source_platform"
        case sourceAuthor = "source_author"
        case sentence
        case paragraphIndex = "paragraph_index"
        case seenAt = "seen_at"
    }

    public init(
        id: String? = nil,
        articleId: String? = nil,
        articleTitle: String = "",
        sourcePlatform: String = "",
        sourceAuthor: String = "",
        sentence: String,
        paragraphIndex: Int? = nil,
        seenAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        let cleanSentence = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        self.articleId = (articleId?.isEmpty == true) ? nil : articleId
        self.articleTitle = articleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourcePlatform = sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceAuthor = sourceAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sentence = cleanSentence
        self.paragraphIndex = paragraphIndex
        self.seenAt = seenAt
        if let id, !id.isEmpty {
            self.id = id
        } else {
            self.id = Self.makeDeterministicId(articleId: self.articleId, sentence: cleanSentence, paragraphIndex: paragraphIndex)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawAid = try? c.decode(String.self, forKey: .articleId)
        self.articleId = (rawAid?.isEmpty == true) ? nil : rawAid
        self.articleTitle = (try? c.decode(String.self, forKey: .articleTitle)) ?? ""
        self.sourcePlatform = (try? c.decode(String.self, forKey: .sourcePlatform)) ?? ""
        self.sourceAuthor = (try? c.decode(String.self, forKey: .sourceAuthor)) ?? ""
        self.sentence = ((try? c.decode(String.self, forKey: .sentence)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.paragraphIndex = try? c.decode(Int.self, forKey: .paragraphIndex)
        self.seenAt = (try? c.decode(Int64.self, forKey: .seenAt)) ?? 0
        let decodedId = (try? c.decode(String.self, forKey: .id)) ?? ""
        self.id = decodedId.isEmpty
            ? Self.makeDeterministicId(articleId: self.articleId, sentence: self.sentence, paragraphIndex: self.paragraphIndex)
            : decodedId
    }

    public static func makeDeterministicId(articleId: String?, sentence: String, paragraphIndex: Int?) -> String {
        let norm = "\(articleId ?? "none")|\(paragraphIndex ?? -1)|\(sentence.lowercased())"
        var hash: UInt64 = 0xcbf29ce484222325
        for b in norm.utf8 {
            hash ^= UInt64(b)
            hash &*= 0x100000001b3
        }
        return "enc_" + String(format: "%012llx", hash & 0xffff_ffff_ffff)
    }

    public func matchesSameContext(articleId otherArticleId: String?, sentence otherSentence: String) -> Bool {
        let cleanA = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanB = otherSentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanA.isEmpty, !cleanB.isEmpty else { return false }
        if cleanA.caseInsensitiveCompare(cleanB) != .orderedSame {
            return false
        }
        let aidA = (articleId?.isEmpty == true) ? nil : articleId
        let aidB = (otherArticleId?.isEmpty == true) ? nil : otherArticleId
        if let aidA, let aidB {
            return aidA == aidB
        }
        return true
    }
}

public struct VocabItem: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var term: String
    public var normalizedTerm: String
    public var itemType: String // word | phrase
    public var phonetic: String
    public var meaning: String
    public var aiNote: String
    public var status: VocabStatus
    public var contextSentence: String
    public var sourceArticleId: String?
    public var sourceTitle: String
    public var sourcePlatform: String
    public var sourceAuthor: String
    public var encounters: [VocabEncounter]
    public var reviewCount: Int
    public var fsrsState: FSRSState
    public var stability: Double
    public var difficulty: Double
    public var reps: Int
    public var lapses: Int
    public var dueAt: Int64
    public var lastReviewedAt: Int64?
    public var scheduledDays: Double
    public var createdAt: Int64
    public var updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, term
        case normalizedTerm = "normalized_term"
        case itemType = "item_type"
        case phonetic, meaning
        case aiNote = "ai_note"
        case status
        case contextSentence = "context_sentence"
        case sourceArticleId = "source_article_id"
        case sourceTitle = "source_title"
        case sourcePlatform = "source_platform"
        case sourceAuthor = "source_author"
        case encounters
        case reviewCount = "review_count"
        case fsrsState = "fsrs_state"
        case stability, difficulty, reps, lapses
        case dueAt = "due_at"
        case lastReviewedAt = "last_reviewed_at"
        case scheduledDays = "scheduled_days"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String = UUID().uuidString,
        term: String,
        itemType: String? = nil,
        phonetic: String = "",
        meaning: String = "",
        aiNote: String = "",
        status: VocabStatus = .new,
        contextSentence: String = "",
        sourceArticleId: String? = nil,
        sourceTitle: String = "",
        sourcePlatform: String = "",
        sourceAuthor: String = "",
        paragraphIndex: Int? = nil,
        encounters: [VocabEncounter]? = nil,
        reviewCount: Int = 0,
        fsrsState: FSRSState? = nil,
        stability: Double? = nil,
        difficulty: Double? = nil,
        reps: Int? = nil,
        lapses: Int = 0,
        dueAt: Int64? = nil,
        lastReviewedAt: Int64? = nil,
        scheduledDays: Double? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = cleaned.lowercased().replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        self.id = id
        self.term = cleaned
        self.normalizedTerm = norm
        self.itemType = itemType ?? (norm.contains(" ") ? "phrase" : "word")
        self.phonetic = phonetic
        self.meaning = meaning
        self.aiNote = aiNote
        self.contextSentence = contextSentence.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceArticleId = (sourceArticleId?.isEmpty == true) ? nil : sourceArticleId
        self.sourceTitle = sourceTitle
        self.sourcePlatform = sourcePlatform
        self.sourceAuthor = sourceAuthor
        self.reviewCount = reviewCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt

        var builtEncounters: [VocabEncounter] = []
        if let encounters, !encounters.isEmpty {
            builtEncounters = Self.deduplicateEncounters(encounters)
        } else if !self.contextSentence.isEmpty || self.sourceArticleId != nil || !sourceTitle.isEmpty {
            builtEncounters = [
                VocabEncounter(
                    articleId: self.sourceArticleId,
                    articleTitle: sourceTitle,
                    sourcePlatform: sourcePlatform,
                    sourceAuthor: sourceAuthor,
                    sentence: self.contextSentence,
                    paragraphIndex: paragraphIndex,
                    seenAt: createdAt > 0 ? createdAt : updatedAt
                ),
            ]
        }
        self.encounters = builtEncounters
        if self.contextSentence.isEmpty, let first = builtEncounters.first {
            self.contextSentence = first.sentence
            if self.sourceArticleId == nil { self.sourceArticleId = first.articleId }
            if self.sourceTitle.isEmpty { self.sourceTitle = first.articleTitle }
            if self.sourcePlatform.isEmpty { self.sourcePlatform = first.sourcePlatform }
            if self.sourceAuthor.isEmpty { self.sourceAuthor = first.sourceAuthor }
        }

        let migrated = FSRSEngine.migratedParameters(
            legacyStatus: status,
            reviewCount: reviewCount,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
        let hasExplicitFSRS = fsrsState != nil || stability != nil || reps != nil || dueAt != nil
        if hasExplicitFSRS {
            let st = fsrsState ?? migrated.state
            let stab = stability ?? migrated.stability
            let diff = difficulty ?? migrated.difficulty
            let rp = reps ?? migrated.reps
            let sched = scheduledDays ?? migrated.scheduledDays
            self.fsrsState = st
            self.stability = stab
            self.difficulty = diff
            self.reps = rp
            self.lapses = max(0, lapses)
            self.dueAt = dueAt ?? migrated.dueAt
            self.lastReviewedAt = lastReviewedAt ?? migrated.lastReviewedAt
            self.scheduledDays = sched
            self.status = FSRSEngine.deriveVocabStatus(state: st, stability: stab, scheduledDays: sched)
        } else {
            self.fsrsState = migrated.state
            self.stability = migrated.stability
            self.difficulty = migrated.difficulty
            self.reps = migrated.reps
            self.lapses = migrated.lapses
            self.dueAt = migrated.dueAt
            self.lastReviewedAt = migrated.lastReviewedAt
            self.scheduledDays = migrated.scheduledDays
            self.status = status
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        let decodedTerm = try c.decode(String.self, forKey: .term)
        let norm = (try? c.decode(String.self, forKey: .normalizedTerm)) ?? decodedTerm.lowercased()
        let decodedType = (try? c.decode(String.self, forKey: .itemType)) ?? (norm.contains(" ") ? "phrase" : "word")
        let decodedPhonetic = (try? c.decode(String.self, forKey: .phonetic)) ?? ""
        let decodedMeaning = (try? c.decode(String.self, forKey: .meaning)) ?? ""
        let decodedNote = (try? c.decode(String.self, forKey: .aiNote)) ?? ""
        let legacyStatus = (try? c.decode(VocabStatus.self, forKey: .status)) ?? .new
        let decodedContext = ((try? c.decode(String.self, forKey: .contextSentence)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAid = try? c.decode(String.self, forKey: .sourceArticleId)
        let decodedAid = (rawAid?.isEmpty == true) ? nil : rawAid
        let decodedTitle = (try? c.decode(String.self, forKey: .sourceTitle)) ?? ""
        let decodedPlatform = (try? c.decode(String.self, forKey: .sourcePlatform)) ?? ""
        let decodedAuthor = (try? c.decode(String.self, forKey: .sourceAuthor)) ?? ""
        let decodedReviews = (try? c.decode(Int.self, forKey: .reviewCount)) ?? 0
        let decodedCreated = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        let decodedUpdated = (try? c.decode(Int64.self, forKey: .updatedAt)) ?? 0

        self.id = decodedId
        self.term = decodedTerm
        self.normalizedTerm = norm
        self.itemType = decodedType
        self.phonetic = decodedPhonetic
        self.meaning = decodedMeaning
        self.aiNote = decodedNote
        self.contextSentence = decodedContext
        self.sourceArticleId = decodedAid
        self.sourceTitle = decodedTitle
        self.sourcePlatform = decodedPlatform
        self.sourceAuthor = decodedAuthor
        self.reviewCount = decodedReviews
        self.createdAt = decodedCreated
        self.updatedAt = decodedUpdated

        let rawEncounters = (try? c.decode([VocabEncounter].self, forKey: .encounters)) ?? []
        var mergedEncounters = Self.deduplicateEncounters(rawEncounters.filter { !$0.sentence.isEmpty || !$0.articleTitle.isEmpty })
        if mergedEncounters.isEmpty && (!decodedContext.isEmpty || decodedAid != nil || !decodedTitle.isEmpty) {
            mergedEncounters = [
                VocabEncounter(
                    articleId: decodedAid,
                    articleTitle: decodedTitle,
                    sourcePlatform: decodedPlatform,
                    sourceAuthor: decodedAuthor,
                    sentence: decodedContext,
                    paragraphIndex: nil,
                    seenAt: decodedCreated > 0 ? decodedCreated : decodedUpdated
                ),
            ]
        }
        self.encounters = mergedEncounters
        if self.contextSentence.isEmpty, let first = mergedEncounters.first {
            self.contextSentence = first.sentence
            if self.sourceArticleId == nil { self.sourceArticleId = first.articleId }
            if self.sourceTitle.isEmpty { self.sourceTitle = first.articleTitle }
            if self.sourcePlatform.isEmpty { self.sourcePlatform = first.sourcePlatform }
            if self.sourceAuthor.isEmpty { self.sourceAuthor = first.sourceAuthor }
        }

        let decodedFSRSState = try? c.decode(FSRSState.self, forKey: .fsrsState)
        let decodedStability = (try? c.decode(Double.self, forKey: .stability)) ?? 0.0
        let decodedDifficulty = (try? c.decode(Double.self, forKey: .difficulty)) ?? 0.0
        let decodedReps = (try? c.decode(Int.self, forKey: .reps)) ?? 0
        let decodedLapses = (try? c.decode(Int.self, forKey: .lapses)) ?? 0
        let decodedDueAt = (try? c.decode(Int64.self, forKey: .dueAt)) ?? 0
        let decodedLastRev = try? c.decode(Int64.self, forKey: .lastReviewedAt)
        let decodedSchedDays = (try? c.decode(Double.self, forKey: .scheduledDays)) ?? 0.0

        let needsLegacyMigration = (decodedReps == 0 && decodedStability <= 0) && (legacyStatus != .new || decodedReviews > 0 || decodedFSRSState == nil)
        if needsLegacyMigration {
            let mig = FSRSEngine.migratedParameters(
                legacyStatus: legacyStatus,
                reviewCount: decodedReviews,
                createdAt: decodedCreated,
                updatedAt: decodedUpdated
            )
            self.fsrsState = mig.state
            self.stability = mig.stability
            self.difficulty = mig.difficulty
            self.reps = mig.reps
            self.lapses = mig.lapses
            self.dueAt = mig.dueAt
            self.lastReviewedAt = mig.lastReviewedAt
            self.scheduledDays = mig.scheduledDays
            self.status = legacyStatus
        } else {
            let st = decodedFSRSState ?? .new
            self.fsrsState = st
            self.stability = decodedStability
            self.difficulty = decodedDifficulty
            self.reps = decodedReps
            self.lapses = max(0, decodedLapses)
            self.dueAt = decodedDueAt > 0 ? decodedDueAt : (decodedCreated > 0 ? decodedCreated : decodedUpdated)
            self.lastReviewedAt = decodedLastRev
            self.scheduledDays = decodedSchedDays
            self.status = FSRSEngine.deriveVocabStatus(state: st, stability: decodedStability, scheduledDays: decodedSchedDays)
        }
    }

    public static func deduplicateEncounters(_ list: [VocabEncounter], maxCount: Int = 30) -> [VocabEncounter] {
        var result: [VocabEncounter] = []
        for enc in list {
            if let existingIdx = result.firstIndex(where: { $0.matchesSameContext(articleId: enc.articleId, sentence: enc.sentence) }) {
                if result[existingIdx].paragraphIndex == nil, let pIdx = enc.paragraphIndex {
                    result[existingIdx].paragraphIndex = pIdx
                }
                if result[existingIdx].articleId == nil, let aid = enc.articleId {
                    result[existingIdx].articleId = aid
                }
                if result[existingIdx].articleTitle.isEmpty && !enc.articleTitle.isEmpty {
                    result[existingIdx].articleTitle = enc.articleTitle
                }
                if result[existingIdx].sourcePlatform.isEmpty && !enc.sourcePlatform.isEmpty {
                    result[existingIdx].sourcePlatform = enc.sourcePlatform
                }
                if result[existingIdx].sourceAuthor.isEmpty && !enc.sourceAuthor.isEmpty {
                    result[existingIdx].sourceAuthor = enc.sourceAuthor
                }
            } else if !enc.sentence.isEmpty || !enc.articleTitle.isEmpty {
                result.append(enc)
            }
        }
        if result.count > maxCount {
            return Array(result.suffix(maxCount))
        }
        return result
    }

    public func containsEncounter(articleId: String?, sentence: String) -> Bool {
        let clean = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return encounters.contains { $0.matchesSameContext(articleId: articleId, sentence: clean) }
    }

    /// Appends or enriches a cross-article encounter. Returns `true` if a distinct new sentence was added.
    @discardableResult
    public mutating func addOrMergeEncounter(_ encounter: VocabEncounter) -> Bool {
        let beforeCount = encounters.count
        var combined = encounters
        combined.append(encounter)
        encounters = Self.deduplicateEncounters(combined)
        if contextSentence.isEmpty && !encounter.sentence.isEmpty {
            contextSentence = encounter.sentence
            if sourceArticleId == nil { sourceArticleId = encounter.articleId }
            if sourceTitle.isEmpty { sourceTitle = encounter.articleTitle }
            if sourcePlatform.isEmpty { sourcePlatform = encounter.sourcePlatform }
            if sourceAuthor.isEmpty { sourceAuthor = encounter.sourceAuthor }
        }
        return encounters.count > beforeCount
    }

    /// Format into the user's personal knowledge-base `notes/english-learning` 5-section Markdown style.
    public func toKnowledgeBaseMarkdown() -> String {
        var lines: [String] = []
        lines.append("## \(term)")
        if !phonetic.isEmpty {
            lines.append("- **Phonetic**: /\(phonetic)/")
        }
        let nonEmptyEncounters = encounters.filter { !$0.sentence.isEmpty }
        if nonEmptyEncounters.count > 1 {
            lines.append("- **Contexts / 跨文章原句 (\(nonEmptyEncounters.count))**:")
            for enc in nonEmptyEncounters {
                let src = [
                    enc.sourcePlatform.isEmpty ? nil : AppTheme.platformLabel(enc.sourcePlatform),
                    AppTheme.displayAuthor(enc.sourceAuthor),
                    enc.articleTitle.isEmpty ? nil : enc.articleTitle,
                ]
                .compactMap { $0 }
                .joined(separator: " · ")
                lines.append("  - \(enc.sentence)" + (src.isEmpty ? "" : "（来源：\(src)）"))
            }
        } else if let single = nonEmptyEncounters.first {
            let src = [
                single.sourcePlatform.isEmpty ? nil : AppTheme.platformLabel(single.sourcePlatform),
                AppTheme.displayAuthor(single.sourceAuthor),
                single.articleTitle.isEmpty ? nil : single.articleTitle,
            ]
            .compactMap { $0 }
            .joined(separator: " · ")
            lines.append("- **Original / 原句**: \(single.sentence)" + (src.isEmpty ? "" : "（来源：\(src)）"))
        } else if !contextSentence.isEmpty {
            let src = [
                sourcePlatform.isEmpty ? nil : AppTheme.platformLabel(sourcePlatform),
                AppTheme.displayAuthor(sourceAuthor),
                sourceTitle.isEmpty ? nil : sourceTitle,
            ]
            .compactMap { $0 }
            .joined(separator: " · ")
            lines.append("- **Original / 原句**: \(contextSentence)" + (src.isEmpty ? "" : "（来源：\(src)）"))
        }
        if !meaning.isEmpty {
            lines.append("- **Meaning / 自然理解**: \(meaning.replacingOccurrences(of: "\n", with: "；"))")
        }
        if !aiNote.isEmpty {
            lines.append("")
            lines.append("### Key Points & Takeaway / AI 精讲")
            lines.append(aiNote)
        }
        return lines.joined(separator: "\n")
    }
}

public struct ArticleStudyVocabMatch: Equatable, Identifiable, Sendable {
    public var id: String { item.id }
    public let item: VocabItem
    public let paragraphIndex: Int?
    public let matchedSentence: String
    public let isCrossArticleReencounter: Bool

    public init(
        item: VocabItem,
        paragraphIndex: Int?,
        matchedSentence: String,
        isCrossArticleReencounter: Bool
    ) {
        self.item = item
        self.paragraphIndex = paragraphIndex
        self.matchedSentence = matchedSentence
        self.isCrossArticleReencounter = isCrossArticleReencounter
    }
}

public enum LookupScope: String, CaseIterable, Identifiable, Sendable {
    case word = "word"
    case phrase = "phrase"
    case sentence = "sentence"
    case paragraph = "paragraph"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .word: return "单词"
        case .phrase: return "短语"
        case .sentence: return "整句"
        case .paragraph: return "整段"
        }
    }
}

public struct WordToken: Hashable, Sendable {
    public let index: Int
    public let text: String
    public let nsRange: NSRange // relative to sentence.text (UTF-16)
}

public struct DetectedPhraseSpan: Hashable, Sendable {
    public let text: String
    public let nsRange: NSRange // relative to sentence.text (UTF-16)
    public let zh: String
    public let note: String
    public let isFromAI: Bool
}

/// Complete four-level lookup target produced when tapping anywhere inside a paragraph.
public struct LookupSelection: Equatable, Sendable {
    public let paragraphIndex: Int
    public let sentenceIndex: Int
    public let paragraph: ArticleParagraph
    public let sentence: ArticleSentence
    public var activeScope: LookupScope
    public var wordTokens: [WordToken]
    public var originalTappedTokenIndex: Int
    public var selectedStartTokenIndex: Int
    public var selectedEndTokenIndex: Int
    public var matchedPhrase: DetectedPhraseSpan?
    /// Global window-space bounding rect of the tapped word/phrase/paragraph so the floating
    /// popover anchors directly beside the tapped text without ever shifting scroll position.
    public var anchorRect: CGRect

    public init(
        paragraphIndex: Int,
        sentenceIndex: Int,
        paragraph: ArticleParagraph,
        sentence: ArticleSentence,
        activeScope: LookupScope,
        wordTokens: [WordToken],
        selectedStartTokenIndex: Int,
        selectedEndTokenIndex: Int,
        matchedPhrase: DetectedPhraseSpan?,
        anchorRect: CGRect = .zero
    ) {
        self.paragraphIndex = paragraphIndex
        self.sentenceIndex = sentenceIndex
        self.paragraph = paragraph
        self.sentence = sentence
        self.activeScope = activeScope
        self.wordTokens = wordTokens
        self.originalTappedTokenIndex = selectedStartTokenIndex
        self.selectedStartTokenIndex = selectedStartTokenIndex
        self.selectedEndTokenIndex = selectedEndTokenIndex
        self.matchedPhrase = matchedPhrase
        self.anchorRect = anchorRect
        if activeScope == .phrase && self.selectedStartTokenIndex == self.selectedEndTokenIndex {
            syncSingleTokenPhraseSpanIfPossible()
        }
    }

    public var matchedPhraseTokenSpan: ClosedRange<Int>? {
        guard let ph = matchedPhrase, !wordTokens.isEmpty else { return nil }
        var firstHit: Int? = nil
        var lastHit: Int? = nil
        for (idx, tok) in wordTokens.enumerated() where NSIntersectionRange(tok.nsRange, ph.nsRange).length > 0 {
            if firstHit == nil { firstHit = idx }
            lastHit = idx
        }
        guard let lo = firstHit, let hi = lastHit, hi >= lo else { return nil }
        return lo...hi
    }

    private mutating func syncSingleTokenPhraseSpanIfPossible() {
        guard selectedStartTokenIndex == selectedEndTokenIndex, !wordTokens.isEmpty else { return }
        if let span = matchedPhraseTokenSpan, span.upperBound > span.lowerBound {
            selectedStartTokenIndex = span.lowerBound
            selectedEndTokenIndex = span.upperBound
        } else if selectedEndTokenIndex + 1 < wordTokens.count {
            selectedEndTokenIndex += 1
        } else if selectedStartTokenIndex > 0 {
            selectedStartTokenIndex -= 1
        }
    }

    public mutating func activateScope(_ nextScope: LookupScope) {
        let scopeChanged = (activeScope != nextScope)
        activeScope = nextScope
        if nextScope == .phrase && selectedStartTokenIndex == selectedEndTokenIndex {
            syncSingleTokenPhraseSpanIfPossible()
        }
        if scopeChanged {
            anchorRect = .zero
        }
    }

    public var selectedWordText: String {
        guard selectedStartTokenIndex >= 0, selectedStartTokenIndex < wordTokens.count else {
            return ""
        }
        return wordTokens[selectedStartTokenIndex].text
    }

    public var selectedPhraseText: String {
        if selectedEndTokenIndex > selectedStartTokenIndex,
           selectedStartTokenIndex >= 0,
           selectedEndTokenIndex < wordTokens.count {
            let startLoc = wordTokens[selectedStartTokenIndex].nsRange.location
            let endRange = wordTokens[selectedEndTokenIndex].nsRange
            let fullRange = NSRange(location: startLoc, length: (endRange.location + endRange.length) - startLoc)
            let ns = sentence.text as NSString
            if fullRange.location >= 0, fullRange.location + fullRange.length <= ns.length {
                return ns.substring(with: fullRange)
            }
        }
        if let ph = matchedPhrase {
            return ph.text
        }
        return selectedWordText
    }

    public var activeText: String {
        switch activeScope {
        case .word: return selectedWordText
        case .phrase: return selectedPhraseText
        case .sentence: return sentence.text
        case .paragraph: return paragraph.fullText
        }
    }

    public var contextText: String {
        switch activeScope {
        case .word, .phrase:
            return sentence.text
        case .sentence:
            return paragraph.fullText
        case .paragraph:
            return paragraph.fullText
        }
    }

    public var prebuiltZh: String {
        switch activeScope {
        case .word: return ""
        case .phrase:
            if let ph = matchedPhrase,
               ph.text.lowercased() == selectedPhraseText.lowercased() {
                return ph.zh
            }
            return ""
        case .sentence: return sentence.zh
        case .paragraph: return paragraph.combinedZh
        }
    }

    public var rangeKey: String {
        switch activeScope {
        case .word:
            return "p\(paragraphIndex)_s\(sentenceIndex)_w\(selectedStartTokenIndex):\(selectedWordText.lowercased())"
        case .phrase:
            let slug = selectedPhraseText.lowercased().replacingOccurrences(of: " ", with: "_")
            return "p\(paragraphIndex)_s\(sentenceIndex)_ph:\(slug)"
        case .sentence:
            return "p\(paragraphIndex)_s\(sentenceIndex)"
        case .paragraph:
            return "p\(paragraphIndex)"
        }
    }

    public var canExpandLeft: Bool {
        selectedStartTokenIndex > 0
    }

    public var canExpandRight: Bool {
        selectedEndTokenIndex + 1 < wordTokens.count
    }

    public var isExpandedPhrase: Bool {
        selectedEndTokenIndex > selectedStartTokenIndex
    }

    public mutating func expandLeft() {
        if activeScope == .phrase,
           selectedStartTokenIndex == selectedEndTokenIndex,
           let span = matchedPhraseTokenSpan {
            selectedStartTokenIndex = span.lowerBound
            selectedEndTokenIndex = span.upperBound
        }
        guard canExpandLeft else { return }
        selectedStartTokenIndex -= 1
        activeScope = .phrase
        anchorRect = .zero
    }

    public mutating func expandRight() {
        if activeScope == .phrase,
           selectedStartTokenIndex == selectedEndTokenIndex,
           let span = matchedPhraseTokenSpan {
            selectedStartTokenIndex = span.lowerBound
            selectedEndTokenIndex = span.upperBound
        }
        guard canExpandRight else { return }
        selectedEndTokenIndex += 1
        activeScope = .phrase
        anchorRect = .zero
    }

    public mutating func shrinkSelection() {
        guard isExpandedPhrase else { return }
        if selectedEndTokenIndex > originalTappedTokenIndex {
            selectedEndTokenIndex -= 1
        } else if selectedStartTokenIndex < originalTappedTokenIndex {
            selectedStartTokenIndex += 1
        } else {
            selectedEndTokenIndex -= 1
        }
        if selectedStartTokenIndex == selectedEndTokenIndex {
            activeScope = .word
        }
        anchorRect = .zero
    }

    public mutating func resetToTappedWord() {
        selectedStartTokenIndex = originalTappedTokenIndex
        selectedEndTokenIndex = originalTappedTokenIndex
        activeScope = .word
        anchorRect = .zero
    }
}
