import Foundation

public struct ASRTimedWord: Codable, Equatable, Sendable {
    public let word: String
    public let startSec: Double
    public let endSec: Double

    public init(word: String, startSec: Double, endSec: Double) {
        self.word = word
        let safeStart = startSec.isFinite ? max(0, startSec) : 0
        let safeEnd = endSec.isFinite ? max(safeStart, endSec) : safeStart
        self.startSec = safeStart
        self.endSec = safeEnd
    }

    public var startMs: Int {
        Int((startSec * 1000.0).rounded())
    }

    public var endMs: Int {
        max(startMs, Int((endSec * 1000.0).rounded()))
    }
}

public enum ASRParseError: Error, Equatable, Sendable {
    case invalidJSON
    case emptyTranscript
}

/// Pure JSON decoders for Groq `whisper-large-v3-turbo` (`verbose_json`) and Deepgram `nova-3` (`/v1/listen`).
public enum ASRResponseParser {
    public static func parseGroqVerboseJSON(_ data: Data) throws -> (words: [ASRTimedWord], durationSec: Double?) {
        struct GroqWord: Decodable {
            let word: String?
            let start: Double?
            let end: Double?
        }
        struct GroqSegment: Decodable {
            let text: String?
            let start: Double?
            let end: Double?
        }
        struct GroqEnvelope: Decodable {
            let duration: Double?
            let words: [GroqWord]?
            let segments: [GroqSegment]?
        }
        guard let decoded = try? JSONDecoder().decode(GroqEnvelope.self, from: data) else {
            throw ASRParseError.invalidJSON
        }
        var out: [ASRTimedWord] = []
        if let rawWords = decoded.words, !rawWords.isEmpty {
            out.reserveCapacity(rawWords.count)
            for item in rawWords {
                let text = (item.word ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, let st = item.start, let en = item.end else { continue }
                out.append(ASRTimedWord(word: text, startSec: st, endSec: max(st, en)))
            }
        } else if let segs = decoded.segments, !segs.isEmpty {
            // Graceful segment-level word interpolation if `words` array was omitted on short clips
            for seg in segs {
                let raw = (seg.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty, let st = seg.start, let en = seg.end else { continue }
                let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
                guard !parts.isEmpty else { continue }
                let span = max(0.02, en - st)
                let totalChars = Double(max(1, parts.reduce(0) { $0 + $1.count }))
                var cursor = st
                for part in parts {
                    let share = span * (Double(max(1, part.count)) / totalChars)
                    let next = min(en, cursor + share)
                    out.append(ASRTimedWord(word: part, startSec: cursor, endSec: next))
                    cursor = next
                }
            }
        }
        let dur = decoded.duration ?? out.last?.endSec
        return (out, dur)
    }

    public static func parseDeepgramListenJSON(_ data: Data) throws -> (words: [ASRTimedWord], durationSec: Double?) {
        struct DGWord: Decodable {
            let word: String?
            let punctuatedWord: String?
            let start: Double?
            let end: Double?

            enum CodingKeys: String, CodingKey {
                case word
                case punctuatedWord = "punctuated_word"
                case start
                case end
            }
        }
        struct DGAlternative: Decodable {
            let words: [DGWord]?
        }
        struct DGChannel: Decodable {
            let alternatives: [DGAlternative]?
        }
        struct DGResults: Decodable {
            let channels: [DGChannel]?
        }
        struct DGMetadata: Decodable {
            let duration: Double?
        }
        struct DGEnvelope: Decodable {
            let metadata: DGMetadata?
            let results: DGResults?
        }
        guard let decoded = try? JSONDecoder().decode(DGEnvelope.self, from: data) else {
            throw ASRParseError.invalidJSON
        }
        let rawWords = decoded.results?.channels?.first?.alternatives?.first?.words ?? []
        var out: [ASRTimedWord] = []
        out.reserveCapacity(rawWords.count)
        for item in rawWords {
            let rawText = (item.punctuatedWord ?? item.word ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty, let st = item.start, let en = item.end else { continue }
            out.append(ASRTimedWord(word: rawText, startSec: st, endSec: max(st, en)))
        }
        let dur = decoded.metadata?.duration ?? out.last?.endSec
        return (out, dur)
    }
}

// MARK: - Deepgram Aura-2 Natural Sentence/Paragraph Chunker (<= 1,800 chars, strictly < 2,000 limit)

public struct TTSChunk: Equatable, Sendable {
    public let index: Int
    public let text: String
    public let sentenceIds: [String]

    public var charCount: Int { text.count }

    public init(index: Int, text: String, sentenceIds: [String]) {
        self.index = index
        self.text = text
        self.sentenceIds = sentenceIds
    }
}

public enum TTSChunkPlanner {
    public static let defaultMaxChars = 1800
    public static let deepgramHardLimit = 2000

    /// Splits structured article paragraphs into natural-prosody text chunks where every chunk is
    /// guaranteed `<= clampedLimit` characters (default 1,800, strictly under Deepgram `/v1/speak` 2,000-char limit).
    public static func planChunks(
        paragraphs: [ArticleParagraph],
        maxChars: Int = TTSChunkPlanner.defaultMaxChars
    ) -> [TTSChunk] {
        let limit = max(120, min(deepgramHardLimit - 50, maxChars))
        var chunks: [TTSChunk] = []

        var currentText = ""
        var currentSentenceIds: [String] = []

        func flushCurrent() {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                currentText = ""
                currentSentenceIds.removeAll(keepingCapacity: true)
                return
            }
            chunks.append(TTSChunk(
                index: chunks.count,
                text: trimmed,
                sentenceIds: currentSentenceIds
            ))
            currentText = ""
            currentSentenceIds.removeAll(keepingCapacity: true)
        }

        for para in paragraphs {
            let cleanSentences: [(id: String, text: String)] = para.sentences.compactMap { s in
                let t = s.text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : (s.id, t)
            }
            guard !cleanSentences.isEmpty else { continue }

            let wholeParaText = cleanSentences.map(\.text).joined(separator: " ")
            if wholeParaText.count <= limit {
                if currentText.isEmpty {
                    currentText = wholeParaText
                    currentSentenceIds = cleanSentences.map(\.id)
                } else if currentText.count + 2 + wholeParaText.count <= limit {
                    currentText += "\n\n" + wholeParaText
                    currentSentenceIds.append(contentsOf: cleanSentences.map(\.id))
                } else {
                    flushCurrent()
                    currentText = wholeParaText
                    currentSentenceIds = cleanSentences.map(\.id)
                }
                continue
            }

            // Paragraph itself exceeds limit: split along natural sentence boundaries (and safe sub-clauses if a single sentence is huge)
            for (sentPos, sent) in cleanSentences.enumerated() {
                let separator = currentText.isEmpty ? "" : (sentPos == 0 ? "\n\n" : " ")
                if sent.text.count <= limit {
                    if !currentText.isEmpty && currentText.count + separator.count + sent.text.count <= limit {
                        currentText += separator + sent.text
                        currentSentenceIds.append(sent.id)
                    } else {
                        flushCurrent()
                        currentText = sent.text
                        currentSentenceIds = [sent.id]
                    }
                } else {
                    // Extreme run-on sentence (> limit chars): split safely along clause punctuation / whitespace
                    flushCurrent()
                    let subPieces = splitOversizedSentence(sent.text, limit: limit)
                    for (subIdx, piece) in subPieces.enumerated() {
                        chunks.append(TTSChunk(
                            index: chunks.count,
                            text: piece,
                            sentenceIds: subIdx == 0 ? [sent.id] : []
                        ))
                    }
                }
            }
        }

        flushCurrent()
        return chunks
    }

    public static func splitOversizedSentence(_ raw: String, limit: Int) -> [String] {
        let safeLimit = max(80, limit)
        var remaining = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [String] = []

        let clauseDelimiters: Set<Character> = [",", ";", ":", "—", "–", ".", "!", "?"]

        while !remaining.isEmpty {
            if remaining.count <= safeLimit {
                result.append(remaining)
                break
            }
            let prefixEnd = remaining.index(remaining.startIndex, offsetBy: safeLimit)
            let window = remaining[..<prefixEnd]

            var splitIndex: String.Index? = nil
            // Prefer splitting right after clause punctuation in the second half of the window
            let halfOffset = safeLimit / 2
            let halfIndex = remaining.index(remaining.startIndex, offsetBy: halfOffset)
            for idx in window.indices.reversed() where idx >= halfIndex {
                if clauseDelimiters.contains(window[idx]) {
                    splitIndex = remaining.index(after: idx)
                    break
                }
            }
            // Next best: last whitespace in window
            if splitIndex == nil {
                for idx in window.indices.reversed() where window[idx].isWhitespace {
                    splitIndex = idx
                    break
                }
            }
            // Hard safety slice if an unbroken string has zero whitespace
            let cut = splitIndex ?? prefixEnd
            let piece = String(remaining[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                result.append(piece)
            }
            remaining = String(remaining[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
}

// MARK: - Deterministic Monotonic Forced Aligner (Pure Swift 6)

public struct AlignedSentenceTimestamp: Codable, Equatable, Sendable {
    public let sentenceId: String
    public let paragraphIndex: Int
    public let sentenceIndex: Int
    public let startMs: Int
    public let endMs: Int

    public init(sentenceId: String, paragraphIndex: Int, sentenceIndex: Int, startMs: Int, endMs: Int) {
        self.sentenceId = sentenceId
        self.paragraphIndex = paragraphIndex
        self.sentenceIndex = sentenceIndex
        self.startMs = startMs
        self.endMs = endMs
    }
}

public struct TranscriptAlignmentResult: Equatable, Sendable {
    public let paragraphs: [ArticleParagraph]
    public let timestamps: [AlignedSentenceTimestamp]
    public let matchedWords: Int
    public let totalArticleWords: Int
    public let matchedRatio: Double
    public let durationSec: Int

    public init(
        paragraphs: [ArticleParagraph],
        timestamps: [AlignedSentenceTimestamp],
        matchedWords: Int,
        totalArticleWords: Int,
        matchedRatio: Double,
        durationSec: Int
    ) {
        self.paragraphs = paragraphs
        self.timestamps = timestamps
        self.matchedWords = matchedWords
        self.totalArticleWords = totalArticleWords
        self.matchedRatio = matchedRatio
        self.durationSec = durationSec
    }
}

public enum TranscriptAligner {
    public static let defaultLeadPadMs = 60
    public static let defaultTailPadMs = 70
    public static let minSentenceSpanMs = 120

    private struct ArticleToken {
        let norm: String
        let sentenceOrdinal: Int
    }

    private struct ASRToken {
        let norm: String
        let startMs: Int
        let endMs: Int
    }

    private static let cardinalWordToDigits: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
        "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14",
        "fifteen": "15", "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19",
        "twenty": "20", "thirty": "30", "forty": "40", "fifty": "50",
        "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90", "hundred": "100",
    ]

    private static let specialContractions: [String: [String]] = [
        "won't": ["will", "not"],
        "can't": ["can", "not"],
        "cannot": ["can", "not"],
        "shan't": ["shall", "not"],
        "ain't": ["is", "not"],
        "i'm": ["i", "am"],
        "let's": ["let", "us"],
        "gonna": ["going", "to"],
        "wanna": ["want", "to"],
        "gotta": ["got", "to"],
        "kinda": ["kind", "of"],
        "sorta": ["sort", "of"],
    ]

    /// Normalizes a raw word or punctuation-attached token into canonical lowercase tokens,
    /// handling contractions (`don't` <-> `do not`), compounds (`high-agency` <-> `high agency`),
    /// percentages (`5%` <-> `five percent`), and possessives.
    public static func canonicalizeToken(_ raw: String) -> [String] {
        let normalizedQuotes = raw
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "—", with: " ")
            .replacingOccurrences(of: "–", with: " ")
            .lowercased()

        // Split on whitespace, hyphens, and slashes so hyphenated compounds align cleanly
        let roughParts = normalizedQuotes.components(separatedBy: CharacterSet(charactersIn: " \t\r\n-/"))
        var out: [String] = []

        for rough in roughParts {
            guard !rough.isEmpty else { continue }
            let hasTrailingPercent = rough.contains("%")
            let trimmed = rough.trimmingCharacters(in: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            if trimmed.isEmpty {
                if hasTrailingPercent { out.append("percent") }
                continue
            }

            if let exact = specialContractions[trimmed] {
                out.append(contentsOf: exact)
            } else if trimmed.hasSuffix("n't"), trimmed.count > 3 {
                let stem = String(trimmed.dropLast(3))
                if !stem.isEmpty { out.append(stem) }
                out.append("not")
            } else if trimmed.hasSuffix("'re"), trimmed.count > 3 {
                out.append(String(trimmed.dropLast(3)))
                out.append("are")
            } else if trimmed.hasSuffix("'ve"), trimmed.count > 3 {
                out.append(String(trimmed.dropLast(3)))
                out.append("have")
            } else if trimmed.hasSuffix("'ll"), trimmed.count > 3 {
                out.append(String(trimmed.dropLast(3)))
                out.append("will")
            } else if trimmed.hasSuffix("'d"), trimmed.count > 2 {
                out.append(String(trimmed.dropLast(2)))
                out.append("would")
            } else if trimmed.hasSuffix("'s"), trimmed.count > 2 {
                let stem = String(trimmed.dropLast(2))
                out.append(cardinalWordToDigits[stem] ?? stem)
            } else {
                let cleanAlphaNum = trimmed.replacingOccurrences(of: "'", with: "")
                if !cleanAlphaNum.isEmpty {
                    out.append(cardinalWordToDigits[cleanAlphaNum] ?? cleanAlphaNum)
                }
            }

            if hasTrailingPercent {
                out.append("percent")
            }
        }
        return out
    }

    /// Aligns ASR word-level timestamps against structured `ArticleParagraph` sentences using
    /// anchor-guided monotonic fuzzy Needleman-Wunsch alignment.
    public static func align(
        paragraphs: [ArticleParagraph],
        asrWords: [ASRTimedWord],
        audioDurationSec: Double? = nil,
        leadPadMs: Int = TranscriptAligner.defaultLeadPadMs,
        tailPadMs: Int = TranscriptAligner.defaultTailPadMs
    ) -> TranscriptAlignmentResult {
        struct FlatSentence {
            let paragraphPos: Int
            let sentencePos: Int
            let paragraphIndex: Int
            let sentence: ArticleSentence
            let tokenRange: Range<Int>
            let weight: Int
        }

        var articleTokens: [ArticleToken] = []
        var flatSentences: [FlatSentence] = []

        for (pPos, para) in paragraphs.enumerated() {
            for (sPos, sent) in para.sentences.enumerated() {
                let startTok = articleTokens.count
                let roughWords = sent.text.split(whereSeparator: \.isWhitespace).map(String.init)
                for rw in roughWords {
                    for norm in canonicalizeToken(rw) {
                        articleTokens.append(ArticleToken(norm: norm, sentenceOrdinal: flatSentences.count))
                    }
                }
                let endTok = articleTokens.count
                let weight = max(4, sent.text.trimmingCharacters(in: .whitespacesAndNewlines).count)
                flatSentences.append(FlatSentence(
                    paragraphPos: pPos,
                    sentencePos: sPos,
                    paragraphIndex: para.index,
                    sentence: sent,
                    tokenRange: startTok..<endTok,
                    weight: weight
                ))
            }
        }

        var asrTokens: [ASRToken] = []
        asrTokens.reserveCapacity(asrWords.count + 16)
        for w in asrWords {
            let norms = canonicalizeToken(w.word)
            guard !norms.isEmpty else { continue }
            let stMs = w.startMs
            let enMs = max(stMs + 10, w.endMs)
            if norms.count == 1 {
                asrTokens.append(ASRToken(norm: norms[0], startMs: stMs, endMs: enMs))
            } else {
                let totalChars = max(1, norms.reduce(0) { $0 + max(1, $1.count) })
                let span = max(norms.count, enMs - stMs)
                var cursor = stMs
                for (idx, part) in norms.enumerated() {
                    let next = (idx + 1 == norms.count)
                        ? enMs
                        : min(enMs, cursor + max(1, (span * max(1, part.count)) / totalChars))
                    asrTokens.append(ASRToken(norm: part, startMs: cursor, endMs: max(cursor, next)))
                    cursor = next
                }
            }
        }

        let inferredMaxMs = max(
            asrTokens.last?.endMs ?? 0,
            audioDurationSec.map { Int(($0 * 1000.0).rounded()) } ?? 0
        )
        let totalDurationMs = max(flatSentences.count * minSentenceSpanMs, inferredMaxMs, 500)
        let durationSec = max(1, Int((Double(totalDurationMs) / 1000.0).rounded()))

        guard !flatSentences.isEmpty else {
            return TranscriptAlignmentResult(
                paragraphs: paragraphs,
                timestamps: [],
                matchedWords: 0,
                totalArticleWords: 0,
                matchedRatio: 0.0,
                durationSec: durationSec
            )
        }

        // If ASR returned zero words (e.g. silent clip), distribute proportionally across totalDurationMs
        if asrTokens.isEmpty || articleTokens.isEmpty {
            let fallbackBounds = distributeProportionally(
                weights: flatSentences.map(\.weight),
                windowStartMs: 0,
                windowEndMs: totalDurationMs
            )
            return buildFinalResult(
                paragraphs: paragraphs,
                flatSentences: flatSentences.map { ($0.paragraphPos, $0.sentencePos, $0.paragraphIndex, $0.sentence) },
                bounds: fallbackBounds,
                matchedWords: 0,
                totalArticleWords: articleTokens.count,
                durationSec: durationSec
            )
        }

        // 1. Align articleTokens[0..<N] against asrTokens[0..<M] using Anchor LIS + Fuzzy Banded DP
        let matchedASRIndexByArticleToken = alignTokenSequences(
            articleNorms: articleTokens.map(\.norm),
            asrNorms: asrTokens.map(\.norm)
        )

        let matchedCount = matchedASRIndexByArticleToken.reduce(0) { $0 + ($1 != nil ? 1 : 0) }
        let matchedRatio = min(1.0, max(0.0, Double(matchedCount) / Double(max(1, articleTokens.count))))

        // 2. Derive raw sentence time bounds from matched tokens + extrapolate partial unmatched edges
        let sCount = flatSentences.count
        var rawBounds: [(startMs: Int, endMs: Int)?] = Array(repeating: nil, count: sCount)

        for sIdx in 0..<sCount {
            let range = flatSentences[sIdx].tokenRange
            guard !range.isEmpty else { continue }
            var firstHitTok: (artPos: Int, asrIdx: Int)? = nil
            var lastHitTok: (artPos: Int, asrIdx: Int)? = nil
            for tIdx in range {
                if let asrIdx = matchedASRIndexByArticleToken[tIdx] {
                    if firstHitTok == nil { firstHitTok = (tIdx, asrIdx) }
                    lastHitTok = (tIdx, asrIdx)
                }
            }
            guard let first = firstHitTok, let last = lastHitTok else { continue }

            var stMs = asrTokens[first.asrIdx].startMs
            var enMs = max(stMs + 40, asrTokens[last.asrIdx].endMs)

            // Extrapolate leading/trailing unmatched words within this sentence (~240ms per word, bounded by neighbor ASR tokens)
            let leadingUnmatched = first.artPos - range.lowerBound
            if leadingUnmatched > 0 {
                let floorMs = first.asrIdx > 0 ? asrTokens[first.asrIdx - 1].endMs : 0
                let estBack = leadingUnmatched * 240
                stMs = max(floorMs, stMs - estBack)
            }
            let trailingUnmatched = (range.upperBound - 1) - last.artPos
            if trailingUnmatched > 0 {
                let ceilMs = (last.asrIdx + 1 < asrTokens.count) ? asrTokens[last.asrIdx + 1].startMs : totalDurationMs
                let estFwd = trailingUnmatched * 240
                enMs = max(enMs, min(max(enMs, ceilMs), enMs + estFwd))
            }

            rawBounds[sIdx] = (startMs: max(0, stMs), endMs: min(totalDurationMs, max(stMs + 40, enMs)))
        }

        // 3. Interpolate any completely unmatched sentences cleanly inside neighbor gaps
        var filledBounds: [(startMs: Int, endMs: Int)] = Array(repeating: (0, 0), count: sCount)
        var i = 0
        while i < sCount {
            if let hit = rawBounds[i] {
                filledBounds[i] = hit
                i += 1
            } else {
                var j = i
                while j < sCount && rawBounds[j] == nil { j += 1 }
                let windowStart = i > 0 ? filledBounds[i - 1].endMs : 0
                let rawWindowEnd = j < sCount ? (rawBounds[j]?.startMs ?? totalDurationMs) : totalDurationMs
                let windowEnd = max(windowStart + (j - i) * 60, min(totalDurationMs, rawWindowEnd))
                let sliceWeights = (i..<j).map { flatSentences[$0].weight }
                let interpolated = distributeProportionally(
                    weights: sliceWeights,
                    windowStartMs: windowStart,
                    windowEndMs: windowEnd
                )
                for k in 0..<(j - i) {
                    filledBounds[i + k] = interpolated[k]
                }
                i = j
            }
        }

        // 4. Enforce strict monotonicity & apply gentle anti-clipping buffers without ever inverting or overflowing
        let finalizedBounds = applyBuffersAndEnforceMonotonicity(
            bounds: filledBounds,
            totalDurationMs: totalDurationMs,
            leadPadMs: max(0, leadPadMs),
            tailPadMs: max(0, tailPadMs)
        )

        return buildFinalResult(
            paragraphs: paragraphs,
            flatSentences: flatSentences.map { ($0.paragraphPos, $0.sentencePos, $0.paragraphIndex, $0.sentence) },
            bounds: finalizedBounds,
            matchedWords: matchedCount,
            totalArticleWords: articleTokens.count,
            matchedRatioOverride: matchedRatio,
            durationSec: durationSec
        )
    }

    /// Fallback aligner for Deepgram Aura-2 synthesized audio when Groq ASR is not configured:
    /// maps exact measured chunk `(startMs, endMs)` intervals onto each chunk's constituent sentences
    /// weighted by spoken length & clause pauses.
    public static func alignFromSynthesizedChunks(
        paragraphs: [ArticleParagraph],
        chunks: [TTSChunk],
        chunkTimingsMs: [(startMs: Int, endMs: Int)],
        totalDurationMs: Int
    ) -> TranscriptAlignmentResult {
        struct FlatMeta {
            let paragraphPos: Int
            let sentencePos: Int
            let paragraphIndex: Int
            let sentence: ArticleSentence
            let weight: Int
        }

        var flat: [FlatMeta] = []
        var ordinalById: [String: Int] = [:]
        var totalWords = 0

        for (pPos, para) in paragraphs.enumerated() {
            for (sPos, sent) in para.sentences.enumerated() {
                ordinalById[sent.id] = flat.count
                let words = sent.text.split(whereSeparator: \.isWhitespace).count
                totalWords += words
                let pauseBonus = sent.text.filter { ",;:—".contains($0) }.count * 12 + 18
                let weight = max(8, sent.text.count + pauseBonus)
                flat.append(FlatMeta(
                    paragraphPos: pPos,
                    sentencePos: sPos,
                    paragraphIndex: para.index,
                    sentence: sent,
                    weight: weight
                ))
            }
        }

        let safeTotalMs = max(flat.count * minSentenceSpanMs, totalDurationMs, chunkTimingsMs.last?.endMs ?? 500)
        let durationSec = max(1, Int((Double(safeTotalMs) / 1000.0).rounded()))
        guard !flat.isEmpty else {
            return TranscriptAlignmentResult(
                paragraphs: paragraphs,
                timestamps: [],
                matchedWords: 0,
                totalArticleWords: 0,
                matchedRatio: 1.0,
                durationSec: durationSec
            )
        }

        var assigned: [(startMs: Int, endMs: Int)?] = Array(repeating: nil, count: flat.count)
        let pairCount = min(chunks.count, chunkTimingsMs.count)

        var idx = 0
        while idx < pairCount {
            let sids = chunks[idx].sentenceIds
            var endChunkIdx = idx
            // Merge any continuation sub-chunks (empty sentenceIds from oversized single-sentence splits) into parent sentence span
            while endChunkIdx + 1 < pairCount && chunks[endChunkIdx + 1].sentenceIds.isEmpty {
                endChunkIdx += 1
            }
            let spanStart = chunkTimingsMs[idx].startMs
            let spanEnd = max(spanStart + 80, chunkTimingsMs[endChunkIdx].endMs)
            let ordinals = sids.compactMap { ordinalById[$0] }
            if !ordinals.isEmpty {
                let weights = ordinals.map { flat[$0].weight }
                let parts = distributeProportionally(weights: weights, windowStartMs: spanStart, windowEndMs: spanEnd)
                for (pos, ord) in ordinals.enumerated() {
                    assigned[ord] = parts[pos]
                }
            }
            idx = endChunkIdx + 1
        }

        // Interpolate only individual unassigned sentences inside neighbor chunk gaps while preserving all measured chunk bounds
        var rawBounds: [(startMs: Int, endMs: Int)] = Array(repeating: (0, 0), count: flat.count)
        var sIdx = 0
        while sIdx < flat.count {
            if let hit = assigned[sIdx] {
                rawBounds[sIdx] = hit
                sIdx += 1
            } else {
                var endNil = sIdx
                while endNil < flat.count && assigned[endNil] == nil {
                    endNil += 1
                }
                let windowStart = sIdx > 0 ? rawBounds[sIdx - 1].endMs : 0
                let rawWindowEnd = endNil < flat.count ? (assigned[endNil]?.startMs ?? safeTotalMs) : safeTotalMs
                let windowEnd = max(windowStart + (endNil - sIdx) * 60, min(safeTotalMs, rawWindowEnd))
                let sliceWeights = (sIdx..<endNil).map { flat[$0].weight }
                let interpolated = distributeProportionally(
                    weights: sliceWeights,
                    windowStartMs: windowStart,
                    windowEndMs: windowEnd
                )
                for k in 0..<(endNil - sIdx) {
                    rawBounds[sIdx + k] = interpolated[k]
                }
                sIdx = endNil
            }
        }

        let finalized = applyBuffersAndEnforceMonotonicity(
            bounds: rawBounds,
            totalDurationMs: safeTotalMs,
            leadPadMs: 0,
            tailPadMs: 0
        )

        return buildFinalResult(
            paragraphs: paragraphs,
            flatSentences: flat.map { ($0.paragraphPos, $0.sentencePos, $0.paragraphIndex, $0.sentence) },
            bounds: finalized,
            matchedWords: totalWords,
            totalArticleWords: totalWords,
            matchedRatioOverride: 1.0,
            durationSec: durationSec
        )
    }

    // MARK: - Anchor LIS + Fuzzy Banded Needleman-Wunsch

    private static func alignTokenSequences(articleNorms: [String], asrNorms: [String]) -> [Int?] {
        let n = articleNorms.count
        let m = asrNorms.count
        guard n > 0, m > 0 else { return Array(repeating: nil, count: n) }

        var result: [Int?] = Array(repeating: nil, count: n)
        let anchors = findMonotonicAnchors(articleNorms: articleNorms, asrNorms: asrNorms)

        var prevArt = 0
        var prevAsr = 0

        for anchor in anchors {
            if anchor.artIdx > prevArt && anchor.asrIdx > prevAsr {
                let subMatches = bandedFuzzyDP(
                    a: Array(articleNorms[prevArt..<anchor.artIdx]),
                    b: Array(asrNorms[prevAsr..<anchor.asrIdx])
                )
                for (localI, localJOpt) in subMatches.enumerated() {
                    if let localJ = localJOpt {
                        result[prevArt + localI] = prevAsr + localJ
                    }
                }
            }
            result[anchor.artIdx] = anchor.asrIdx
            prevArt = anchor.artIdx + 1
            prevAsr = anchor.asrIdx + 1
        }

        if prevArt < n && prevAsr < m {
            let tailMatches = bandedFuzzyDP(
                a: Array(articleNorms[prevArt..<n]),
                b: Array(asrNorms[prevAsr..<m])
            )
            for (localI, localJOpt) in tailMatches.enumerated() {
                if let localJ = localJOpt {
                    result[prevArt + localI] = prevAsr + localJ
                }
            }
        }

        return result
    }

    private static func findMonotonicAnchors(
        articleNorms: [String],
        asrNorms: [String]
    ) -> [(artIdx: Int, asrIdx: Int)] {
        let n = articleNorms.count
        let m = asrNorms.count
        guard n >= 12, m >= 12 else { return [] }

        // 1. Primary rare 2-gram anchors (occurring <= 2 times in each sequence)
        var artBigrams: [String: [Int]] = [:]
        var asrBigrams: [String: [Int]] = [:]
        for i in 0..<(n - 1) {
            let key = "\(articleNorms[i])|\(articleNorms[i + 1])"
            artBigrams[key, default: []].append(i)
        }
        for j in 0..<(m - 1) {
            let key = "\(asrNorms[j])|\(asrNorms[j + 1])"
            asrBigrams[key, default: []].append(j)
        }

        var pairs: [(artIdx: Int, asrIdx: Int)] = []
        for (key, aList) in artBigrams where aList.count <= 2 {
            guard let bList = asrBigrams[key], bList.count <= 2 else { continue }
            for ai in aList {
                // Sort descending by asrIdx for identical artIdx so strict LIS never picks two pairs with same artIdx
                for bj in bList.sorted(by: >) {
                    pairs.append((ai, bj))
                }
            }
        }

        let chain = extractStrictLIS(from: pairs)

        // Filter out overlapping adjacent bigram anchors (keep strictly monotone step >= 2)
        var bigramAnchors: [(artIdx: Int, asrIdx: Int)] = []
        for item in chain {
            if let prev = bigramAnchors.last {
                guard item.artIdx > prev.artIdx + 1, item.asrIdx > prev.asrIdx + 1 else { continue }
            }
            bigramAnchors.append(item)
        }

        // 2. Secondary unique single-word anchors (`count == 1 && length >= 5`) inside any bigram gap > 512 tokens
        var combinedAnchors: [(artIdx: Int, asrIdx: Int)] = []
        combinedAnchors.reserveCapacity(bigramAnchors.count + 16)

        var gapArtStart = 0
        var gapAsrStart = 0
        for anchor in bigramAnchors {
            let gapArtEnd = anchor.artIdx
            let gapAsrEnd = anchor.asrIdx
            if gapArtEnd > gapArtStart, gapAsrEnd > gapAsrStart,
               (gapArtEnd - gapArtStart > 512 || gapAsrEnd - gapAsrStart > 512) {
                let secondary = findUniqueSingleWordAnchorsInSlice(
                    articleNorms: articleNorms,
                    asrNorms: asrNorms,
                    artRange: gapArtStart..<gapArtEnd,
                    asrRange: gapAsrStart..<gapAsrEnd
                )
                combinedAnchors.append(contentsOf: secondary)
            }
            combinedAnchors.append(anchor)
            gapArtStart = anchor.artIdx + 2
            gapAsrStart = anchor.asrIdx + 2
        }

        if n > gapArtStart, m > gapAsrStart,
           (n - gapArtStart > 512 || m - gapAsrStart > 512) {
            let tailSecondary = findUniqueSingleWordAnchorsInSlice(
                articleNorms: articleNorms,
                asrNorms: asrNorms,
                artRange: gapArtStart..<n,
                asrRange: gapAsrStart..<m
            )
            combinedAnchors.append(contentsOf: tailSecondary)
        }

        return combinedAnchors
    }

    private static func findUniqueSingleWordAnchorsInSlice(
        articleNorms: [String],
        asrNorms: [String],
        artRange: Range<Int>,
        asrRange: Range<Int>
    ) -> [(artIdx: Int, asrIdx: Int)] {
        guard !artRange.isEmpty, !asrRange.isEmpty else { return [] }
        // `>= 0` stores unique index; `-1` marks repeated (>= 2 occurrences)
        var uniqueArtPos: [String: Int] = [:]
        for i in artRange {
            let tok = articleNorms[i]
            guard tok.count >= 5 else { continue }
            if uniqueArtPos[tok] == nil {
                uniqueArtPos[tok] = i
            } else {
                uniqueArtPos[tok] = -1
            }
        }
        var uniqueAsrPos: [String: Int] = [:]
        for j in asrRange {
            let tok = asrNorms[j]
            guard tok.count >= 5, let aIdx = uniqueArtPos[tok], aIdx >= 0 else { continue }
            if uniqueAsrPos[tok] == nil {
                uniqueAsrPos[tok] = j
            } else {
                uniqueAsrPos[tok] = -1
            }
        }

        var pairs: [(artIdx: Int, asrIdx: Int)] = []
        for (tok, bIdx) in uniqueAsrPos where bIdx >= 0 {
            if let aIdx = uniqueArtPos[tok], aIdx >= 0 {
                pairs.append((aIdx, bIdx))
            }
        }
        return extractStrictLIS(from: pairs)
    }

    private static func extractStrictLIS(
        from rawPairs: [(artIdx: Int, asrIdx: Int)]
    ) -> [(artIdx: Int, asrIdx: Int)] {
        guard !rawPairs.isEmpty else { return [] }
        let pairs = rawPairs.sorted { lhs, rhs in
            if lhs.artIdx != rhs.artIdx { return lhs.artIdx < rhs.artIdx }
            return lhs.asrIdx > rhs.asrIdx
        }

        // O(K log K) Strictly Increasing Subsequence on `asrIdx`
        var tails: [Int] = []
        var parent = Array(repeating: -1, count: pairs.count)

        for idx in 0..<pairs.count {
            let val = pairs[idx].asrIdx
            var lo = 0
            var hi = tails.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if pairs[tails[mid]].asrIdx < val {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            if lo > 0 {
                parent[idx] = tails[lo - 1]
            }
            if lo == tails.count {
                tails.append(idx)
            } else {
                tails[lo] = idx
            }
        }

        guard var cur = tails.last else { return [] }
        var chain: [(artIdx: Int, asrIdx: Int)] = []
        while cur >= 0 {
            chain.append(pairs[cur])
            cur = parent[cur]
        }
        chain.reverse()
        return chain
    }

    private static func bandedFuzzyDP(a: [String], b: [String]) -> [Int?] {
        let n = a.count
        let m = b.count
        guard n > 0, m > 0 else { return Array(repeating: nil, count: n) }

        let minStepBand = (m + max(1, n) - 1) / max(1, n) + 16
        let band = min(max(384, minStepBand), max(96, abs(m - n) / 4 + max(n, m) / 4))
        let negInf = Int32.min / 4
        let gapPenalty: Int32 = -2

        // Store per-row compact band range [jMin...jMax] and backpointers (0 = diag, 1 = up/skip A, 2 = left/skip B)
        var rowRanges: [ClosedRange<Int>] = []
        rowRanges.reserveCapacity(n + 1)
        var ptrRows: [[UInt8]] = []
        ptrRows.reserveCapacity(n + 1)

        let row0Max = min(m, band)
        rowRanges.append(0...row0Max)
        ptrRows.append([0] + Array(repeating: 2, count: row0Max))
        var prevScores: [Int32] = (0...row0Max).map { Int32($0) * gapPenalty }

        // Reusable edit-distance buffers to avoid per-cell heap allocations across O(N + M) banded cells
        var editPrev: [Int] = []
        var editCur: [Int] = []
        var bufX: [UInt8] = []
        var bufY: [UInt8] = []
        editPrev.reserveCapacity(32)
        editCur.reserveCapacity(32)
        bufX.reserveCapacity(32)
        bufY.reserveCapacity(32)

        for i in 1...n {
            let prevRange = rowRanges[i - 1]
            let center = Int((Int64(i) * Int64(m)) / Int64(max(1, n)))
            let jMin = min(prevRange.upperBound, max(0, center - band))
            let jMax = max(jMin, max(prevRange.lowerBound, min(m, center + band)))
            let width = jMax - jMin + 1
            var curScores = Array(repeating: negInf, count: width)
            var curPtrs = Array(repeating: UInt8(1), count: width)

            @inline(__always)
            func prevScore(at j: Int) -> Int32 {
                guard prevRange.contains(j) else { return negInf }
                return prevScores[j - prevRange.lowerBound]
            }

            let wordA = a[i - 1]
            for j in jMin...jMax {
                let offset = j - jMin
                if j == 0 {
                    curScores[offset] = prevScore(at: 0) + gapPenalty
                    curPtrs[offset] = 1
                    continue
                }

                // Option 1: skip A[i-1] (up)
                var best = prevScore(at: j) + gapPenalty
                var bestDir: UInt8 = 1

                // Option 2: skip B[j-1] (left)
                if offset > 0 {
                    let left = curScores[offset - 1] + gapPenalty
                    if left > best {
                        best = left
                        bestDir = 2
                    }
                }

                // Option 0: align A[i-1] with B[j-1] (diag)
                let diagBase = prevScore(at: j - 1)
                if diagBase > negInf / 2 {
                    let sim = tokenMatchScore(
                        wordA,
                        b[j - 1],
                        editPrev: &editPrev,
                        editCur: &editCur,
                        bufX: &bufX,
                        bufY: &bufY
                    )
                    let diag = diagBase + sim
                    if diag >= best {
                        best = diag
                        bestDir = 0
                    }
                }

                curScores[offset] = best
                curPtrs[offset] = bestDir
            }

            rowRanges.append(jMin...jMax)
            ptrRows.append(curPtrs)
            prevScores = curScores
        }

        // Backtrack from (n, m)
        var aligned = Array<Int?>(repeating: nil, count: n)
        var ci = n
        var cj = min(m, rowRanges[n].upperBound)

        while ci > 0 || cj > 0 {
            if ci == 0 { break }
            let r = rowRanges[ci]
            if !r.contains(cj) {
                if cj > r.upperBound {
                    cj -= 1
                } else {
                    ci -= 1
                }
                continue
            }
            let dir = ptrRows[ci][cj - r.lowerBound]
            if dir == 0 && cj > 0 {
                if tokenMatchScore(
                    a[ci - 1],
                    b[cj - 1],
                    editPrev: &editPrev,
                    editCur: &editCur,
                    bufX: &bufX,
                    bufY: &bufY
                ) > 0 {
                    aligned[ci - 1] = cj - 1
                }
                ci -= 1
                cj -= 1
            } else if dir == 1 {
                ci -= 1
            } else {
                cj -= 1
            }
        }

        return aligned
    }

    private static func tokenMatchScore(
        _ x: String,
        _ y: String,
        editPrev: inout [Int],
        editCur: inout [Int],
        bufX: inout [UInt8],
        bufY: inout [UInt8]
    ) -> Int32 {
        if x == y { return 5 }
        let lx = x.utf8.count
        let ly = y.utf8.count
        guard lx >= 3, ly >= 3, abs(lx - ly) <= 3 else {
            return -3
        }
        bufX.removeAll(keepingCapacity: true)
        bufY.removeAll(keepingCapacity: true)
        bufX.append(contentsOf: x.utf8)
        bufY.append(contentsOf: y.utf8)

        // Fast common-prefix stem bonus (e.g. "resonate" vs "resonates", "optimizing" vs "optimize")
        var commonPrefix = 0
        let minLen = min(bufX.count, bufY.count)
        while commonPrefix < minLen && bufX[commonPrefix] == bufY[commonPrefix] {
            commonPrefix += 1
        }
        let maxLen = max(bufX.count, bufY.count)
        if commonPrefix >= 5 || (commonPrefix >= 4 && maxLen <= 6) {
            return 3
        }
        let dist = asciiEditDistance(bufX, bufY, maxAllowed: 2, prev: &editPrev, cur: &editCur)
        if dist == 1 && maxLen >= 4 { return 3 }
        if dist == 2 && maxLen >= 7 { return 2 }
        return -3
    }

    private static func asciiEditDistance(
        _ a: [UInt8],
        _ b: [UInt8],
        maxAllowed: Int,
        prev: inout [Int],
        cur: inout [Int]
    ) -> Int {
        if abs(a.count - b.count) > maxAllowed { return maxAllowed + 1 }
        let cols = b.count + 1
        if prev.count < cols {
            prev = Array(repeating: 0, count: cols)
        }
        if cur.count < cols {
            cur = Array(repeating: 0, count: cols)
        }
        for j in 0...b.count {
            prev[j] = j
        }
        for i in 1...a.count {
            cur[0] = i
            var rowMin = i
            let ai = a[i - 1]
            for j in 1...b.count {
                let cost = (ai == b[j - 1]) ? 0 : 1
                let v = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                cur[j] = v
                if v < rowMin { rowMin = v }
            }
            if rowMin > maxAllowed { return maxAllowed + 1 }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    private static func distributeProportionally(
        weights: [Int],
        windowStartMs: Int,
        windowEndMs: Int
    ) -> [(startMs: Int, endMs: Int)] {
        guard !weights.isEmpty else { return [] }
        let safeStart = max(0, windowStartMs)
        let safeEnd = max(safeStart + weights.count, windowEndMs)
        let span = safeEnd - safeStart
        let totalWeight = max(1, weights.reduce(0) { $0 + max(1, $1) })

        var out: [(startMs: Int, endMs: Int)] = []
        out.reserveCapacity(weights.count)
        var accWeight = 0
        var prevEnd = safeStart

        for (idx, w) in weights.enumerated() {
            accWeight += max(1, w)
            let nextEnd: Int
            if idx + 1 == weights.count {
                nextEnd = safeEnd
            } else {
                let target = safeStart + Int((Int64(span) * Int64(accWeight)) / Int64(totalWeight))
                let maxAllowed = safeEnd - (weights.count - 1 - idx)
                nextEnd = min(maxAllowed, max(prevEnd + 1, target))
            }
            out.append((startMs: prevEnd, endMs: max(prevEnd + 1, nextEnd)))
            prevEnd = out[idx].endMs
        }
        return out
    }

    private static func applyBuffersAndEnforceMonotonicity(
        bounds: [(startMs: Int, endMs: Int)],
        totalDurationMs: Int,
        leadPadMs: Int,
        tailPadMs: Int
    ) -> [(startMs: Int, endMs: Int)] {
        let count = bounds.count
        guard count > 0 else { return [] }
        let ceilMs = max(count, totalDurationMs)

        // First clamp raw starts/ends into non-decreasing sequence within [0, ceilMs]
        var mono = bounds
        var runningFloor = 0
        for idx in 0..<count {
            let maxStartForIdx = max(runningFloor, ceilMs - (count - idx))
            let st = min(maxStartForIdx, max(runningFloor, mono[idx].startMs))
            let maxEndForIdx = max(st + 1, ceilMs - (count - 1 - idx))
            let en = min(maxEndForIdx, max(st + 1, mono[idx].endMs))
            mono[idx] = (st, en)
            runningFloor = en
        }

        // Apply soft anti-clipping buffers into natural silence gaps without overlapping neighbors
        var padded = mono
        for idx in 0..<count {
            let prevEnd = idx == 0 ? 0 : padded[idx - 1].endMs
            let curStart = mono[idx].startMs
            let newStart = max(prevEnd, curStart - leadPadMs)

            let nextRawStart = (idx + 1 < count) ? mono[idx + 1].startMs : ceilMs
            let gapToNext = max(0, nextRawStart - mono[idx].endMs)
            // Share inter-sentence silence fairly so current tailPad leaves room for next sentence's leadPad
            let allowedTail = (idx + 1 < count) ? min(tailPadMs, gapToNext / 2) : min(tailPadMs, gapToNext)
            let newEnd = min(ceilMs - (count - 1 - idx), max(newStart + 1, mono[idx].endMs + allowedTail))
            padded[idx] = (newStart, newEnd)
        }
        return padded
    }

    private static func buildFinalResult(
        paragraphs: [ArticleParagraph],
        flatSentences: [(paragraphPos: Int, sentencePos: Int, paragraphIndex: Int, sentence: ArticleSentence)],
        bounds: [(startMs: Int, endMs: Int)],
        matchedWords: Int,
        totalArticleWords: Int,
        matchedRatioOverride: Double? = nil,
        durationSec: Int
    ) -> TranscriptAlignmentResult {
        var updatedParagraphs = paragraphs
        var timestamps: [AlignedSentenceTimestamp] = []
        timestamps.reserveCapacity(flatSentences.count)

        var newSentencesByPara: [[ArticleSentence]] = paragraphs.map(\.sentences)
        for (flatIdx, entry) in flatSentences.enumerated() where flatIdx < bounds.count {
            let b = bounds[flatIdx]
            let s = entry.sentence
            let updatedSent = ArticleSentence(
                id: s.id,
                index: s.index,
                text: s.text,
                zh: s.zh,
                startMs: b.startMs,
                endMs: b.endMs,
                phrases: s.phrases
            )
            newSentencesByPara[entry.paragraphPos][entry.sentencePos] = updatedSent
            timestamps.append(AlignedSentenceTimestamp(
                sentenceId: s.id,
                paragraphIndex: entry.paragraphIndex,
                sentenceIndex: s.index,
                startMs: b.startMs,
                endMs: b.endMs
            ))
        }

        for pPos in 0..<updatedParagraphs.count {
            let p = updatedParagraphs[pPos]
            updatedParagraphs[pPos] = ArticleParagraph(
                id: p.id,
                index: p.index,
                zh: p.zh,
                sentences: newSentencesByPara[pPos]
            )
        }

        let ratio = matchedRatioOverride ?? (totalArticleWords > 0
            ? min(1.0, max(0.0, Double(matchedWords) / Double(totalArticleWords)))
            : 0.0)

        return TranscriptAlignmentResult(
            paragraphs: updatedParagraphs,
            timestamps: timestamps,
            matchedWords: matchedWords,
            totalArticleWords: totalArticleWords,
            matchedRatio: ratio,
            durationSec: durationSec
        )
    }
}
