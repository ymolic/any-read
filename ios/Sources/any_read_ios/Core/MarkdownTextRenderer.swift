import SwiftUI

// MARK: - Block & Inline CJK-Aware, Streaming-Safe Markdown Renderer (iOS 15+)

public enum MarkdownBlock: Identifiable, Equatable, Sendable {
    case heading(id: Int, level: Int, text: String)
    case numberedItem(id: Int, number: String, text: String)
    case bulletItem(id: Int, indent: Int, text: String)
    case quote(id: Int, text: String)
    case divider(id: Int)
    case paragraph(id: Int, text: String)

    public var id: Int {
        switch self {
        case .heading(let id, _, _): return id
        case .numberedItem(let id, _, _): return id
        case .bulletItem(let id, _, _): return id
        case .quote(let id, _): return id
        case .divider(let id): return id
        case .paragraph(let id, _): return id
        }
    }
}

public enum MarkdownInlineToken: Equatable, Sendable {
    case plain(String)
    case bold(String)
    case italic(String)
    case boldItalic(String)
    case code(String)
}

public enum MarkdownParser {
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedCompletedPrefix: String = ""
    nonisolated(unsafe) private static var cachedCompletedBlocks: [MarkdownBlock] = []

    public static func parseBlocks(_ raw: String) -> [MarkdownBlock] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty else { return [] }

        // Incremental prefix fast-path for streaming Markdown: reuse parsed blocks up to the last newline
        if let lastNewline = normalized.lastIndex(of: "\n") {
            let completedPrefix = String(normalized[...lastNewline])
            let trailingLine = String(normalized[normalized.index(after: lastNewline)...])

            cacheLock.lock()
            let exactHit = (completedPrefix == cachedCompletedPrefix)
            let extendsCached = !exactHit && !cachedCompletedPrefix.isEmpty && completedPrefix.hasPrefix(cachedCompletedPrefix)
            let priorPrefix = cachedCompletedPrefix
            let priorBlocks = cachedCompletedBlocks
            cacheLock.unlock()

            let prefixBlocks: [MarkdownBlock]
            if exactHit {
                prefixBlocks = priorBlocks
            } else if extendsCached {
                let deltaSub = String(completedPrefix.dropFirst(priorPrefix.count))
                let deltaBlocks = parseLines(deltaSub.components(separatedBy: "\n"), startId: priorBlocks.count)
                let combined = priorBlocks + deltaBlocks
                cacheLock.lock()
                cachedCompletedPrefix = completedPrefix
                cachedCompletedBlocks = combined
                cacheLock.unlock()
                prefixBlocks = combined
            } else {
                let built = parseLines(completedPrefix.components(separatedBy: "\n"), startId: 0)
                cacheLock.lock()
                cachedCompletedPrefix = completedPrefix
                cachedCompletedBlocks = built
                cacheLock.unlock()
                prefixBlocks = built
            }

            if trailingLine.trimmingCharacters(in: .whitespaces).isEmpty {
                return prefixBlocks
            }
            return prefixBlocks + parseLines([trailingLine], startId: prefixBlocks.count)
        }

