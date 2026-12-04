import Foundation

/// Normalized bounding-box line produced by on-device Vision text recognition (`topY` increases downward `0...1`).
public struct OCRRecognizedLine: Equatable, Sendable {
    public let text: String
    public let minX: Double
    public let maxX: Double
    public let topY: Double
    public let height: Double

    public init(text: String, minX: Double = 0, maxX: Double = 1, topY: Double = 0, height: Double = 0.03) {
        self.text = text
        self.minX = minX
        self.maxX = maxX
        self.topY = topY
        self.height = height
    }
}

/// Pure Swift 6 English editorial OCR post-processor.
/// Repairs end-of-line hyphenation (`ex-\nample` -> `example`), preserves compound hyphens (`high-\nagency` -> `high-agency`),
/// strips isolated page-number noise, merges intra-paragraph hard line wraps, and preserves paragraph breaks across pages.
public enum OCRTextPostProcessor {
    private static let preservedCompoundPrefixes: Set<String> = [
        "self", "well", "high", "low", "non", "all", "half", "full", "part",
        "cross", "multi", "inter", "intra", "counter", "co", "ex", "re",
        "pre", "post", "anti", "pro", "ultra", "semi", "sub", "mid",
        "long", "short", "real", "open", "closed", "user", "first", "second",
        "third", "one", "two", "three", "four", "five", "ten", "state", "world",
    ]

    /// Cleans spatially observed OCR lines from multiple scanned pages into publication-clean paragraphs separated by `\n\n`.
    public static func cleanPages(
        _ pages: [[OCRRecognizedLine]],
        isKnownWord: ((String) -> Bool)? = nil
    ) -> String {
        var pageOutputs: [String] = []
        for rawPage in pages {
            let sorted = rawPage
                .map { line in
                    OCRRecognizedLine(
                        text: normalizeLigaturesAndWhitespace(line.text),
                        minX: line.minX,
                        maxX: line.maxX,
                        topY: line.topY,
                        height: max(0.008, line.height)
                    )
                }
                .filter { !$0.text.isEmpty }
                .sorted { a, b in
                    if abs(a.topY - b.topY) > max(a.height, b.height) * 0.45 {
                        return a.topY < b.topY
                    }
                    return a.minX < b.minX
                }

            let withoutNoise = stripHeaderFooterPageNumbers(sorted)
            guard !withoutNoise.isEmpty else { continue }

            let heights = withoutNoise.map(\.height).sorted()
            let medianHeight = heights[heights.count / 2]
            let leftEdges = withoutNoise.map(\.minX).sorted()
            let baselineLeftX = leftEdges[leftEdges.count / 4]
            let rightEdges = withoutNoise.map(\.maxX).sorted()
            let baselineRightX = rightEdges[max(0, (rightEdges.count * 3) / 4)]

            var paragraphs: [[String]] = []
            var currentLines: [String] = []

            for (idx, line) in withoutNoise.enumerated() {
                if idx == 0 {
                    currentLines.append(line.text)
                    continue
                }
                let prev = withoutNoise[idx - 1]
                let prevBottom = prev.topY + prev.height
                let verticalGap = max(0, line.topY - prevBottom)

                let largeGap = verticalGap > medianHeight * 0.85
                let indentedNewPara = endsWithSentenceStop(prev.text)
                    && (line.minX - baselineLeftX > 0.032)
                    && startsWithParagraphStarter(line.text)
                let shortPrevLine = endsWithSentenceStop(prev.text)
                    && (baselineRightX - prev.maxX > 0.17)
                    && startsWithParagraphStarter(line.text)

                if largeGap || indentedNewPara || shortPrevLine {
                    if !currentLines.isEmpty {
                        paragraphs.append(currentLines)
                    }
                    currentLines = [line.text]
                } else {
                    currentLines.append(line.text)
                }
            }
            if !currentLines.isEmpty {
                paragraphs.append(currentLines)
            }

            let joinedParas = paragraphs
                .map { joinWrappedLines($0, isKnownWord: isKnownWord) }
                .filter { !$0.isEmpty }
            if !joinedParas.isEmpty {
                pageOutputs.append(joinedParas.joined(separator: "\n\n"))
            }
        }
        return mergeCrossPageContinuation(pageOutputs, isKnownWord: isKnownWord)
    }

