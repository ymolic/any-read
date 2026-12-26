import AnyDiagnostics
import SwiftUI
import UIKit

/// Interactive English text renderer powered by UIKit TextKit.
/// Supports crisp monochrome Apple HIG typography, subtle phrase dotted underlines,
/// cross-article vocabulary shading, and exact screen-space anchor rect reporting on tap
/// so the lookup popover appears directly adjacent to the tapped text without shifting scroll position.
public struct InteractiveEnglishTextView: UIViewRepresentable {
    public let sentences: [ArticleSentence]
    public let paragraph: ArticleParagraph
    public let paragraphIndex: Int
    public let phraseSpansBySentence: [String: [DetectedPhraseSpan]]
    public let activeSelection: LookupSelection?
    public let speakingSentenceId: String?
    public let activeVocabTerms: Set<String>
    public let highlightPhrases: Bool
    public let highlightVocab: Bool
    public let fontSize: CGFloat
    public let lineSpacing: CGFloat
    public let useSerifFont: Bool
    public let colorTheme: ReaderColorTheme
    public let colorScheme: ColorScheme
    public let onSelect: (LookupSelection) -> Void
    public let onTapSentenceForAudio: ((ArticleSentence) -> Void)?
    public let onResolveAnchorRect: (@MainActor (CGRect) -> Void)?

    public init(
        sentences: [ArticleSentence],
        paragraph: ArticleParagraph,
        paragraphIndex: Int,
        phraseSpansBySentence: [String: [DetectedPhraseSpan]],
        activeSelection: LookupSelection?,
        speakingSentenceId: String? = nil,
        activeVocabTerms: Set<String>,
        highlightPhrases: Bool,
        highlightVocab: Bool,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        useSerifFont: Bool,
        colorTheme: ReaderColorTheme,
        colorScheme: ColorScheme,
        onSelect: @escaping (LookupSelection) -> Void,
        onTapSentenceForAudio: ((ArticleSentence) -> Void)? = nil,
        onResolveAnchorRect: (@MainActor (CGRect) -> Void)? = nil
    ) {
        self.sentences = sentences
        self.paragraph = paragraph
        self.paragraphIndex = paragraphIndex
        self.phraseSpansBySentence = phraseSpansBySentence
        self.activeSelection = activeSelection
        self.speakingSentenceId = speakingSentenceId
        self.activeVocabTerms = activeVocabTerms
        self.highlightPhrases = highlightPhrases
        self.highlightVocab = highlightVocab
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.useSerifFont = useSerifFont
        self.colorTheme = colorTheme
        self.colorScheme = colorScheme
        self.onSelect = onSelect
        self.onTapSentenceForAudio = onTapSentenceForAudio
        self.onResolveAnchorRect = onResolveAnchorRect
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> SelfSizingTextView {
        let tv: SelfSizingTextView
        if #available(iOS 16.0, *) {
            tv = SelfSizingTextView(usingTextLayoutManager: false)
        } else {
            tv = SelfSizingTextView()
        }
        tv.isEditable = false
        tv.isSelectable = false
        tv.isScrollEnabled = false
        tv.clipsToBounds = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainer.lineBreakMode = .byWordWrapping
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tv.addGestureRecognizer(tap)

        context.coordinator.textView = tv
        _ = context.coordinator.applyAttributedTextIfNeeded(to: tv)
        return tv
    }

    public func updateUIView(_ uiView: SelfSizingTextView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.applyAttributedTextIfNeeded(to: uiView) {
            uiView.invalidateIntrinsicContentSize()
        }
    }

    private static func fallbackReaderTextWidth(for view: UIView) -> CGFloat {
        let sceneWidth = view.window?.windowScene?.screen.bounds.width
        let winWidth = view.window?.bounds.width
        let containerWidth = winWidth ?? sceneWidth ?? 390
        let horizontalPadding: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 72 : 44
        return max(120, min(containerWidth, 660) - horizontalPadding)
    }

