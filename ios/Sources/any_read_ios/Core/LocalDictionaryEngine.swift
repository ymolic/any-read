import AnyDiagnostics
import Foundation
import NaturalLanguage
import SQLite3
#if canImport(UIKit)
import UIKit
#endif

public struct LocalDictEntry: Equatable, Sendable {
    public let query: String
    public let word: String
    public let lemmaOf: String?       // Non-nil when resolved via lemmatization (e.g. "went" -> "go")
    public let formLabel: String?     // e.g. "过去式", "现在分词", "复数"
    public let phonetic: String
    public let translation: String
    public let definition: String
    public let collins: Int
    public let oxford: Bool
    public let tags: [String]
    public let isPhrase: Bool

    public var examBadges: [String] {
        var out: [String] = []
        if oxford { out.append("Oxford 3000") }
        let map: [String: String] = [
            "zk": "中考",
            "gk": "高考",
            "cet4": "四级",
            "cet6": "六级",
            "ky": "考研",
            "ielts": "雅思",
            "toefl": "托福",
            "gre": "GRE",
            "spoken": "高频口语",
        ]
        for t in tags {
            if let mapped = map[t.lowercased()], !out.contains(mapped) {
                out.append(mapped)
            }
        }
        return out
    }
}

public struct LocalDictStats: Sendable {
    public let isLoaded: Bool
    public let entriesCount: Int
    public let lemmasCount: Int
    public let phrasesCount: Int
    public let source: String
}

/// High-performance, thread-safe, zero-dependency SQLite3 offline English-Chinese dictionary
/// backed by `ecdict_core.sqlite` bundled inside the app.
public final class LocalDictionaryEngine: @unchecked Sendable {
    public static let shared = LocalDictionaryEngine()

    private let lock = NSLock()
    private let bulkLoadLock = NSLock()
    private var db: OpaquePointer?
    private var databaseURL: URL?
    private var memoryIndexEpoch: UInt64 = 0
    private var memoryWarningObserver: NSObjectProtocol?
    private var phraseIndexLoaded = false
    private var lemmaMemoryIndexLoaded = false
    /// First-word -> list of (lowercased phrase tokens, phrase key) sorted longest-first
    private var phrasesByFirstWord: [String: [([String], String)]] = [:]
    /// Cached bidirectional lemma maps loaded once on background thread (56,578 mappings) for O(1) vocab expansion.
    private var baseByInflected: [String: String] = [:]
    private var inflectionsByBase: [String: [String]] = [:]
    private var cachedStats = LocalDictStats(isLoaded: false, entriesCount: 0, lemmasCount: 0, phrasesCount: 0, source: "")
    private var openElapsedMS: Int64 = 0
    private var openSQLiteCode: Int32 = SQLITE_OK
    private var bundleFound: Bool = false
    private var didEmitOpenLog: Bool = false