        return parseLines(normalized.components(separatedBy: "\n"), startId: 0)
    }

    private static func parseLines(_ lines: [String], startId: Int) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var nextId = startId

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            // Horizontal rule (--- / *** / ___)
            if trimmed.count >= 3,
               trimmed.allSatisfy({ $0 == "-" || $0 == "*" || $0 == "_" || $0 == " " }),
               trimmed.filter({ $0 != " " }).count >= 3 {
                blocks.append(.divider(id: nextId))
                nextId += 1
                continue
            }

            // Headings (# .. ####)
            if let (level, body) = parseHeading(trimmed) {
                blocks.append(.heading(id: nextId, level: level, text: body))
                nextId += 1
                continue
            }

            // Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                let body = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !body.isEmpty {
                    blocks.append(.quote(id: nextId, text: body))
                    nextId += 1
                }
                continue
            }

            // Numbered item: "1. ...", "2) ...", "1、"
            if let (num, body) = parseNumberedItem(trimmed) {
                blocks.append(.numberedItem(id: nextId, number: num, text: body))
                nextId += 1
                continue
            }

            // Bullet item: "- ...", "* ...", "• ...", with optional leading indent
            if let (indent, body) = parseBulletItem(rawLine) {
                blocks.append(.bulletItem(id: nextId, indent: indent, text: body))
                nextId += 1
                continue
            }

            blocks.append(.paragraph(id: nextId, text: trimmed))
            nextId += 1
        }
        return blocks
    }

    /// CJK-aware, streaming-safe inline Markdown tokenizer.
    /// Properly handles `*delay*（延迟）`, `**语境释义**：`, `` `code` ``, and unclosed tokens mid-stream.
    public static func parseInline(_ text: String, streamingSafe: Bool = true) -> [MarkdownInlineToken] {
        let chars = Array(text)
        let n = chars.count
        var i = 0
        var tokens: [MarkdownInlineToken] = []
        var buffer = ""

        func flushPlain() {
            if !buffer.isEmpty {
                tokens.append(.plain(buffer))
                buffer = ""
            }
        }

        while i < n {
            // Inline code: `...`
            if chars[i] == "`" {
                if let close = findNext(char: "`", in: chars, from: i + 1) {
                    flushPlain()
                    let inner = String(chars[(i + 1)..<close])
                    if !inner.isEmpty { tokens.append(.code(inner)) }
                    i = close + 1
                    continue
                } else if streamingSafe {
                    flushPlain()
                    let rest = String(chars[(i + 1)..<n])
                    if !rest.isEmpty { tokens.append(.code(rest)) }
                    break
                }
            }

            // Bold-italic: ***...***
            if i + 2 < n, chars[i] == "*", chars[i + 1] == "*", chars[i + 2] == "*" {
                if let close = findSequence(["*", "*", "*"], in: chars, from: i + 3) {
                    flushPlain()
                    let inner = String(chars[(i + 3)..<close])
                    if !inner.isEmpty { tokens.append(.boldItalic(inner)) }
                    i = close + 3
                    continue
                } else if streamingSafe {
                    flushPlain()
                    let rest = String(chars[(i + 3)..<n]).replacingOccurrences(of: "*", with: "")
                    if !rest.isEmpty { tokens.append(.boldItalic(rest)) }
                    break
                }
            }

            // Bold: **...** or __...__
            if i + 1 < n, (chars[i] == "*" && chars[i + 1] == "*") || (chars[i] == "_" && chars[i + 1] == "_") {
                let delim = chars[i]
                if let close = findSequence([delim, delim], in: chars, from: i + 2) {
                    let inner = String(chars[(i + 2)..<close])
                    if !inner.isEmpty {
                        flushPlain()
                        tokens.append(.bold(inner))
                        i = close + 2
                        continue
                    }
                } else if streamingSafe {
                    let rest = String(chars[(i + 2)..<n])
                    if !rest.isEmpty {
                        flushPlain()
                        let cleaned = rest.hasSuffix(String(delim)) ? String(rest.dropLast()) : rest
                        if !cleaned.isEmpty { tokens.append(.bold(cleaned)) }
                        break
                    }
                }
            }

            // Italic: *...* (single asterisk, not followed by whitespace)
            if chars[i] == "*", i + 1 < n, chars[i + 1] != " ", chars[i + 1] != "*" {
                if let close = findSingleDelimiter("*", in: chars, from: i + 1) {
                    let inner = String(chars[(i + 1)..<close])
                    if !inner.isEmpty && !inner.hasSuffix(" ") {
                        flushPlain()
                        tokens.append(.italic(inner))
                        i = close + 1
                        continue
                    }
                } else if streamingSafe {
                    let rest = String(chars[(i + 1)..<n])
                    if !rest.isEmpty && rest.count <= 48 {
                        flushPlain()
                        tokens.append(.italic(rest))
                        break
                    }
                }
            }

            buffer.append(chars[i])
            i += 1
        }

        flushPlain()
        return tokens
    }

    private static func parseHeading(_ line: String) -> (Int, String)? {
        var count = 0
        for ch in line {
            if ch == "#" { count += 1 } else { break }
        }
        guard count >= 1, count <= 4 else { return nil }
        let rest = line.dropFirst(count)
        guard rest.first == " " else { return nil }
        let body = rest.trimmingCharacters(in: .whitespaces)
        return body.isEmpty ? nil : (count, body)
    }

    private static func parseNumberedItem(_ line: String) -> (String, String)? {
        var digits = ""
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isNumber, digits.count < 3 {
            digits.append(line[idx])
            idx = line.index(after: idx)
        }
        guard !digits.isEmpty, idx < line.endIndex else { return nil }
        let sep = line[idx]
        guard sep == "." || sep == ")" || sep == "、" else { return nil }
        let afterSep = line.index(after: idx)
        if sep == "." || sep == ")" {
            guard afterSep < line.endIndex, line[afterSep] == " " else { return nil }
        }
        let body = String(line[afterSep...]).trimmingCharacters(in: .whitespaces)
        return body.isEmpty ? nil : (digits, body)
    }

    private static func parseBulletItem(_ rawLine: String) -> (Int, String)? {
        var leadingSpaces = 0
        for ch in rawLine {
            if ch == " " { leadingSpaces += 1 }
            else if ch == "\t" { leadingSpaces += 2 }
            else { break }
        }
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return nil }
        let first = trimmed.first!
        let second = trimmed[trimmed.index(after: trimmed.startIndex)]
        if (first == "-" || first == "*" || first == "•") && second == " " {
            let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            return body.isEmpty ? nil : (min(2, leadingSpaces / 2), body)
        }
        return nil
    }

    private static func findNext(char: Character, in chars: [Character], from start: Int) -> Int? {
        guard start < chars.count else { return nil }
        for idx in start..<chars.count where chars[idx] == char {
            return idx
        }
        return nil
    }

    private static func findSequence(_ seq: [Character], in chars: [Character], from start: Int) -> Int? {
        let len = seq.count
        guard start + len <= chars.count else { return nil }
        for idx in start...(chars.count - len) {
            var matched = true
            for k in 0..<len where chars[idx + k] != seq[k] {
                matched = false
                break
            }
            if matched { return idx }
        }
        return nil
    }

    private static func findSingleDelimiter(_ delim: Character, in chars: [Character], from start: Int) -> Int? {
        guard start < chars.count else { return nil }
        for idx in start..<chars.count {
            if chars[idx] == delim {
                let prevSame = idx > start && chars[idx - 1] == delim
                let nextSame = idx + 1 < chars.count && chars[idx + 1] == delim
                if !prevSame && !nextSame {
                    return idx
                }
            }
        }
        return nil
    }
}