    /// Cleans plain string pages (e.g. unit tests or pasted multi-page OCR dumps) preserving blank-line paragraphs.
    public static func cleanPlainTextPages(
        _ rawPages: [String],
        isKnownWord: ((String) -> Bool)? = nil
    ) -> String {
        var pageOutputs: [String] = []
        for page in rawPages {
            let rawLines = page
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
                .map { normalizeLigaturesAndWhitespace($0) }

            // Strip leading/trailing isolated page numbers while keeping interior blank lines intact
            var start = 0
            var end = rawLines.count - 1
            while start <= end {
                let t = rawLines[start]
                if t.isEmpty || isIsolatedPageNumberNoise(t) {
                    start += 1
                } else {
                    break
                }
            }
            while end >= start {
                let t = rawLines[end]
                if t.isEmpty || isIsolatedPageNumberNoise(t) {
                    end -= 1
                } else {
                    break
                }
            }
            guard start <= end else { continue }

            var paragraphs: [[String]] = []
            var current: [String] = []
            for idx in start...end {
                let line = rawLines[idx]
                if line.isEmpty {
                    if !current.isEmpty {
                        paragraphs.append(current)
                        current = []
                    }
                } else if !isIsolatedPageNumberNoise(line) {
                    current.append(line)
                }
            }
            if !current.isEmpty {
                paragraphs.append(current)
            }

            let cleanedParas = paragraphs
                .map { joinWrappedLines($0, isKnownWord: isKnownWord) }
                .filter { !$0.isEmpty }
            if !cleanedParas.isEmpty {
                pageOutputs.append(cleanedParas.joined(separator: "\n\n"))
            }
        }
        return mergeCrossPageContinuation(pageOutputs, isKnownWord: isKnownWord)
    }