    private init() {
        openDatabase()
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.evictRebuildableMemoryIndexes()
        }
        #endif
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        if let db {
            sqlite3_close(db)
        }
    }

    /// Releases rebuildable in-memory lemma & phrase lookup tables under system memory pressure.
    public func evictRebuildableMemoryIndexes() {
        lock.lock()
        memoryIndexEpoch &+= 1
        phraseIndexLoaded = false
        lemmaMemoryIndexLoaded = false
        phrasesByFirstWord.removeAll(keepingCapacity: false)
        baseByInflected.removeAll(keepingCapacity: false)
        inflectionsByBase.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    private func openSeparateReadOnlyConnection(at url: URL) -> OpaquePointer? {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        if rc == SQLITE_OK, let handle {
            return handle
        }
        if let handle {
            sqlite3_close(handle)
        }
        return nil
    }

    private func openDatabase() {
        lock.lock()
        defer { lock.unlock() }
        guard db == nil else { return }

        let start = AppDiagnostics.nowMonotonic()
        #if SWIFT_PACKAGE
        let resolvedURL = Bundle.module.url(forResource: "ecdict_core", withExtension: "sqlite")
            ?? Bundle.module.url(forResource: "ecdict_core", withExtension: "sqlite", subdirectory: "Resources")
            ?? Bundle.main.url(forResource: "ecdict_core", withExtension: "sqlite")
        #else
        let resolvedURL = Bundle.main.url(forResource: "ecdict_core", withExtension: "sqlite")
            ?? Bundle.main.url(forResource: "ecdict_core", withExtension: "sqlite", subdirectory: "Resources")
        #endif
        guard let url = resolvedURL
        else {
            self.bundleFound = false
            self.openElapsedMS = AppDiagnostics.elapsedMS(since: start)
            return
        }

        self.bundleFound = true
        self.databaseURL = url
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        self.openSQLiteCode = rc
        if rc == SQLITE_OK, let handle {
            self.db = handle
            self.cachedStats = readMetaLocked(db: handle)
        }
        self.openElapsedMS = AppDiagnostics.elapsedMS(since: start)
    }

    public func warmUpAndLog() {
        lock.lock()
        guard !didEmitOpenLog else {
            lock.unlock()
            return
        }
        didEmitOpenLog = true
        let st = cachedStats
        let elapsed = openElapsedMS
        let rc = openSQLiteCode
        let found = bundleFound
        lock.unlock()

        if st.isLoaded {
            AppDiagnostics.logger.log(
                .info,
                module: "dict",
                event: "opened",
                fields: [
                    "entries": .integer(Int64(st.entriesCount)),
                    "lemmas": .integer(Int64(st.lemmasCount)),
                    "phrases": .integer(Int64(st.phrasesCount)),
                    "elapsed_ms": .integer(elapsed),
                ]
            )
        } else {
            AppDiagnostics.logger.log(
                .critical,
                module: "dict",
                event: "open_failed",
                fields: [
                    "bundle_found": .bool(found),
                    "sqlite_code": .integer(Int64(rc)),
                    "elapsed_ms": .integer(elapsed),
                ]
            )
        }
    }

    public func stats() -> LocalDictStats {
        lock.lock()
        defer { lock.unlock() }
        return cachedStats
    }

    private func readMetaLocked(db: OpaquePointer) -> LocalDictStats {
        var meta: [String: String] = [:]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT key, value FROM meta", -1, &stmt, nil) == SQLITE_OK, let stmt {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let k = columnText(stmt, 0), let v = columnText(stmt, 1) {
                    meta[k] = v
                }
            }
            sqlite3_finalize(stmt)
        }
        return LocalDictStats(
            isLoaded: true,
            entriesCount: Int(meta["entries_count"] ?? "") ?? 0,
            lemmasCount: Int(meta["lemmas_count"] ?? "") ?? 0,
            phrasesCount: Int(meta["phrases_count"] ?? "") ?? 0,
            source: meta["source"] ?? "ECDICT"
        )
    }

    public static func foldDiacritics(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
    }

    private static let wordTrimAllowedCharacters: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.formUnion(.nonBaseCharacters)
        allowed.insert(charactersIn: "'-’")
        return allowed
    }()

    public func lookupWord(_ rawWord: String) -> LocalDictEntry? {
        let cleaned = rawWord
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: Self.wordTrimAllowedCharacters.inverted)
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
        guard !cleaned.isEmpty else { return nil }

        // Phase A: Fast indexed SQLite lookups under lock (Steps 1..4) — zero NLTagger work inside lock.
        lock.lock()
        guard let db else {
            lock.unlock()
            return nil
        }

        // 1. Direct lookup (with stub & unranked inflection enrichment via `lemmas` table)
        if let direct = fetchEntryLocked(db: db, key: cleaned, query: rawWord, lemmaOf: nil, formLabel: nil) {
            let enriched = enrichDirectEntryLocked(db: db, direct: direct, cleaned: cleaned, query: rawWord)
            lock.unlock()
            return enriched
        }

        // 2. Strip possessive `'s` or contractions
        if cleaned.hasSuffix("'s") && cleaned.count > 2 {
            let root = String(cleaned.dropLast(2))
            if let e = fetchEntryLocked(db: db, key: root, query: rawWord, lemmaOf: root, formLabel: "所有格") {
                lock.unlock()
                return e
            }
        }

        // 3. ECDICT `lemmas` table reverse lookup
        if let (base, ftype) = fetchLemmaLocked(db: db, inflected: cleaned),
           let baseEntry = fetchEntryLocked(db: db, key: base, query: rawWord, lemmaOf: base, formLabel: formTypeDisplay(ftype)) {
            lock.unlock()
            return baseEntry
        }

        // 4. Hyphenated compound resolution BEFORE NLTagger & suffix stripping (prevents NLTagger splitting "high-agency" -> "high")
        if cleaned.contains("-") {
            if let compoundHit = resolveHyphenatedCompoundLocked(db: db, cleaned: cleaned, query: rawWord) {
                lock.unlock()
                return compoundHit
            }
        }
        lock.unlock()

        // 5. Apple NaturalLanguage lemmatizer fallback OUTSIDE SQLite lock (strictly full-token match only)
        let nlCandidate = nlLemmatize(cleaned)
        let folded = Self.foldDiacritics(cleaned)
        let hasFoldedFallback = !folded.isEmpty && folded != cleaned
        let foldedNLCandidate: String? = hasFoldedFallback ? nlLemmatize(folded) : nil

        lock.lock()
        defer { lock.unlock() }
        guard let dbAfterNL = self.db else { return nil }

        if let nlLemma = nlCandidate, nlLemma != cleaned,
           let baseEntry = fetchEntryLocked(db: dbAfterNL, key: nlLemma, query: rawWord, lemmaOf: nlLemma, formLabel: "原型") {
            return baseEntry
        }

        // 6. Simple morphological suffix stripping fallback (-s, -es, -ed, -ing, -ly)
        if let suffixHit = lookupBySuffixStrippingLocked(db: dbAfterNL, token: cleaned, query: rawWord) {
            return suffixHit
        }

        // 7. Diacritic-folding fallback for accented loanwords (e.g. "café" -> "cafe", "résumé" -> "resume", "naïve" -> "naive", "cliché" -> "cliche")
        if hasFoldedFallback {
            if let direct = fetchEntryLocked(db: dbAfterNL, key: folded, query: rawWord, lemmaOf: nil, formLabel: nil) {
                return enrichDirectEntryLocked(db: dbAfterNL, direct: direct, cleaned: folded, query: rawWord)
            }
            if folded.hasSuffix("'s") && folded.count > 2 {
                let root = String(folded.dropLast(2))
                if let e = fetchEntryLocked(db: dbAfterNL, key: root, query: rawWord, lemmaOf: root, formLabel: "所有格") {
                    return e
                }
            }
            if let (base, ftype) = fetchLemmaLocked(db: dbAfterNL, inflected: folded),
               let baseEntry = fetchEntryLocked(db: dbAfterNL, key: base, query: rawWord, lemmaOf: base, formLabel: formTypeDisplay(ftype)) {
                return baseEntry
            }
            if folded.contains("-"),
               let compoundHit = resolveHyphenatedCompoundLocked(db: dbAfterNL, cleaned: folded, query: rawWord) {
                return compoundHit
            }
            if let foldedNL = foldedNLCandidate, foldedNL != folded,
               let baseEntry = fetchEntryLocked(db: dbAfterNL, key: foldedNL, query: rawWord, lemmaOf: foldedNL, formLabel: "原型") {
                return baseEntry
            }
            if let suffixHit = lookupBySuffixStrippingLocked(db: dbAfterNL, token: folded, query: rawWord) {
                return suffixHit
            }
        }

        return nil
    }

    private func lookupBySuffixStrippingLocked(
        db: OpaquePointer,
        token: String,
        query: String
    ) -> LocalDictEntry? {
        for (suffix, replacements, label) in [
            ("ies", ["y"], "复数/三单"),
            ("ied", ["y"], "过去式"),
            ("ing", ["", "e"], "进行式"),
            ("ed", ["", "e"], "过去式"),
            ("es", ["", "e"], "复数/三单"),
            ("s", [""], "复数/三单"),
            ("ly", [""], "副词形"),
        ] {
            if token.hasSuffix(suffix) && token.count > suffix.count + 2 {
                let stem = String(token.dropLast(suffix.count))
                for rep in replacements {
                    let cand = stem + rep
                    if let baseEntry = fetchEntryLocked(db: db, key: cand, query: query, lemmaOf: cand, formLabel: label) {
                        return baseEntry
                    }
                }
            }
        }
        return nil
    }

    public func lookupPhrase(_ rawPhrase: String) -> LocalDictEntry? {
        let normalized = rawPhrase
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .lowercased()
        guard !normalized.isEmpty else { return nil }

        if !normalized.contains(" ") {
            return lookupWord(normalized)
        }

        let parts = normalized.split(separator: " ").map(String.init)
        var dbLemmaFirst: String? = nil

        lock.lock()
        guard let db else {
            lock.unlock()
            return nil
        }

        // 1. Direct phrase match
        if let hit = fetchPhraseLocked(db: db, key: normalized, query: rawPhrase, lemmaOf: nil) {
            lock.unlock()
            return hit
        }

        // 2a. Lemmatize first verb token via SQLite `lemmas` table
        if parts.count >= 2, let (base, _) = fetchLemmaLocked(db: db, inflected: parts[0]), base != parts[0] {
            dbLemmaFirst = base
            let variant = ([base] + parts.dropFirst()).joined(separator: " ")
            if let hit = fetchPhraseLocked(db: db, key: variant, query: rawPhrase, lemmaOf: variant) {
                lock.unlock()
                return hit
            }
        }
        lock.unlock()

        // 2b. Apple NaturalLanguage first-token lemmatization OUTSIDE SQLite lock
        let nlFirst: String? = parts.count >= 2 ? nlLemmatize(parts[0]) : nil
        let foldedPhrase = Self.foldDiacritics(normalized)

        lock.lock()
        defer { lock.unlock() }
        guard let dbAfterNL = self.db else { return nil }

        if parts.count >= 2, let nlBase = nlFirst, nlBase != parts[0], nlBase != dbLemmaFirst {
            let variant = ([nlBase] + parts.dropFirst()).joined(separator: " ")
            if let hit = fetchPhraseLocked(db: dbAfterNL, key: variant, query: rawPhrase, lemmaOf: variant) {
                return hit
            }
        }

        // 3. Space-normalized hyphenated phrase fallback (e.g. "rule-of-thumb" / "up-to-date" in multi-word span)
        if normalized.contains("-") {
            let dehyphenated = normalized
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if dehyphenated != normalized,
               let hit = fetchPhraseLocked(db: dbAfterNL, key: dehyphenated, query: rawPhrase, lemmaOf: nil) {
                return hit
            }
        }

        // 4. Diacritic-folding phrase fallback (e.g. "déjà vu" -> "deja vu")
        if !foldedPhrase.isEmpty && foldedPhrase != normalized {
            if let hit = fetchPhraseLocked(db: dbAfterNL, key: foldedPhrase, query: rawPhrase, lemmaOf: nil) {
                return hit
            }
        }

        return nil
    }

    /// Fast offline SQLite prefix search across 123,641 words and 25,000 phrases.
    public func searchSuggestions(_ rawQuery: String, limit: Int = 18) -> [LocalDictEntry] {
        let rawQ = rawQuery
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
        guard !rawQ.isEmpty else { return [] }
        let foldedQ = Self.foldDiacritics(rawQ)
        let q: String
        if foldedQ != rawQ && !hasExactWordEntry(rawQ) {
            q = foldedQ
        } else {
            q = rawQ
        }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        var results: [LocalDictEntry] = []
        var seen = Set<String>()
        let pattern = "\(q)%"

        if q.contains(" ") {
            var stmt: OpaquePointer?
            let sql = "SELECT display_phrase, phonetic, translation, definition FROM phrases WHERE phrase LIKE ? ORDER BY frq DESC, length(phrase) ASC LIMIT ?"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, pattern, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_int(stmt, 2, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let word = columnText(stmt, 0) ?? ""
                    guard !word.isEmpty, seen.insert(word.lowercased()).inserted else { continue }
                    results.append(LocalDictEntry(
                        query: q,
                        word: word,
                        lemmaOf: nil,
                        formLabel: nil,
                        phonetic: columnText(stmt, 1) ?? "",
                        translation: columnText(stmt, 2) ?? "",
                        definition: columnText(stmt, 3) ?? "",
                        collins: 0,
                        oxford: false,
                        tags: ["短语"],
                        isPhrase: true
                    ))
                }
            }
            return results
        }

        // Exact match first if present (enriched with lemma metadata & meanings when stubbed)
        if let exactRaw = fetchEntryLocked(db: db, key: q, query: q, lemmaOf: nil, formLabel: nil) {
            let exact = enrichDirectEntryLocked(db: db, direct: exactRaw, cleaned: q, query: q)
            seen.insert(exact.word.lowercased())
            results.append(exact)
        }

        // Prefix matches ranked by Oxford / Collins / length
        var stmt: OpaquePointer?
        let sql = "SELECT display_word, phonetic, translation, definition, collins, oxford, tag FROM entries WHERE word LIKE ? ORDER BY oxford DESC, collins DESC, length(word) ASC LIMIT ?"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, pattern, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let word = columnText(stmt, 0) ?? ""
                guard !word.isEmpty, seen.insert(word.lowercased()).inserted else { continue }
                let tagStr = columnText(stmt, 6) ?? ""
                results.append(LocalDictEntry(
                    query: q,
                    word: word,
                    lemmaOf: nil,
                    formLabel: nil,
                    phonetic: columnText(stmt, 1) ?? "",
                    translation: columnText(stmt, 2) ?? "",
                    definition: columnText(stmt, 3) ?? "",
                    collins: Int(sqlite3_column_int(stmt, 4)),
                    oxford: sqlite3_column_int(stmt, 5) > 0,
                    tags: tagStr.split(separator: " ").map(String.init),
                    isPhrase: false
                ))
            }
        }
        return Array(results.prefix(limit))
    }

    /// Detect known phrases inside a sentence by combining AI pre-annotated phrases + local dictionary phrase matching.
    public func detectPhrases(in sentence: ArticleSentence) -> [DetectedPhraseSpan] {
        var results: [DetectedPhraseSpan] = []
        let nsText = sentence.text as NSString

        // 1. Always preserve AI pre-annotated phrases first (highest priority)
        for ph in sentence.phrases {
            let range = findNSRange(of: ph.text, in: nsText, hintCharStart: ph.startChar)
            if let range {
                results.append(DetectedPhraseSpan(
                    text: nsText.substring(with: range),
                    nsRange: range,
                    zh: ph.zh,
                    note: ph.note,
                    isFromAI: true
                ))
            }
        }

        // 2. Supplement with offline phrase table matches (non-overlapping)
        ensurePhraseIndexLoaded()
        let tokens = Self.tokenizeWords(sentence.text)
        guard tokens.count >= 2 else { return results }

        lock.lock()
        let indexSnapshot = phrasesByFirstWord
        let dbPtr = db
        lock.unlock()

        var i = 0
        while i < tokens.count {
            let rawFirst = tokens[i].text.lowercased()
            var firstCandidates = [rawFirst]
            if let dbPtr {
                lock.lock()
                if let (base, _) = fetchLemmaLocked(db: dbPtr, inflected: rawFirst), base != rawFirst {
                    firstCandidates.append(base)
                }
                lock.unlock()
            }

            var matchedSpan: DetectedPhraseSpan? = nil
            var matchedLength = 1

            outer: for candFirst in firstCandidates {
                guard let candidates = indexSnapshot[candFirst] else { continue }
                for (phraseWords, phraseKey) in candidates {
                    let k = phraseWords.count
                    if i + k > tokens.count { continue }
                    var allMatch = true
                    for offset in 1..<k {
                        if tokens[i + offset].text.lowercased() != phraseWords[offset] {
                            allMatch = false
                            break
                        }
                    }
                    if allMatch {
                        let startLoc = tokens[i].nsRange.location
                        let endToken = tokens[i + k - 1].nsRange
                        let spanRange = NSRange(location: startLoc, length: (endToken.location + endToken.length) - startLoc)
                        // Skip if overlapping an existing AI or longer phrase
                        let overlaps = results.contains { NSIntersectionRange($0.nsRange, spanRange).length > 0 }
                        if !overlaps {
                            let dictHit = lookupPhrase(phraseKey)
                            matchedSpan = DetectedPhraseSpan(
                                text: nsText.substring(with: spanRange),
                                nsRange: spanRange,
                                zh: dictHit?.translation ?? "",
                                note: "",
                                isFromAI: false
                            )
                            matchedLength = k
                            break outer
                        }
                    }
                }
            }

            if let span = matchedSpan {
                results.append(span)
                i += matchedLength
            } else {
                i += 1
            }
        }

        return results.sorted { $0.nsRange.location < $1.nsRange.location }
    }

    /// Tokenize English words (including accented Latin loanwords like `café`, `résumé`, `naïve`, `cliché`)
    /// with exact UTF-16 `NSRange` inside `text`.
    private static let wordTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "[A-Za-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u024F]+(?:['’\\-][A-Za-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u024F]+)*"
    )

    public static func tokenizeWords(_ text: String) -> [WordToken] {
        guard let regex = wordTokenRegex else {
            return []
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.enumerated().map { idx, m in
            WordToken(index: idx, text: ns.substring(with: m.range), nsRange: m.range)
        }
    }

    // MARK: - Background Lemma Family Expansion for 120Hz O(1) Cross-Article Vocab Highlighting

    /// Pure deterministic morphological inflection helper (usable in standalone unit tests and as regular-verb supplement).
    public static func regularWordInflections(for rawBase: String) -> Set<String> {
        let w = rawBase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard w.count >= 3, w.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-") }), !w.contains("--") else {
            return w.isEmpty ? [] : [w]
        }
        var out: Set<String> = [w]
        let chars = Array(w)
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]

        if w.hasSuffix("e") {
            let stem = String(w.dropLast())
            out.insert(w + "s")
            out.insert(w + "d")
            if !w.hasSuffix("ee") && !w.hasSuffix("ye") && !w.hasSuffix("oe") && stem.count >= 2 {
                out.insert(stem + "ing")
            } else {
                out.insert(w + "ing")
            }
        } else if w.hasSuffix("y"), chars.count >= 3, !vowels.contains(chars[chars.count - 2]) {
            let stem = String(w.dropLast())
            out.insert(stem + "ies")
            out.insert(stem + "ied")
            out.insert(w + "ing")
        } else if w.hasSuffix("s") || w.hasSuffix("x") || w.hasSuffix("z") || w.hasSuffix("ch") || w.hasSuffix("sh") {
            out.insert(w + "es")
            out.insert(w + "ed")
            out.insert(w + "ing")
        } else {
            out.insert(w + "s")
            out.insert(w + "ed")
            out.insert(w + "ing")
        }
        return out
    }

    /// Resolves candidate root words when a user saved an already-inflected form (e.g. `"resonated"` -> `"resonate"`).
    public static func regularCandidateStems(for rawWord: String) -> [String] {
        let w = rawWord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard w.count >= 4 else { return [] }
        var cands: [String] = []
        if w.hasSuffix("ies") && w.count > 4 { cands.append(String(w.dropLast(3)) + "y") }
        if w.hasSuffix("ied") && w.count > 4 { cands.append(String(w.dropLast(3)) + "y") }
        if w.hasSuffix("ing") && w.count > 5 {
            let stem = String(w.dropLast(3))
            cands.append(stem)
            cands.append(stem + "e")
        }
        if w.hasSuffix("ed") && w.count > 4 {
            let stem = String(w.dropLast(2))
            cands.append(stem + "e")
            cands.append(stem)
        }
        if w.hasSuffix("es") && w.count > 4 {
            let stem = String(w.dropLast(2))
            cands.append(stem + "e")
            cands.append(stem)
        }
        if w.hasSuffix("s") && !w.hasSuffix("ss") && w.count > 3 {
            cands.append(String(w.dropLast()))
        }
        return cands
    }

    private func ensureLemmaMemoryIndexLoaded() {
        lock.lock()
        if lemmaMemoryIndexLoaded {
            lock.unlock()
            return
        }
        let dbURL = databaseURL
        lock.unlock()

        guard let dbURL else { return }

        bulkLoadLock.lock()
        defer { bulkLoadLock.unlock() }

        lock.lock()
        if lemmaMemoryIndexLoaded {
            lock.unlock()
            return
        }
        let startEpoch = memoryIndexEpoch
        lock.unlock()

        let start = AppDiagnostics.nowMonotonic()
        guard let bgDB = openSeparateReadOnlyConnection(at: dbURL) else { return }
        defer { sqlite3_close(bgDB) }

        var stmt: OpaquePointer?
        var bMap: [String: String] = [:]
        var iMap: [String: [String]] = [:]
        bMap.reserveCapacity(58_000)
        iMap.reserveCapacity(24_000)

        let sql = "SELECT inflected, base_word FROM lemmas"
        if sqlite3_prepare_v2(bgDB, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let inf = columnText(stmt, 0)?.lowercased(),
                   let base = columnText(stmt, 1)?.lowercased(),
                   !inf.isEmpty, !base.isEmpty {
                    bMap[inf] = base
                    iMap[base, default: []].append(inf)
                }
            }
            sqlite3_finalize(stmt)
        }
        let mappedCount = bMap.count
        let rootCount = iMap.count
        let elapsed = AppDiagnostics.elapsedMS(since: start)

        lock.lock()
        if memoryIndexEpoch == startEpoch {
            self.baseByInflected = bMap
            self.inflectionsByBase = iMap
            self.lemmaMemoryIndexLoaded = true
        }
        lock.unlock()

        AppDiagnostics.logger.log(
            .debug,
            module: "dict",
            event: "lemma_index_loaded",
            fields: [
                "lemma_pairs": .integer(Int64(mappedCount)),
                "root_count": .integer(Int64(rootCount)),
                "elapsed_ms": .integer(elapsed),
            ]
        )
    }

    /// Expands a batch of normalized vocabulary terms into their full surface-form inflection families.
    /// Designed to execute strictly on a background task; results are cached in `ReadLibraryStore` for O(1) TextKit reads.
    public func expandInflectionFamilies(for normalizedTerms: [String]) -> [String: Set<String>] {
        guard !normalizedTerms.isEmpty else { return [:] }
        ensureLemmaMemoryIndexLoaded()

        lock.lock()
        let bMap = baseByInflected
        let iMap = inflectionsByBase
        let dbURL = databaseURL
        lock.unlock()

        let bgDB = dbURL.flatMap { openSeparateReadOnlyConnection(at: $0) }
        defer {
            if let bgDB { sqlite3_close(bgDB) }
        }

        var out: [String: Set<String>] = [:]
        out.reserveCapacity(normalizedTerms.count)

        for raw in normalizedTerms {
            let norm = raw
                .precomposedStringWithCanonicalMapping
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "’", with: "'")
                .lowercased()
            guard !norm.isEmpty else { continue }

            if norm.contains(" ") {
                let parts = norm.split(separator: " ").map(String.init)
                guard let first = parts.first, parts.count >= 2 else {
                    out[raw] = [norm]
                    continue
                }
                let firstForms = singleWordFamily(first, bMap: bMap, iMap: iMap, bgDB: bgDB)
                let tail = parts.dropFirst().joined(separator: " ")
                var phraseForms: Set<String> = [norm]
                for form in firstForms.prefix(10) {
                    phraseForms.insert("\(form) \(tail)")
                }
                out[raw] = phraseForms
            } else {
                var forms = singleWordFamily(norm, bMap: bMap, iMap: iMap, bgDB: bgDB)
                let folded = Self.foldDiacritics(norm)
                if !folded.isEmpty && folded != norm {
                    forms.formUnion(singleWordFamily(folded, bMap: bMap, iMap: iMap, bgDB: bgDB))
                    forms.insert(norm + "s")
                }
                out[raw] = forms
            }
        }
        return out
    }

    /// Checks whether a lowercase single word exists directly in bundled ECDICT `entries`.
    public func hasExactWordEntry(_ rawWord: String) -> Bool {
        let key = rawWord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return false }
        return hasExactEntryOnConnection(db: db, key: key)
    }

    /// Lemma-aware single-word recognition check for OCR post-processing & page-number protection.
    /// Recognizes base entries, irregular/regular inflections, and accented loanwords without synthesizing compounds,
    /// while ignoring unranked pure Roman-numeral abbreviation stubs (`ii`, `iii`, `iv`, `vii`, `xii`).
    public func isRecognizedWord(_ rawWord: String) -> Bool {
        let cleaned = rawWord
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: Self.wordTrimAllowedCharacters.inverted)
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
        guard !cleaned.isEmpty, !cleaned.contains(" "), !cleaned.contains("-") else {
            return false
        }
        guard let entry = lookupWord(cleaned), entry.formLabel != "复合词" else {
            return false
        }
        if entry.collins == 0 && !entry.oxford && cleaned.count <= 4
            && cleaned.allSatisfy({ "ivxl".contains($0) }) {
            let tr = entry.translation
            if tr.contains("罗马数字") || tr.hasPrefix("abbr.") || tr.hasPrefix("[计]") {
                return false
            }
        }
        return true
    }

    private func hasExactEntryOnConnection(db: OpaquePointer, key: String) -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT 1 FROM entries WHERE word = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func singleWordFamily(
        _ word: String,
        bMap: [String: String],
        iMap: [String: [String]],
        bgDB: OpaquePointer?
    ) -> Set<String> {
        var roots: Set<String> = [word]
        if let mappedRoot = bMap[word] {
            roots.insert(mappedRoot)
        } else {
            // Check regular suffix stems against ECDICT entries when user saved a regular inflection
            for cand in Self.regularCandidateStems(for: word) {
                if iMap[cand] != nil {
                    roots.insert(cand)
                    break
                }
                if let bgDB, hasExactEntryOnConnection(db: bgDB, key: cand) {
                    roots.insert(cand)
                    break
                } else if bgDB == nil && hasExactWordEntry(cand) {
                    roots.insert(cand)
                    break
                }
            }
        }

        var family: Set<String> = [word]
        for root in roots {
            family.insert(root)
            if let dbInflections = iMap[root] {
                for inf in dbInflections {
                    family.insert(inf)
                }
            }
            for reg in Self.regularWordInflections(for: root) {
                family.insert(reg)
            }
        }
        return family
    }

    private func ensurePhraseIndexLoaded() {
        lock.lock()
        if phraseIndexLoaded {
            lock.unlock()
            return
        }
        let dbURL = databaseURL
        lock.unlock()

        guard let dbURL else { return }

        bulkLoadLock.lock()
        defer { bulkLoadLock.unlock() }

        lock.lock()
        if phraseIndexLoaded {
            lock.unlock()
            return
        }
        let startEpoch = memoryIndexEpoch
        lock.unlock()

        let start = AppDiagnostics.nowMonotonic()
        guard let bgDB = openSeparateReadOnlyConnection(at: dbURL) else { return }
        defer { sqlite3_close(bgDB) }

        // Load top 8,000 most frequent 2..5 word phrases into fast in-memory lookup map on dedicated read-only handle
        var stmt: OpaquePointer?
        var loadedCount = 0
        var map: [String: [([String], String)]] = [:]
        let sql = "SELECT phrase FROM phrases ORDER BY frq DESC, length(phrase) ASC LIMIT 8000"
        if sqlite3_prepare_v2(bgDB, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let p = columnText(stmt, 0) {
                    let parts = p.split(separator: " ").map(String.init)
                    if parts.count >= 2 && parts.count <= 5 {
                        map[parts[0], default: []].append((parts, p))
                        loadedCount += 1
                    }
                }
            }
            sqlite3_finalize(stmt)
            // Sort each bucket longest-phrase-first for greedy matching
            for key in map.keys {
                map[key]?.sort { $0.0.count > $1.0.count }
            }
        }
        let bucketCount = map.count
        let elapsed = AppDiagnostics.elapsedMS(since: start)

        lock.lock()
        if memoryIndexEpoch == startEpoch {
            self.phrasesByFirstWord = map
            self.phraseIndexLoaded = true
        }
        lock.unlock()

        AppDiagnostics.logger.log(
            .debug,
            module: "dict",
            event: "phrase_index_loaded",
            fields: [
                "phrase_count": .integer(Int64(loadedCount)),
                "bucket_count": .integer(Int64(bucketCount)),
                "elapsed_ms": .integer(elapsed),
            ]
        )
    }

    private func fetchEntryLocked(
        db: OpaquePointer,
        key: String,
        query: String,
        lemmaOf: String?,
        formLabel: String?
    ) -> LocalDictEntry? {
        var stmt: OpaquePointer?
        let sql = "SELECT display_word, phonetic, translation, definition, collins, oxford, tag FROM entries WHERE word = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let displayWord = columnText(stmt, 0) ?? key
        let phonetic = columnText(stmt, 1) ?? ""
        let translation = columnText(stmt, 2) ?? ""
        let definition = columnText(stmt, 3) ?? ""
        let collins = Int(sqlite3_column_int(stmt, 4))
        let oxford = sqlite3_column_int(stmt, 5) > 0
        let tagStr = columnText(stmt, 6) ?? ""
        let tags = tagStr.split(separator: " ").map(String.init)

        return LocalDictEntry(
            query: query,
            word: displayWord,
            lemmaOf: lemmaOf,
            formLabel: formLabel,
            phonetic: phonetic,
            translation: translation,
            definition: definition,
            collins: collins,
            oxford: oxford,
            tags: tags,
            isPhrase: false
        )
    }

    private func fetchPhraseLocked(
        db: OpaquePointer,
        key: String,
        query: String,
        lemmaOf: String?
    ) -> LocalDictEntry? {
        var stmt: OpaquePointer?
        let sql = "SELECT display_phrase, phonetic, translation, definition FROM phrases WHERE phrase = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        return LocalDictEntry(
            query: query,
            word: columnText(stmt, 0) ?? key,
            lemmaOf: lemmaOf,
            formLabel: lemmaOf == nil ? nil : "短语原型",
            phonetic: columnText(stmt, 1) ?? "",
            translation: columnText(stmt, 2) ?? "",
            definition: columnText(stmt, 3) ?? "",
            collins: 0,
            oxford: false,
            tags: ["短语"],
            isPhrase: true
        )
    }

    private func fetchLemmaLocked(db: OpaquePointer, inflected: String) -> (String, String)? {
        var stmt: OpaquePointer?
        let sql = "SELECT base_word, form_type FROM lemmas WHERE inflected = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, inflected, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let base = columnText(stmt, 0) else { return nil }
        return (base, columnText(stmt, 1) ?? "")
    }

    private func nlLemmatize(_ word: String) -> String? {
        guard !word.isEmpty, !word.contains("-") else { return nil }
        let fullRange = word.startIndex..<word.endIndex
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = word
        tagger.setLanguage(.english, range: fullRange)
        let (tag, tokenRange) = tagger.tag(at: word.startIndex, unit: .word, scheme: .lemma)
        guard tokenRange == fullRange else { return nil }
        return tag?.rawValue.lowercased()
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cStr)
    }

    private func formTypeDisplay(_ code: String) -> String {
        switch code {
        case "p": return "过去式"
        case "d": return "过去分词"
        case "i": return "现在分词"
        case "3": return "第三人称单数"
        case "r": return "比较级"
        case "t": return "最高级"
        case "s": return "复数"
        default: return "词形还原"
        }
    }

    private func findNSRange(of phrase: String, in nsText: NSString, hintCharStart: Int) -> NSRange? {
        guard !phrase.isEmpty else { return nil }
        let searchRange = NSRange(location: 0, length: nsText.length)
        let found = nsText.range(of: phrase, options: [.caseInsensitive], range: searchRange)
        if found.location != NSNotFound {
            return found
        }
        return nil
    }

    // MARK: - Shared Formatting, Stub Inflection Enrichment & Surface Candidate Expansion

    /// Formats raw ECDICT / WordNet English POS prefixes consistently across all detail & quick-lookup sheets.
    public static func formatEnglishDefinitions(_ raw: String) -> [String] {
        raw.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { line in
                if line.hasPrefix("s. ") { return "adj. " + line.dropFirst(3) }
                if line.hasPrefix("s ") { return "adj. " + line.dropFirst(2) }
                if line.hasPrefix("a. ") { return "adj. " + line.dropFirst(3) }
                if line.hasPrefix("a ") { return "adj. " + line.dropFirst(2) }
                if line.hasPrefix("r. ") { return "adv. " + line.dropFirst(3) }
                if line.hasPrefix("r ") { return "adv. " + line.dropFirst(2) }
                if line.hasPrefix("n ") { return "n. " + line.dropFirst(2) }
                if line.hasPrefix("v ") { return "v. " + line.dropFirst(2) }
                return line
            }
    }

    private static let pureStubRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "^(?:[A-Za-z0-9'\\- ]+\\s*的\\s*(?:过去式|过去时|过去分词|现在分词|复数|第三人称|比较级|最高级|所有格|原形|原型|变形)(?:和|及|或|形式|现在式|单数|\\s|过去分词|过去式)*|[（(][A-Za-z0-9'\\- ]+\\s*的\\s*(?:过去式|过去时|过去分词|现在分词|复数|第三人称|比较级|最高级)[^）)]*[）)])$"
    )

    private static let inlineParentheticalStubRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\s*[（(]\\s*[A-Za-z0-9'\\- ]+\\s*的\\s*(?:过去式|过去时|过去分词|现在分词|复数|第三人称|比较级|最高级|所有格|原形|原型|变形)[^）)]*[）)]"
    )

    /// Returns true when an ECDICT translation string is empty or purely an inflection cross-reference stub (e.g. `"go的过去式"`).
    public static func isPureInflectionStub(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lines = trimmed
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count == 1, let single = lines.first else { return false }
        guard let regex = pureStubRegex else { return false }
        let ns = single as NSString
        return regex.firstMatch(in: single, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Strips inline parenthetical inflection cross-references (e.g. `"( boil的第三人称单数 )"`) and trailing pure-stub lines.
    public static func stripRedundantInflectionCrossRefs(_ raw: String) -> String {
        let lines = raw.components(separatedBy: "\n")
        var cleanedLines: [String] = []
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || isPureInflectionStub(trimmed) {
                continue
            }
            var line = trimmed
            if let regex = inlineParentheticalStubRegex {
                let ns = line as NSString
                line = regex.stringByReplacingMatches(
                    in: line,
                    range: NSRange(location: 0, length: ns.length),
                    withTemplate: ""
                )
                .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !line.isEmpty && !isPureInflectionStub(line) {
                cleanedLines.append(line)
            }
        }
        return cleanedLines.joined(separator: "\n")
    }

    private static func mergeUniqueTags(_ primary: [String], _ secondary: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for t in primary + secondary {
            let low = t.lowercased()
            if !low.isEmpty && seen.insert(low).inserted {
                out.append(t)
            }
        }
        return out
    }

    private static func hasVerbPOSPrefix(_ translation: String) -> Bool {
        for line in translation.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces).lowercased()
            if t.hasPrefix("v.") || t.hasPrefix("vt.") || t.hasPrefix("vi.") || t.hasPrefix("v ") {
                return true
            }
        }
        return false
    }

    private func enrichDirectEntryLocked(
        db: OpaquePointer,
        direct: LocalDictEntry,
        cleaned: String,
        query: String
    ) -> LocalDictEntry {
        guard let (base, ftype) = fetchLemmaLocked(db: db, inflected: cleaned),
              base != cleaned,
              let baseEntry = fetchEntryLocked(db: db, key: base, query: query, lemmaOf: base, formLabel: formTypeDisplay(ftype))
        else {
            return direct
        }

        let resolvedFormLabel = formTypeDisplay(ftype)
        let mergedPhonetic = direct.phonetic.isEmpty ? baseEntry.phonetic : direct.phonetic

        // 1. Pure cross-reference stub (e.g. "went" -> "go的过去式", "took" -> "take的过去式")
        if Self.isPureInflectionStub(direct.translation) {
            return LocalDictEntry(
                query: query,
                word: direct.word,
                lemmaOf: base,
                formLabel: resolvedFormLabel,
                phonetic: mergedPhonetic,
                translation: baseEntry.translation,
                definition: !baseEntry.definition.isEmpty ? baseEntry.definition : direct.definition,
                collins: max(direct.collins, baseEntry.collins),
                oxford: direct.oxford || baseEntry.oxford,
                tags: Self.mergeUniqueTags(direct.tags, baseEntry.tags),
                isPhrase: false
            )
        }

        // 2. Unranked inflected entry (e.g. "boils", "memorizing", "resonated", "studies")
        if direct.collins == 0 && !direct.oxford {
            var cleanedTrans = Self.stripRedundantInflectionCrossRefs(direct.translation)
            let isVerbInflection = (ftype == "p" || ftype == "d" || ftype == "i" || ftype == "3")
            if isVerbInflection && !Self.hasVerbPOSPrefix(cleanedTrans) && Self.hasVerbPOSPrefix(baseEntry.translation) {
                let baseClean = Self.stripRedundantInflectionCrossRefs(baseEntry.translation)
                if !baseClean.isEmpty {
                    cleanedTrans = cleanedTrans.isEmpty ? baseClean : "\(baseClean)\n\(cleanedTrans)"
                }
            }
            if cleanedTrans.isEmpty {
                cleanedTrans = baseEntry.translation
            }
            return LocalDictEntry(
                query: query,
                word: direct.word,
                lemmaOf: base,
                formLabel: resolvedFormLabel,
                phonetic: mergedPhonetic,
                translation: cleanedTrans,
                definition: !direct.definition.isEmpty ? direct.definition : baseEntry.definition,
                collins: max(direct.collins, baseEntry.collins),
                oxford: direct.oxford || baseEntry.oxford,
                tags: Self.mergeUniqueTags(direct.tags, baseEntry.tags),
                isPhrase: false
            )
        }

        // 3. Ranked entry that also has an explicit inflection stub line (e.g. "gone", "done", "left", "found", "saw")
        if ftype != "lemma" && direct.translation.lowercased().contains("\(base)的") {
            let cleanedTrans = Self.stripRedundantInflectionCrossRefs(direct.translation)
            return LocalDictEntry(
                query: query,
                word: direct.word,
                lemmaOf: base,
                formLabel: resolvedFormLabel,
                phonetic: mergedPhonetic,
                translation: cleanedTrans.isEmpty ? direct.translation : cleanedTrans,
                definition: direct.definition,
                collins: direct.collins,
                oxford: direct.oxford,
                tags: direct.tags,
                isPhrase: false
            )
        }

        return direct
    }

    private func resolveHyphenatedCompoundLocked(
        db: OpaquePointer,
        cleaned: String,
        query: String
    ) -> LocalDictEntry? {
        let parts = cleaned.split(separator: "-").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 2 else { return nil }

        // 1. Space-separated phrase lookup (e.g. "rule-of-thumb" -> "rule of thumb", "burn-out" -> "burn out")
        let spaceKey = parts.joined(separator: " ")
        if let phraseHit = fetchPhraseLocked(db: db, key: spaceKey, query: query, lemmaOf: spaceKey) {
            return phraseHit
        }
        if let (firstBase, _) = fetchLemmaLocked(db: db, inflected: parts[0]), firstBase != parts[0] {
            let lemmaSpaceKey = ([firstBase] + parts.dropFirst()).joined(separator: " ")
            if let phraseHit = fetchPhraseLocked(db: db, key: lemmaSpaceKey, query: query, lemmaOf: lemmaSpaceKey) {
                return phraseHit
            }
        }

        // 2. Component synthesis for productive English compounds (e.g. "high-agency", "self-aware", "high-signal")
        guard parts.count <= 3, parts.allSatisfy({ $0.count >= 2 }) else { return nil }
        var componentEntries: [LocalDictEntry] = []
        for part in parts {
            if let direct = fetchEntryLocked(db: db, key: part, query: part, lemmaOf: nil, formLabel: nil) {
                componentEntries.append(enrichDirectEntryLocked(db: db, direct: direct, cleaned: part, query: part))
            } else if let (base, ftype) = fetchLemmaLocked(db: db, inflected: part),
                      let baseEntry = fetchEntryLocked(db: db, key: base, query: part, lemmaOf: base, formLabel: formTypeDisplay(ftype)) {
                componentEntries.append(baseEntry)
            } else {
                return nil
            }
        }

        return Self.synthesizeHyphenatedCompound(cleaned: cleaned, query: query, components: componentEntries)
    }

    public static func synthesizeHyphenatedCompound(
        cleaned: String,
        query: String,
        components: [LocalDictEntry]
    ) -> LocalDictEntry? {
        guard components.count >= 2 else { return nil }
        let componentSummaries = components.map { comp -> String in
            let brief = conciseComponentGloss(comp.translation)
            return "\(comp.word)（\(brief)）"
        }
        let phonetics = components.map(\.phonetic)
        let joinedPhonetic = phonetics.allSatisfy({ !$0.isEmpty }) ? phonetics.joined(separator: "-") : ""
        let defs = components.compactMap { entry -> String? in
            guard let first = formatEnglishDefinitions(entry.definition).first else { return nil }
            return "\(entry.word): \(first)"
        }

        return LocalDictEntry(
            query: query,
            word: cleaned,
            lemmaOf: nil,
            formLabel: "复合词",
            phonetic: joinedPhonetic,
            translation: "复合词：" + componentSummaries.joined(separator: " + "),
            definition: defs.joined(separator: "\n"),
            collins: 0,
            oxford: false,
            tags: ["复合词"],
            isPhrase: false
        )
    }

    private static func conciseComponentGloss(_ rawTranslation: String) -> String {
        let firstLine = rawTranslation
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty && !$0.hasPrefix("[") }) ?? rawTranslation
        let strippedPOS = firstLine.replacingOccurrences(
            of: "^[A-Za-z]+\\.\\s*",
            with: "",
            options: .regularExpression
        )
        let segments = strippedPOS
            .components(separatedBy: CharacterSet(charactersIn: "，,；;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return segments.prefix(2).joined(separator: "，")
    }

    private func fetchExchangeFormsLocked(db: OpaquePointer, word: String) -> (roots: [String], inflections: [String]) {
        var stmt: OpaquePointer?
        let sql = "SELECT exchange FROM entries WHERE word = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return ([], []) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, word, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let raw = columnText(stmt, 0), !raw.isEmpty else {
            return ([], [])
        }
        var roots: [String] = []
        var infs: [String] = []
        for pair in raw.split(separator: "/") {
            let kv = pair.split(separator: ":", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            let code = kv[0]
            let val = kv[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !val.isEmpty else { continue }
            if code == "0" {
                roots.append(val)
            } else if code != "1" {
                infs.append(val)
            }
        }
        return (roots, infs)
    }

    /// Fast O(1) B-tree / in-memory surface-form candidate expander (covers both regular & irregular inflections like `"went"` <-> `"go"` and `"boil down to"` <-> `"boils down to"`).
    public func surfaceFormCandidates(for rawTerm: String) -> [String] {
        let clean = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        let norm = clean
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()

        if norm.contains(" ") {
            let parts = norm.split(separator: " ").map(String.init)
            guard let first = parts.first, parts.count >= 2 else { return [clean] }
            let tail = parts.dropFirst().joined(separator: " ")
            let headForms = singleWordSurfaceFormsFast(first)
            var cands: Set<String> = [clean, norm]
            for form in headForms {
                cands.insert("\(form) \(tail)")
            }
            return cands.sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0 < $1
            }
        }

        var forms = singleWordSurfaceFormsFast(norm)
        forms.insert(clean)
        return forms.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0 < $1
        }
    }

    private func singleWordSurfaceFormsFast(_ word: String) -> Set<String> {
        var roots: Set<String> = [word]
        var out: Set<String> = [word]

        lock.lock()
        if lemmaMemoryIndexLoaded {
            if let base = baseByInflected[word] {
                roots.insert(base)
            }
            for cand in Self.regularCandidateStems(for: word) where inflectionsByBase[cand] != nil {
                roots.insert(cand)
            }
            for r in roots {
                out.insert(r)
                if let infs = inflectionsByBase[r] {
                    for inf in infs { out.insert(inf) }
                }
            }
        } else if let db {
            if let (base, _) = fetchLemmaLocked(db: db, inflected: word) {
                roots.insert(base)
            }
            let directEx = fetchExchangeFormsLocked(db: db, word: word)
            for r in directEx.roots { roots.insert(r) }
            for inf in directEx.inflections { out.insert(inf) }
            for cand in Self.regularCandidateStems(for: word) {
                if fetchEntryLocked(db: db, key: cand, query: cand, lemmaOf: nil, formLabel: nil) != nil {
                    roots.insert(cand)
                }
            }
            for r in roots {
                out.insert(r)
                let rootEx = fetchExchangeFormsLocked(db: db, word: r)
                for inf in rootEx.inflections { out.insert(inf) }
            }
        }
        lock.unlock()

        for r in roots {
            for reg in Self.regularWordInflections(for: r) {
                out.insert(reg)
            }
        }
        return out
    }
}