    @available(iOS 16.0, *)
    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelfSizingTextView, context: Context) -> CGSize? {
        let fallbackWidth = Self.fallbackReaderTextWidth(for: uiView)
        let rawWidth = proposal.width ?? fallbackWidth
        let targetWidth = rawWidth.isFinite ? max(120, rawWidth) : fallbackWidth
        if let cached = context.coordinator.cachedSize(forWidth: targetWidth) {
            return cached
        }
        uiView.textContainer.size = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
        uiView.layoutManager.ensureLayout(for: uiView.textContainer)
        let usedHeight = uiView.layoutManager.usedRect(for: uiView.textContainer).height
        let safeUsed = usedHeight.isFinite ? max(0, usedHeight) : 0
        let finalHeight = max(20, ceil(safeUsed) + 3)
        context.coordinator.storeMeasuredSize(width: targetWidth, height: finalHeight)
        return CGSize(width: targetWidth, height: finalHeight)
    }

    public final class SelfSizingTextView: UITextView {
        private var lastLayoutWidth: CGFloat = 0

        public override var intrinsicContentSize: CGSize {
            let w = bounds.width > 10 ? bounds.width : InteractiveEnglishTextView.fallbackReaderTextWidth(for: self)
            let s = sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude))
            return CGSize(width: UIView.noIntrinsicMetric, height: max(20, ceil(s.height) + 2))
        }

        public override func layoutSubviews() {
            super.layoutSubviews()
            let w = bounds.width
            if w > 10 && abs(w - lastLayoutWidth) > 0.5 {
                lastLayoutWidth = w
                invalidateIntrinsicContentSize()
            }
        }
    }

    struct SentenceSegment {
        let sentence: ArticleSentence
        let globalRange: NSRange
        let tokens: [WordToken]
        let phrases: [DetectedPhraseSpan]
    }

    struct RenderKey: Equatable {
        let sentenceIds: [String]
        let sentenceTextsHash: Int
        let phraseSignature: Int
        let localSpeakingSentenceId: String?
        let localSelectionSignature: String?
        let localMatchedVocabHash: Int
        let highlightPhrases: Bool
        let highlightVocab: Bool
        let fontSize: CGFloat
        let lineSpacing: CGFloat
        let useSerifFont: Bool
        let boldTextEnabled: Bool
        let isDark: Bool
    }

    @MainActor
    public final class Coordinator: NSObject {
        var parent: InteractiveEnglishTextView
        weak var textView: SelfSizingTextView?
        private var segments: [SentenceSegment] = []
        private var tokenCache: [String: (text: String, tokens: [WordToken])] = [:]
        private var lastRenderKey: RenderKey?
        private var cachedMeasuredWidth: CGFloat = 0
        private var cachedMeasuredKey: RenderKey?
        private var cachedMeasuredHeight: CGFloat = 0

        init(parent: InteractiveEnglishTextView) {
            self.parent = parent
        }

        func cachedSize(forWidth width: CGFloat) -> CGSize? {
            guard let currentKey = lastRenderKey,
                  cachedMeasuredKey == currentKey,
                  cachedMeasuredHeight > 0,
                  abs(cachedMeasuredWidth - width) < 0.5 else {
                return nil
            }
            return CGSize(width: width, height: cachedMeasuredHeight)
        }

        func storeMeasuredSize(width: CGFloat, height: CGFloat) {
            cachedMeasuredWidth = width
            cachedMeasuredHeight = height
            cachedMeasuredKey = lastRenderKey
        }

        private func buildRenderKey() -> RenderKey {
            let isDark = AppTheme.isDark(theme: parent.colorTheme, scheme: parent.colorScheme)
            let sentenceIds = parent.sentences.map(\.id)

            var textHasher = Hasher()
            var phraseHasher = Hasher()
            var vocabHasher = Hasher()
            var localSpeaking: String? = nil
            let checkVocab = parent.highlightVocab && !parent.activeVocabTerms.isEmpty
            for sent in parent.sentences {
                textHasher.combine(sent.text)
                if let speakId = parent.speakingSentenceId, speakId == sent.id {
                    localSpeaking = speakId
                }
                if let spans = parent.phraseSpansBySentence[sent.id] {
                    phraseHasher.combine(spans.count)
                    for sp in spans {
                        phraseHasher.combine(sp.nsRange.location)
                        phraseHasher.combine(sp.nsRange.length)
                        if checkVocab && parent.activeVocabTerms.contains(sp.text.lowercased()) {
                            vocabHasher.combine(sent.id)
                            vocabHasher.combine(sp.nsRange.location)
                            vocabHasher.combine(sp.nsRange.length)
                        }
                    }
                } else {
                    phraseHasher.combine(0)
                }
                if checkVocab {
                    for tok in cachedTokens(for: sent) where parent.activeVocabTerms.contains(tok.text.lowercased()) {
                        vocabHasher.combine(sent.id)
                        vocabHasher.combine(tok.index)
                    }
                }
            }

            var localSelSig: String? = nil
            if let sel = parent.activeSelection, sel.paragraphIndex == parent.paragraphIndex {
                let affectsThisView = (sel.activeScope == .paragraph)
                    || parent.sentences.contains(where: { $0.index == sel.sentenceIndex })
                if affectsThisView {
                    localSelSig = "\(sel.activeScope.rawValue)|\(sel.sentenceIndex)|\(sel.selectedStartTokenIndex)|\(sel.selectedEndTokenIndex)|\(sel.matchedPhrase?.text ?? "")"
                }
            }

            return RenderKey(
                sentenceIds: sentenceIds,
                sentenceTextsHash: textHasher.finalize(),
                phraseSignature: phraseHasher.finalize(),
                localSpeakingSentenceId: localSpeaking,
                localSelectionSignature: localSelSig,
                localMatchedVocabHash: checkVocab ? vocabHasher.finalize() : 0,
                highlightPhrases: parent.highlightPhrases,
                highlightVocab: parent.highlightVocab,
                fontSize: parent.fontSize,
                lineSpacing: parent.lineSpacing,
                useSerifFont: parent.useSerifFont,
                boldTextEnabled: UIAccessibility.isBoldTextEnabled,
                isDark: isDark
            )
        }

        private func cachedTokens(for sent: ArticleSentence) -> [WordToken] {
            if let hit = tokenCache[sent.id], hit.text == sent.text {
                return hit.tokens
            }
            let tokens = LocalDictionaryEngine.tokenizeWords(sent.text)
            tokenCache[sent.id] = (text: sent.text, tokens: tokens)
            return tokens
        }

        @discardableResult
        func applyAttributedTextIfNeeded(to tv: UITextView) -> Bool {
            let key = buildRenderKey()
            if key == lastRenderKey {
                // Still honor programmatic anchor resolution if needed without rebuilding TextKit storage
                if let sel = parent.activeSelection,
                   sel.paragraphIndex == parent.paragraphIndex,
                   sel.anchorRect == .zero,
                   let resolve = parent.onResolveAnchorRect,
                   let globalRange = globalHighlightRange(for: sel, in: segments) {
                    resolveAnchorWhenLaidOut(range: globalRange, in: tv, attempt: 0, callback: resolve)
                }
                return false
            }

            lastRenderKey = key
            cachedMeasuredKey = nil

            let isDark = key.isDark
            let primaryColor = AppTheme.readerPrimaryUIColor(theme: parent.colorTheme, scheme: parent.colorScheme)
            let baseFont = makeFont(size: parent.fontSize, serif: parent.useSerifFont)

            let paraStyle = NSMutableParagraphStyle()
            paraStyle.lineSpacing = parent.lineSpacing
            paraStyle.paragraphSpacing = 4

            let result = NSMutableAttributedString()
            var builtSegments: [SentenceSegment] = []

            for (idx, sent) in parent.sentences.enumerated() {
                if idx > 0 {
                    result.append(NSAttributedString(string: " ", attributes: [
                        .font: baseFont,
                        .paragraphStyle: paraStyle,
                    ]))
                }
                let offset = result.length
                let sentAttr = NSMutableAttributedString(string: sent.text, attributes: [
                    .font: baseFont,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paraStyle,
                ])

                let tokens = cachedTokens(for: sent)
                let phrases = parent.phraseSpansBySentence[sent.id] ?? []

                // 0. Active read-aloud sentence focus tint
                if let speakId = parent.speakingSentenceId, speakId == sent.id {
                    let speakBg = isDark
                        ? UIColor.white.withAlphaComponent(0.11)
                        : UIColor.black.withAlphaComponent(0.065)
                    sentAttr.addAttribute(.backgroundColor, value: speakBg, range: NSRange(location: 0, length: sentAttr.length))
                }

                // 1. Cross-article unmastered vocabulary subtle warm/editorial tint (zero harsh grey selection boxes)
                var shadedVocabRanges: [NSRange] = []
                if parent.highlightVocab && !parent.activeVocabTerms.isEmpty {
                    let vocabBg = isDark
                        ? UIColor(red: 0.92, green: 0.56, blue: 0.25, alpha: 0.16)
                        : UIColor(red: 0.90, green: 0.50, blue: 0.18, alpha: 0.11)
                    for token in tokens where parent.activeVocabTerms.contains(token.text.lowercased())
                        && token.nsRange.location >= 0
                        && token.nsRange.length > 0
                        && token.nsRange.location + token.nsRange.length <= sentAttr.length {
                        sentAttr.addAttribute(.backgroundColor, value: vocabBg, range: token.nsRange)
                        shadedVocabRanges.append(token.nsRange)
                    }
                    for ph in phrases where parent.activeVocabTerms.contains(ph.text.lowercased())
                        && ph.nsRange.location >= 0
                        && ph.nsRange.length > 0
                        && ph.nsRange.location + ph.nsRange.length <= sentAttr.length {
                        sentAttr.addAttribute(.backgroundColor, value: vocabBg, range: ph.nsRange)
                        shadedVocabRanges.append(ph.nsRange)
                    }
                }

                // 2. Calm monochrome dotted underline for idiomatic phrases (skip redundant double-decoration on vocab-tinted spans)
                if parent.highlightPhrases {
                    let underlineColor = isDark
                        ? UIColor.white.withAlphaComponent(0.24)
                        : UIColor.black.withAlphaComponent(0.22)
                    let underlineStyle = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                    for ph in phrases where ph.nsRange.location >= 0
                        && ph.nsRange.length > 0
                        && ph.nsRange.location + ph.nsRange.length <= sentAttr.length {
                        let alreadyVocabShaded = shadedVocabRanges.contains {
                            $0.location == ph.nsRange.location && $0.length == ph.nsRange.length
                        }
                        if !alreadyVocabShaded {
                            sentAttr.addAttributes([
                                .underlineStyle: underlineStyle,
                                .underlineColor: underlineColor,
                            ], range: ph.nsRange)
                        }
                    }
                }

                // 3. Active selection highlight (calm warm highlight for word/phrase, crisp monochrome tint for sentence/paragraph)
                if let sel = parent.activeSelection, sel.paragraphIndex == parent.paragraphIndex {
                    let scopeBg = isDark
                        ? UIColor.white.withAlphaComponent(0.14)
                        : UIColor.black.withAlphaComponent(0.08)
                    let tapHighlight = isDark
                        ? UIColor(red: 0.93, green: 0.56, blue: 0.25, alpha: 0.36)
                        : UIColor(red: 0.93, green: 0.53, blue: 0.22, alpha: 0.30)

                    switch sel.activeScope {
                    case .paragraph:
                        sentAttr.addAttribute(.backgroundColor, value: scopeBg, range: NSRange(location: 0, length: sentAttr.length))
                    case .sentence:
                        if sel.sentenceIndex == sent.index {
                            sentAttr.addAttribute(.backgroundColor, value: scopeBg, range: NSRange(location: 0, length: sentAttr.length))
                        }
                    case .word:
                        if sel.sentenceIndex == sent.index,
                           sel.selectedStartTokenIndex >= 0,
                           sel.selectedStartTokenIndex < tokens.count {
                            let r = tokens[sel.selectedStartTokenIndex].nsRange
                            if r.location >= 0 && r.length > 0 && r.location + r.length <= sentAttr.length {
                                sentAttr.addAttribute(.backgroundColor, value: tapHighlight, range: r)
                            }
                        }
                    case .phrase:
                        if sel.sentenceIndex == sent.index {
                            if sel.selectedEndTokenIndex > sel.selectedStartTokenIndex,
                               sel.selectedStartTokenIndex >= 0,
                               sel.selectedEndTokenIndex < tokens.count {
                                let startLoc = tokens[sel.selectedStartTokenIndex].nsRange.location
                                let endTok = tokens[sel.selectedEndTokenIndex].nsRange
                                let endLoc = endTok.location + endTok.length
                                if startLoc >= 0 && endLoc > startLoc && endLoc <= sentAttr.length {
                                    let r = NSRange(location: startLoc, length: endLoc - startLoc)
                                    sentAttr.addAttribute(.backgroundColor, value: tapHighlight, range: r)
                                }
                            } else if let ph = sel.matchedPhrase,
                                      ph.nsRange.location >= 0,
                                      ph.nsRange.length > 0,
                                      ph.nsRange.location + ph.nsRange.length <= sentAttr.length {
                                sentAttr.addAttribute(.backgroundColor, value: tapHighlight, range: ph.nsRange)
                            } else if sel.selectedStartTokenIndex >= 0,
                                      sel.selectedStartTokenIndex < tokens.count {
                                let r = tokens[sel.selectedStartTokenIndex].nsRange
                                if r.location >= 0 && r.length > 0 && r.location + r.length <= sentAttr.length {
                                    sentAttr.addAttribute(.backgroundColor, value: tapHighlight, range: r)
                                }
                            }
                        }
                    }
                }

                result.append(sentAttr)
                builtSegments.append(SentenceSegment(
                    sentence: sent,
                    globalRange: NSRange(location: offset, length: (sent.text as NSString).length),
                    tokens: tokens,
                    phrases: phrases
                ))
            }

            self.segments = builtSegments
            tv.attributedText = result

            // If a selection was activated programmatically without coordinates, measure its exact TextKit screen rect
            if let sel = parent.activeSelection,
               sel.paragraphIndex == parent.paragraphIndex,
               sel.anchorRect == .zero,
               let resolve = parent.onResolveAnchorRect,
               let globalRange = globalHighlightRange(for: sel, in: builtSegments) {
                resolveAnchorWhenLaidOut(range: globalRange, in: tv, attempt: 0, callback: resolve)
            }
            return true
        }

        private func globalHighlightRange(for sel: LookupSelection, in segs: [SentenceSegment]) -> NSRange? {
            if sel.activeScope == .paragraph {
                guard let lastSeg = segs.last else { return nil }
                // In Bilingual Mode each sentence has its own InteractiveEnglishTextView: only resolve paragraph anchor on the paragraph's final sentence so the popover sits below the whole paragraph.
                if let lastParaSent = sel.paragraph.sentences.last,
                   segs.count == 1,
                   lastSeg.sentence.id != lastParaSent.id {
                    return nil
                }
                return NSRange(location: 0, length: lastSeg.globalRange.location + lastSeg.globalRange.length)
            }
            guard let seg = segs.first(where: { $0.sentence.index == sel.sentenceIndex }) else { return nil }
            switch sel.activeScope {
            case .word:
                if sel.selectedStartTokenIndex >= 0 && sel.selectedStartTokenIndex < seg.tokens.count {
                    let r = seg.tokens[sel.selectedStartTokenIndex].nsRange
                    return NSRange(location: seg.globalRange.location + r.location, length: r.length)
                }
            case .phrase:
                if sel.selectedEndTokenIndex > sel.selectedStartTokenIndex,
                   sel.selectedStartTokenIndex >= 0,
                   sel.selectedEndTokenIndex < seg.tokens.count {
                    let startLoc = seg.tokens[sel.selectedStartTokenIndex].nsRange.location
                    let endTok = seg.tokens[sel.selectedEndTokenIndex].nsRange
                    return NSRange(location: seg.globalRange.location + startLoc, length: (endTok.location + endTok.length) - startLoc)
                } else if let ph = sel.matchedPhrase {
                    return NSRange(location: seg.globalRange.location + ph.nsRange.location, length: ph.nsRange.length)
                } else if sel.selectedStartTokenIndex >= 0 && sel.selectedStartTokenIndex < seg.tokens.count {
                    let r = seg.tokens[sel.selectedStartTokenIndex].nsRange
                    return NSRange(location: seg.globalRange.location + r.location, length: r.length)
                }
            case .sentence, .paragraph:
                return seg.globalRange
            }
            return seg.globalRange
        }

        private func resolveAnchorWhenLaidOut(
            range: NSRange,
            in tv: UITextView,
            attempt: Int,
            callback: @escaping @MainActor (CGRect) -> Void
        ) {
            let delayNs: UInt64 = attempt == 0 ? 40_000_000 : 120_000_000
            let paraIdx = parent.paragraphIndex
            Task { @MainActor [weak self, weak tv] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard let self, let tv else { return }
                if tv.window == nil || tv.bounds.height < 1 {
                    if attempt < 6 {
                        self.resolveAnchorWhenLaidOut(range: range, in: tv, attempt: attempt + 1, callback: callback)
                    } else {
                        AppDiagnostics.logger.log(
                            .warning,
                            module: "reader",
                            event: "anchor_resolve_exhausted",
                            fields: [
                                "para_index": .integer(Int64(paraIdx)),
                                "attempts": .integer(Int64(attempt + 1)),
                                "has_window": .bool(tv.window != nil),
                            ]
                        )
                    }
                    return
                }
                tv.layoutIfNeeded()
                let rect = self.screenBoundingRect(for: range, in: tv, fallbackTapPoint: CGPoint(x: tv.bounds.midX, y: tv.bounds.midY))
                if rect.height > 0 && rect.minY > 0 {
                    if attempt > 0 {
                        AppDiagnostics.logger.log(
                            .debug,
                            module: "reader",
                            event: "anchor_resolved_retry",
                            fields: [
                                "para_index": .integer(Int64(paraIdx)),
                                "attempt": .integer(Int64(attempt)),
                            ]
                        )
                    }
                    callback(rect)
                } else if attempt < 6 {
                    self.resolveAnchorWhenLaidOut(range: range, in: tv, attempt: attempt + 1, callback: callback)
                } else {
                    AppDiagnostics.logger.log(
                        .warning,
                        module: "reader",
                        event: "anchor_resolve_exhausted",
                        fields: [
                            "para_index": .integer(Int64(paraIdx)),
                            "attempts": .integer(Int64(attempt + 1)),
                            "has_window": .bool(true),
                        ]
                    )
                }
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let tv = textView else { return }
            let location = gesture.location(in: tv)

            // Guard against taps falling inside the Reader's floating top/bottom chrome & scrim zones
            // (prevents taps on/near the bottom floating bar or top bar from accidentally triggering word lookup).
            if let win = tv.window {
                let winPt = tv.convert(location, to: win)
                let topGuard = win.safeAreaInsets.top + 60
                let bottomGuard = win.bounds.height - (win.safeAreaInsets.bottom + 76)
                if winPt.y < topGuard || winPt.y > bottomGuard {
                    return
                }
            }

            let adjusted = CGPoint(
                x: location.x - tv.textContainerInset.left,
                y: location.y - tv.textContainerInset.top
            )

            let lm = tv.layoutManager
            lm.ensureLayout(for: tv.textContainer)
            guard lm.numberOfGlyphs > 0 else { return }

            let glyphIdx = lm.glyphIndex(for: adjusted, in: tv.textContainer, fractionOfDistanceThroughGlyph: nil)
            let usedLineRect = lm.lineFragmentUsedRect(forGlyphAt: glyphIdx, effectiveRange: nil)
            // Ignore taps on blank line-end right margins or empty vertical padding below the last line.
            guard !usedLineRect.isNull, usedLineRect.insetBy(dx: -14, dy: -10).contains(adjusted) else {
                return
            }

            let charIndex = lm.characterIndexForGlyph(at: glyphIdx)

            let seg = segments.first(where: { NSLocationInRange(charIndex, $0.globalRange) })
                ?? segments.min(by: { abs($0.globalRange.location - charIndex) < abs($1.globalRange.location - charIndex) })
            guard let segment = seg else { return }

            // Direct 1-tap sentence jump-play mode during intensive audio listening
            if let tapSentence = parent.onTapSentenceForAudio {
                tapSentence(segment.sentence)
                return
            }

            let localOffset = max(0, min(segment.globalRange.length, charIndex - segment.globalRange.location))

            var tappedTokenIdx: Int? = segment.tokens.firstIndex(where: {
                NSLocationInRange(localOffset, $0.nsRange) || localOffset == ($0.nsRange.location + $0.nsRange.length)
            })
            if tappedTokenIdx == nil,
               let nearest = segment.tokens.enumerated().min(by: { a, b in
                   distance(from: localOffset, to: a.element.nsRange) < distance(from: localOffset, to: b.element.nsRange)
               }) {
                let tokenGlobalRange = NSRange(
                    location: segment.globalRange.location + nearest.element.nsRange.location,
                    length: nearest.element.nsRange.length
                )
                let tokGlyphRange = lm.glyphRange(forCharacterRange: tokenGlobalRange, actualCharacterRange: nil)
                let tokBox = lm.boundingRect(forGlyphRange: tokGlyphRange, in: tv.textContainer)
                if !tokBox.isNull && tokBox.insetBy(dx: -14, dy: -10).contains(adjusted) {
                    tappedTokenIdx = nearest.offset
                }
            }
            if !segment.tokens.isEmpty && tappedTokenIdx == nil {
                return
            }

            let matchedPhrase = segment.phrases.first(where: {
                NSLocationInRange(localOffset, $0.nsRange) ||
                (tappedTokenIdx != nil && NSIntersectionRange(segment.tokens[tappedTokenIdx!].nsRange, $0.nsRange).length > 0)
            })

            let startTok = tappedTokenIdx ?? 0
            // Compute exact screen-space bounding rect of the tapped word for in-place popover anchoring
            let highlightGlobalRange: NSRange
            if let idx = tappedTokenIdx, idx < segment.tokens.count {
                let r = segment.tokens[idx].nsRange
                highlightGlobalRange = NSRange(location: segment.globalRange.location + r.location, length: r.length)
            } else {
                highlightGlobalRange = segment.globalRange
            }
            let screenRect = screenBoundingRect(for: highlightGlobalRange, in: tv, fallbackTapPoint: location)

            let selection = LookupSelection(
                paragraphIndex: parent.paragraphIndex,
                sentenceIndex: segment.sentence.index,
                paragraph: parent.paragraph,
                sentence: segment.sentence,
                activeScope: segment.tokens.isEmpty ? .sentence : .word,
                wordTokens: segment.tokens,
                selectedStartTokenIndex: startTok,
                selectedEndTokenIndex: startTok,
                matchedPhrase: matchedPhrase,
                anchorRect: screenRect
            )
            parent.onSelect(selection)
        }

        private func screenBoundingRect(for nsRange: NSRange, in tv: UITextView, fallbackTapPoint: CGPoint) -> CGRect {
            let lm = tv.layoutManager
            let glyphRange = lm.glyphRange(forCharacterRange: nsRange, actualCharacterRange: nil)
            if glyphRange.location != NSNotFound && glyphRange.length > 0 {
                // Span from first line fragment to last line fragment so multi-line phrases/sentences/paragraphs
                // anchor cleanly below their final wrapped line instead of occluding Lines 2..N.
                let firstLineRect = lm.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
                let lastGlyphIdx = max(glyphRange.location, NSMaxRange(glyphRange) - 1)
                let lastLineRect = lm.lineFragmentRect(forGlyphAt: lastGlyphIdx, effectiveRange: nil)
                let glyphBox = lm.boundingRect(forGlyphRange: glyphRange, in: tv.textContainer)
                if !firstLineRect.isNull && firstLineRect.height > 0 {
                    let bottomY = lastLineRect.isNull ? firstLineRect.maxY : max(firstLineRect.maxY, lastLineRect.maxY)
                    let localRect = CGRect(
                        x: glyphBox.minX + tv.textContainerInset.left,
                        y: firstLineRect.minY + tv.textContainerInset.top,
                        width: max(24, glyphBox.width),
                        height: max(firstLineRect.height, bottomY - firstLineRect.minY)
                    )
                    return tv.convert(localRect, to: tv.window)
                }
            }
            if let startPos = tv.position(from: tv.beginningOfDocument, offset: nsRange.location),
               let endPos = tv.position(from: startPos, offset: max(1, nsRange.length)),
               let textRange = tv.textRange(from: startPos, to: endPos) {
                let localRect = tv.firstRect(for: textRange)
                if !localRect.isNull && !localRect.isInfinite && localRect.height > 0 {
                    let padded = localRect.insetBy(dx: 0, dy: -3)
                    return tv.convert(padded, to: tv.window)
                }
            }
            let fallbackLocal = CGRect(x: fallbackTapPoint.x - 24, y: fallbackTapPoint.y - 12, width: 48, height: 28)
            return tv.convert(fallbackLocal, to: tv.window)
        }

        private func distance(from point: Int, to range: NSRange) -> Int {
            if point < range.location { return range.location - point }
            let end = range.location + range.length
            if point > end { return point - end }
            return 0
        }

        private func makeFont(size: CGFloat, serif: Bool) -> UIFont {
            if serif, let desc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body).withDesign(.serif) {
                return UIFont(descriptor: desc, size: size)
            }
            return UIFont.systemFont(ofSize: size, weight: UIAccessibility.isBoldTextEnabled ? .medium : .regular)
        }
    }
}