    /// Joins wrapped lines inside a single paragraph while smartly resolving end-of-line hyphenation.
    public static func joinWrappedLines(
        _ lines: [String],
        isKnownWord: ((String) -> Bool)? = nil
    ) -> String {
        guard var acc = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines), !lines.isEmpty else {
            return ""
        }
        for nextRaw in lines.dropFirst() {
            let next = nextRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !next.isEmpty else { continue }
            acc = joinAdjacentLinePair(acc, next, isKnownWord: isKnownWord)
        }
        return acc.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isIsolatedPageNumberNoise(_ rawLine: String) -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }
        let patterns = [
            "^[-–—|\\[\\(]*\\s*\\d{1,4}\\s*[-–—|\\]\\)]*$",
            "^(?i:page|p\\.|pg\\.)\\s*\\d{1,4}(?:\\s*(?:/|of)\\s*\\d{1,4})?$",
            "^\\d{1,4}\\s*/\\s*\\d{1,4}$",
            "^[ivxlcdmIVXLCDM]{1,6}$",
        ]
        for pat in patterns {
            if trimmed.range(of: pat, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Internal Helpers

    private static func stripHeaderFooterPageNumbers(_ lines: [OCRRecognizedLine]) -> [OCRRecognizedLine] {
        guard !lines.isEmpty else { return [] }
        var slice = lines
        if let first = slice.first, isIsolatedPageNumberNoise(first.text) {
            slice.removeFirst()
        }
        if let last = slice.last, isIsolatedPageNumberNoise(last.text) {
            slice.removeLast()
        }
        return slice.filter { !isIsolatedPageNumberNoise($0.text) }
    }

    private static func joinAdjacentLinePair(
        _ left: String,
        _ right: String,
        isKnownWord: ((String) -> Bool)?
    ) -> String {
        // Detect trailing `<word>-` at end of `left` and leading `<lowercaseWord>` at start of `right`
        if (left.hasSuffix("-") || left.hasSuffix("\u{00AD}")), !left.hasSuffix("--"), !left.hasSuffix(" -") {
            let withoutHyphen = String(left.dropLast())
            let leftPrefixWord = trailingASCIIWord(in: withoutHyphen)
            let (rightFirstWord, rightRemainder) = leadingASCIIWordAndRest(in: right)

            if leftPrefixWord.count >= 2,
               rightFirstWord.count >= 2,
               let firstChar = rightFirstWord.first,
               firstChar.isLowercase {
                let lowerLeft = leftPrefixWord.lowercased()
                let lowerRight = rightFirstWord.lowercased()
                let mergedWord = lowerLeft + lowerRight

                let shouldKeepHyphen: Bool = {
                    if let check = isKnownWord {
                        if check(mergedWord) {
                            return false
                        }
                        if preservedCompoundPrefixes.contains(lowerLeft) && check(lowerRight) {
                            return true
                        }
                        return false
                    }
                    // Pure heuristic when no dictionary closure is passed:
                    // `ex-` before `ample`/`tra`/`plain` is a broken word unless followed by a standalone noun like `president`/`wife`,
                    // while `high-agency`, `self-aware`, `well-known` keep their compound hyphen.
                    if lowerLeft == "ex" {
                        return false
                    }
                    return preservedCompoundPrefixes.contains(lowerLeft) && lowerRight.count >= 4
                }()

                if shouldKeepHyphen {
                    return withoutHyphen + "-" + rightFirstWord + rightRemainder
                } else {
                    return withoutHyphen + rightFirstWord + rightRemainder
                }
            }
        }
        return left + " " + right
    }

    private static func mergeCrossPageContinuation(
        _ pageBlocks: [String],
        isKnownWord: ((String) -> Bool)?
    ) -> String {
        guard var combined = pageBlocks.first else { return "" }
        for nextPage in pageBlocks.dropFirst() {
            let trimmedLeft = combined.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRight = nextPage.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRight.isEmpty else { continue }
            if !endsWithSentenceStop(trimmedLeft),
               let firstChar = trimmedRight.first,
               (firstChar.isLowercase || trimmedLeft.hasSuffix("-")) {
                combined = joinAdjacentLinePair(trimmedLeft, trimmedRight, isKnownWord: isKnownWord)
            } else {
                combined = trimmedLeft + "\n\n" + trimmedRight
            }
        }
        return combined
    }

    private static func normalizeLigaturesAndWhitespace(_ raw: String) -> String {
        raw.replacingOccurrences(of: "ﬁ", with: "fi")
            .replacingOccurrences(of: "ﬂ", with: "fl")
            .replacingOccurrences(of: "ﬀ", with: "ff")
            .replacingOccurrences(of: "ﬃ", with: "ffi")
            .replacingOccurrences(of: "ﬄ", with: "ffl")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func endsWithSentenceStop(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’) ]"))
        guard let last = trimmed.last else { return false }
        return last == "." || last == "!" || last == "?" || last == ":"
    }

    private static func startsWithParagraphStarter(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“‘( ["))
        guard let first = trimmed.first else { return false }
        return first.isUppercase || first.isNumber
    }

    private static func trailingASCIIWord(in text: String) -> String {
        var chars: [Character] = []
        for ch in text.reversed() {
            if ch.isASCII && ch.isLetter {
                chars.append(ch)
            } else {
                break
            }
        }
        return String(chars.reversed())
    }

    private static func leadingASCIIWordAndRest(in text: String) -> (String, String) {
        var idx = text.startIndex
        while idx < text.endIndex, text[idx].isASCII, text[idx].isLetter {
            idx = text.index(after: idx)
        }
        return (String(text[..<idx]), String(text[idx...]))
    }

    // MARK: - Standalone Heading Inference & De-duplication

    /// Infers a clean article title from imported/OCR text and detects whether the first block is a standalone heading
    /// (`<= 11` words, no sentence-terminal `.`/`?`/`!`, followed by `\n\n` and further paragraphs).
    public static func inferTitleAndStandaloneHeading(
        from rawBody: String
    ) -> (inferredTitle: String, standaloneHeading: String?)? {
        let normalized = rawBody
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        let lines = normalized.components(separatedBy: "\n")
        guard let firstNonEmptyRaw = lines.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }
        let firstLine = firstNonEmptyRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = firstLine.split(whereSeparator: \.isWhitespace)

        if words.count <= 11 {
            let candidateTitle = String(firstLine.prefix(96))
            let trimmedPunct = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’) ]"))
            let hasSentenceTerminalPunct = trimmedPunct.last.map {
                [".", "?", "!", "。", "？", "！", ";", "；"].contains($0)
            } ?? false

            var standalone: String? = nil
            if !hasSentenceTerminalPunct, let splitRange = normalized.range(of: "\n\n") {
                let firstBlock = normalized[..<splitRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                let remainder = normalized[splitRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if firstBlock == firstLine && !remainder.isEmpty {
                    standalone = candidateTitle
                }
            }
            return (inferredTitle: candidateTitle, standaloneHeading: standalone)
        } else {
            return (inferredTitle: words.prefix(8).joined(separator: " ") + "…", standaloneHeading: nil)
        }
    }

    /// Strips a leading standalone heading line from `rawBody` on import when `finalTitle` still matches `inferredHeading`,
    /// preventing Paragraph 01 in `ReaderView` from duplicating the 26pt article header right above it.
    public static func stripLeadingInferredHeading(
        from rawBody: String,
        finalTitle: String,
        inferredHeading: String?
    ) -> String {
        let normalized = rawBody
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = finalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let heading = inferredHeading?.trimmingCharacters(in: .whitespacesAndNewlines),
              !heading.isEmpty,
              cleanTitle.caseInsensitiveCompare(heading) == .orderedSame,
              let splitRange = normalized.range(of: "\n\n")
        else {
            return normalized
        }

        let firstBlock = normalized[..<splitRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let remainder = normalized[splitRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if firstBlock.caseInsensitiveCompare(heading) == .orderedSame && !remainder.isEmpty {
            return remainder
        }
        return normalized
    }
}