// MARK: - Editorial Rich Markdown SwiftUI View

public struct RichMarkdownView: View {
    public let markdown: String
    public let fontSize: CGFloat
    public let isStreaming: Bool

    @Environment(\.colorScheme) private var colorScheme

    public init(
        markdown: String,
        fontSize: CGFloat = 14.5,
        isStreaming: Bool = false
    ) {
        self.markdown = markdown
        self.fontSize = fontSize
        self.isStreaming = isStreaming
    }

    private var blocks: [MarkdownBlock] {
        MarkdownParser.parseBlocks(markdown)
    }

    private var colorTheme: ReaderColorTheme {
        ReadLibraryStore.shared.preferences.colorTheme
    }

    private var isDark: Bool {
        AppTheme.isDark(theme: colorTheme, scheme: colorScheme)
    }

    public var body: some View {
        let parsed = blocks
        let lastId = parsed.last?.id
        let dark = isDark
        let pillBg = AppTheme.pillUnselectedBackground(theme: colorTheme, scheme: colorScheme)
        let hairline = AppTheme.hairlineColor(theme: colorTheme, scheme: colorScheme)
        return VStack(alignment: .leading, spacing: 9) {
            ForEach(parsed) { block in
                EquatableView(
                    content: MarkdownBlockRowView(
                        block: block,
                        fontSize: fontSize,
                        isDark: dark,
                        isStreamingTail: isStreaming && block.id == lastId,
                        pillBackground: pillBg,
                        hairlineColor: hairline
                    )
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

private struct MarkdownBlockRowView: View, Equatable {
    let block: MarkdownBlock
    let fontSize: CGFloat
    let isDark: Bool
    let isStreamingTail: Bool
    let pillBackground: Color
    let hairlineColor: Color

    nonisolated static func == (lhs: MarkdownBlockRowView, rhs: MarkdownBlockRowView) -> Bool {
        lhs.block == rhs.block
            && lhs.fontSize == rhs.fontSize
            && lhs.isDark == rhs.isDark
            && lhs.isStreamingTail == rhs.isStreamingTail
    }

    var body: some View {
        switch block {
        case .heading(_, let level, let text):
            Text(buildAttributedString(from: text, baseSize: level <= 2 ? fontSize + 1.5 : fontSize + 0.5, baseWeight: .semibold))
                .lineSpacing(4)
                .foregroundStyle(.primary)
                .padding(.top, 4)

        case .numberedItem(_, let num, let text):
            HStack(alignment: .top, spacing: 9) {
                Text(num)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle()
                            .fill(pillBackground)
                    )
                    .padding(.top, 1.5)

                Text(buildAttributedString(from: text, baseSize: fontSize, baseWeight: .regular))
                    .lineSpacing(4.5)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

        case .bulletItem(_, let indent, let text):
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(Color.primary.opacity(isDark ? 0.45 : 0.35))
                    .frame(width: 4.5, height: 4.5)
                    .padding(.top, fontSize * 0.56)

                Text(buildAttributedString(from: text, baseSize: fontSize - 0.25, baseWeight: .regular))
                    .lineSpacing(4.5)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(indent) * 14 + 26)

        case .quote(_, let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.primary.opacity(0.22))
                    .frame(width: 2.5)

                Text(buildAttributedString(from: text, baseSize: fontSize - 0.5, baseWeight: .regular))
                    .lineSpacing(4)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 2)

        case .divider:
            Rectangle()
                .fill(hairlineColor)
                .frame(height: 0.5)
                .padding(.vertical, 3)

        case .paragraph(_, let text):
            Text(buildAttributedString(from: text, baseSize: fontSize, baseWeight: .regular))
                .lineSpacing(4.5)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func buildAttributedString(from text: String, baseSize: CGFloat, baseWeight: Font.Weight) -> AttributedString {
        let tokens = MarkdownParser.parseInline(text, streamingSafe: isStreamingTail)
        var result = AttributedString()
        let codeBg = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.06)

        for token in tokens {
            switch token {
            case .plain(let s):
                var part = AttributedString(s)
                part.font = .system(size: baseSize, weight: baseWeight)
                result.append(part)

            case .bold(let s):
                var part = AttributedString(s)
                part.font = .system(size: baseSize, weight: .semibold)
                part.foregroundColor = .primary
                result.append(part)

            case .italic(let s):
                var part = AttributedString(s)
                part.font = .system(size: baseSize, weight: .medium).italic()
                part.foregroundColor = isDark
                    ? Color(red: 0.96, green: 0.72, blue: 0.48)
                    : Color(red: 0.76, green: 0.39, blue: 0.12)
                result.append(part)

            case .boldItalic(let s):
                var part = AttributedString(s)
                part.font = .system(size: baseSize, weight: .semibold).italic()
                part.foregroundColor = .primary
                result.append(part)

            case .code(let s):
                var part = AttributedString(" \(s) ")
                part.font = .system(size: max(12, baseSize - 1.0), weight: .medium, design: .monospaced)
                part.backgroundColor = codeBg
                result.append(part)
            }
        }
        return result
    }
}

// MARK: - Responsive Wrapping Chip Flow Layout (iOS 16+ Native Layout with iOS 15 Fallback)

@available(iOS 16.0, *)
public struct FlowTagLayout: Layout {
    public var horizontalSpacing: CGFloat
    public var verticalSpacing: CGFloat

    public init(horizontalSpacing: CGFloat = 6, verticalSpacing: CGFloat = 6) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposedWidth = proposal.width ?? .infinity
        let limitWidth = proposedWidth.isFinite ? proposedWidth : 10_000
        var curX: CGFloat = 0
        var curY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if curX > 0 && curX + size.width > limitWidth {
                maxRowWidth = max(maxRowWidth, curX - horizontalSpacing)
                curX = 0
                curY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            curX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        if curX > 0 {
            maxRowWidth = max(maxRowWidth, curX - horizontalSpacing)
        }
        let finalWidth = proposedWidth.isFinite ? max(0, proposedWidth) : max(0, maxRowWidth)
        let finalHeight = max(0, curY + rowHeight)
        return CGSize(width: finalWidth, height: finalHeight)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var curX = bounds.minX
        var curY = bounds.minY
        var rowHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if curX > bounds.minX && curX + size.width > bounds.maxX + 0.5 {
                curX = bounds.minX
                curY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: curX, y: curY), proposal: ProposedViewSize(size))
            curX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

public struct AdaptiveTagFlow<Content: View>: View {
    public let spacing: CGFloat
    @ViewBuilder public let content: () -> Content

    public init(spacing: CGFloat = 6, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        if #available(iOS 16.0, *) {
            FlowTagLayout(horizontalSpacing: spacing, verticalSpacing: spacing) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: spacing) {
                    content()
                }
            }
        }
    }
}
