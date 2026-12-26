import AnyDiagnostics
import Foundation

public enum AIExplainFocusMode: String, CaseIterable, Identifiable, Sendable {
    case context = "context"
    case etymology = "etymology"
    case grammar = "grammar"
    case speaking = "speaking"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .context: return "语境精讲"
        case .etymology: return "词根联想"
        case .grammar: return "句法拆解"
        case .speaking: return "口语复用"
        }
    }

    public var cacheSuffix: String {
        self == .context ? "" : "::\(rawValue)"
    }
}

public enum LLMExplainError: LocalizedError, StructuredDiagnosticError, Sendable {
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case httpFailure(Int, String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let name): return "尚未配置 \(name) 的 API Key，请在「设置 → AI 精讲引擎」填写"
        case .invalidEndpoint(let url): return "无效的 API 地址：\(url)"
        case .httpFailure(let code, let msg): return "AI 接口错误 (HTTP \(code))：\(msg)"
        case .emptyResponse: return "模型未返回有效内容"
        }
    }

    public var diagnosticDomain: String { "llm" }

    public var diagnosticCode: String {
        switch self {
        case .missingAPIKey: return "missing_auth"
        case .invalidEndpoint: return "invalid_endpoint"
        case .httpFailure(let code, _): return "http_\(code)"
        case .emptyResponse: return "empty_response"
        }
    }

    public var diagnosticHTTPStatus: Int? {
        if case .httpFailure(let code, _) = self { return code }
        return nil
    }
}

private struct LLMStreamStats: Sendable {
    var firstChunkMS: Int64 = -1
    var chunkCount: Int64 = 0
    var nonStreamFallback: Bool = false
}

public struct AIPolishedArticleDraft: Equatable, Sendable {
    public let title: String
    public let titleZh: String
    public let summary: String
    public let cefrLevel: String
    public let tags: [String]
    public let paragraphs: [ArticleParagraph]
    public let reconstructedText: String
}

/// Unified streaming LLM client supporting 3 wire protocols:
/// 1. OpenAI-Compatible (`/chat/completions` SSE) — covers OpenAI, DeepSeek, OpenRouter, SiliconFlow, DashScope, Zhipu, Kimi, Groq, xAI, LiteLLM, Ollama, custom
/// 2. Anthropic Messages API (`/v1/messages` SSE)
/// 3. Google Gemini Generative Language API (`:streamGenerateContent?alt=sse`)
public actor LLMExplainService {
    public static let shared = LLMExplainService()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 120
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: SameOriginAPIRedirectDelegate(), delegateQueue: nil)
    }()

    public func streamExplain(
        scope: LookupScope,
        focusMode: AIExplainFocusMode = .context,
        targetText: String,
        contextSentence: String,
        articleTitle: String,
        provider: LLMProviderConfig,
        traceId: String? = nil,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let (systemPrompt, userPrompt) = buildExplainPrompts(
            scope: scope,
            focusMode: focusMode,
            targetText: targetText,
            contextSentence: contextSentence,
            articleTitle: articleTitle
        )
        return try await streamCompletion(
            purpose: "explain",
            scopeLabel: scope.rawValue,
            focusLabel: focusMode.rawValue,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            provider: provider,
            temperature: 0.35,
            traceId: traceId,
            onDelta: onDelta
        )
    }

    public func fastTranslate(
        text: String,
        context: String?,
        provider: LLMProviderConfig,
        traceId: String? = nil
    ) async throws -> String {
        let sys = "你是资深英汉双语译者。只输出自然地道的简体中文译文，不要加任何前缀、引号、解释或客套话。"
        var user = "请将下面英文准确自然地译为简体中文：\n\(text)"
        if let ctx = context, !ctx.isEmpty, ctx.lowercased() != text.lowercased() {
            user += "\n\n参考上下文（仅供消歧，不要翻译上下文）：\n\(ctx)"
        }
        return try await streamCompletion(
            purpose: "fast_translate",
            scopeLabel: "none",
            focusLabel: "none",
            systemPrompt: sys,
            userPrompt: user,
            provider: provider,
            temperature: 0.15,
            traceId: traceId,
            onDelta: { _ in }
        )
    }

    public func testConnection(provider: LLMProviderConfig, traceId: String? = nil) async throws -> String {
        try await streamCompletion(
            purpose: "ping",
            scopeLabel: "none",
            focusLabel: "none",
            systemPrompt: "Reply with OK and a 6-word Chinese greeting only.",
            userPrompt: "Ping",
            provider: provider,
            temperature: 0.1,
            traceId: traceId,
            onDelta: { _ in }
        )
    }

    /// Refines raw OCR or pasted English text into clean paragraphs, bilingual titles, CEFR level, and key phrases.
    public func polishImportedArticle(
        rawText: String,
        existingTitle: String,
        provider: LLMProviderConfig,
        traceId: String? = nil
    ) async throws -> AIPolishedArticleDraft {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LLMExplainError.emptyResponse }
        let cappedInput = String(trimmed.prefix(12_000))

        let sys = """
        你是英文阅读材料精校助手。只输出一个合法 JSON 对象（不要输出 ``` 代码块或额外解释）。
        任务：
        1. 仅修正明显的 OCR 识别错字、断词与缺失标点，严格保持作者原有的英文表达与语序；
        2. 按语义划分为自然段落（每段 2–5 句），给出自然流畅的简体中文译文 `zh`；
        3. 每句挑选 0–2 个值得学习的地道短语放入 `phrases`（`text` 必须是该英文句中的精确连续子串）；
        4. 生成精炼英文主标题 `title`、自然中文标题 `title_zh`、1–2 句中文导读 `summary`、CEFR 难度（A1/A2/B1/B2/C1/C2）和 2–4 个小写英文 `tags`。
        JSON 格式：
        {"title":"...","title_zh":"...","summary":"...","cefr_level":"B2","tags":["book","english"],"paragraphs":[{"zh":"...","sentences":[{"text":"...","zh":"...","phrases":[{"text":"...","zh":"...","note":"..."}]}]}]}
        """
        let titleHint = existingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = (titleHint.isEmpty ? "" : "已知标题线索：\(titleHint)\n\n") + "待精校英文原文：\n\(cappedInput)"

        let rawOutput = try await streamCompletion(
            purpose: "ocr_polish",
            scopeLabel: "article",
            focusLabel: "none",
            systemPrompt: sys,
            userPrompt: user,
            provider: provider,
            temperature: 0.2,
            traceId: traceId,
            onDelta: { _ in }
        )
        return Self.parsePolishedArticleDraft(from: rawOutput, fallbackText: trimmed, fallbackTitle: titleHint)
    }

    nonisolated static func parsePolishedArticleDraft(
        from rawJSONText: String,
        fallbackText: String,
        fallbackTitle: String
    ) -> AIPolishedArticleDraft {
        var slice = rawJSONText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let firstBrace = slice.firstIndex(of: "{"), let lastBrace = slice.lastIndex(of: "}") {
            slice = String(slice[firstBrace...lastBrace])
        }

        if let data = slice.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let title = ((obj["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let titleZh = ((obj["title_zh"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = ((obj["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawCefr = ((obj["cefr_level"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let validCefr = ["A1", "A2", "B1", "B2", "C1", "C2"].contains(rawCefr) ? rawCefr : ""
            let tags = ((obj["tags"] as? [String]) ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "") }
                .filter { !$0.isEmpty }

            var builtParagraphs: [ArticleParagraph] = []
            if let rawParas = obj["paragraphs"] as? [[String: Any]] {
                for (pIdx, pObj) in rawParas.enumerated() {
                    let pZh = ((pObj["zh"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    var sents: [ArticleSentence] = []
                    if let rawSents = pObj["sentences"] as? [[String: Any]] {
                        for (sIdx, sObj) in rawSents.enumerated() {
                            let sText = ((sObj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !sText.isEmpty else { continue }
                            let sZh = ((sObj["zh"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            var phrases: [ArticlePhrase] = []
                            if let rawPhrases = sObj["phrases"] as? [[String: Any]] {
                                let nsSent = sText as NSString
                                for phObj in rawPhrases.prefix(6) {
                                    let phText = ((phObj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !phText.isEmpty else { continue }
                                    let found = nsSent.range(of: phText, options: [.caseInsensitive])
                                    guard found.location != NSNotFound else { continue }
                                    phrases.append(ArticlePhrase(
                                        text: nsSent.substring(with: found),
                                        startChar: found.location,
                                        endChar: found.location + found.length,
                                        zh: ((phObj["zh"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                        note: ((phObj["note"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                    ))
                                }
                            }
                            sents.append(ArticleSentence(
                                id: "p\(pIdx)_s\(sIdx)",
                                index: sIdx,
                                text: sText,
                                zh: sZh,
                                phrases: phrases
                            ))
                        }
                    }
                    if !sents.isEmpty {
                        builtParagraphs.append(ArticleParagraph(id: "p\(pIdx)", index: pIdx, zh: pZh, sentences: sents))
                    }
                }
            }

            let reconstructed = builtParagraphs.isEmpty
                ? fallbackText
                : builtParagraphs.map(\.fullText).joined(separator: "\n\n")
            let resolvedTitle = !title.isEmpty
                ? title
                : (!fallbackTitle.isEmpty ? fallbackTitle : "Scanned Reading Passage")
            return AIPolishedArticleDraft(
                title: resolvedTitle,
                titleZh: titleZh,
                summary: summary,
                cefrLevel: validCefr,
                tags: Array(tags.prefix(6)),
                paragraphs: builtParagraphs,
                reconstructedText: reconstructed
            )
        }

        let fallbackParas = ReadLibraryStore.splitPlainTextLocally(fallbackText)
        let resolvedTitle = !fallbackTitle.isEmpty ? fallbackTitle : "Scanned Reading Passage"
        return AIPolishedArticleDraft(
            title: resolvedTitle,
            titleZh: "",
            summary: "",
            cefrLevel: "",
            tags: [],
            paragraphs: fallbackParas,
            reconstructedText: fallbackText
        )
    }

    public nonisolated static func allowsKeylessLocalEndpoint(_ rawBaseURL: String) -> Bool {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let host = comps.host,
              !host.isEmpty else {
            return false
        }
        return ServerOriginGuard.isAllowedPlaintextHTTPHost(host)
    }

    public func fetchModels(provider: LLMProviderConfig, traceId: String? = nil) async throws -> [String] {
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let preset = AppDiagnostics.safeLabel(provider.presetId)
        let epKind = AppDiagnostics.endpointKind(provider.baseURL)

        guard provider.protocolKind == .openAICompatible else {
            let fallback = LLMProviderPreset.all.first(where: { $0.id == provider.presetId })?.suggestedModels ?? [provider.model]
            AppDiagnostics.logger.log(
                .debug,
                module: "llm",
                event: "models_suggested_static",
                traceId: trace,
                fields: [
                    "preset": .string(preset),
                    "protocol": .string(provider.protocolKind.rawValue),
                    "model_count": .integer(Int64(fallback.count)),
                ]
            )
            return fallback
        }
        let apiKey = (KeychainStore.load(account: provider.keychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty || Self.allowsKeylessLocalEndpoint(provider.baseURL) else {
            AppDiagnostics.logger.log(
                .warning,
                module: "llm",
                event: "models_fetch_failed",
                traceId: trace,
                fields: [
                    "preset": .string(preset),
                    "endpoint_kind": .string(epKind),
                    "error_domain": .string("llm"),
                    "error_code": .string("missing_auth"),
                ]
            )
            throw LLMExplainError.missingAPIKey(provider.name)
        }
        let base = provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let urlStr = base.hasSuffix("/models") ? base : "\(base)/models"
        guard let url = URL(string: urlStr) else {
            AppDiagnostics.logger.log(
                .warning,
                module: "llm",
                event: "models_fetch_failed",
                traceId: trace,
                fields: [
                    "preset": .string(preset),
                    "endpoint_kind": .string(epKind),
                    "error_domain": .string("llm"),
                    "error_code": .string("invalid_endpoint"),
                ]
            )
            throw LLMExplainError.invalidEndpoint(urlStr)
        }
        var req = URLRequest(url: url)
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await session.data(for: req)
            try validateHTTP(response, data: data)

            struct ModelsResp: Decodable {
                struct Item: Decodable { let id: String }
                let data: [Item]
            }
            let decoded = try JSONDecoder().decode(ModelsResp.self, from: data)
            let models = decoded.data.map(\.id).sorted()
            AppDiagnostics.logger.log(
                .info,
                module: "llm",
                event: "models_fetched",
                traceId: trace,
                fields: [
                    "preset": .string(preset),
                    "endpoint_kind": .string(epKind),
                    "model_count": .integer(Int64(models.count)),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            return models
        } catch {
            AppDiagnostics.logger.log(
                .warning,
                module: "llm",
                event: "models_fetch_failed",
                traceId: trace,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "preset": .string(preset),
                    "endpoint_kind": .string(epKind),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
            throw error
        }
    }

    // MARK: - Prompt Builder (Tailored for Chinese English Learners + KB 5-point alignment)

    private func buildExplainPrompts(
        scope: LookupScope,
        focusMode: AIExplainFocusMode,
        targetText: String,
        contextSentence: String,
        articleTitle: String
    ) -> (String, String) {
        let system = """
        你是一位精通英美真实口语、科技短视频语境和语言教学的私教。用简洁清晰的简体中文作答，禁止废话寒暄，直接用紧凑的要点排版输出。
        """

        if focusMode != .context {
            let user: String
            switch focusMode {
            case .etymology:
                user = """
                【目标表达】\(targetText)
                【所在原句】\(contextSentence)

                请用 200 字以内做记忆导向拆解：
                1. **词根词缀/意象溯源**：拆解词根前缀后缀或字面画面感，说明为什么会引申出当前含义。
                2. **同源/高频家族词**：列出 2–3 个最实用同源词或固定搭配（附简短中文）。
                3. **一眼记住的锚点**：用一句话把字面意象和当前语境连起来。
                """
            case .grammar:
                user = """
                【目标文本】\(targetText)
                【所在语境】\(contextSentence)

                请用 240 字以内做句法与语用拆解：
                1. **语法角色与主干**：点明它在句中的语法成分或全句主干结构。
                2. **地道衔接与省略**：指出母语者在此处用的时态、语态、连词或口语省略技巧。
                3. **避坑提醒**：中国学习者最容易用错或直译踩坑的 1 个点。
                """
            case .speaking:
                user = """
                【目标表达】\(targetText)
                【所在原句】\(contextSentence)

                请用 240 字以内聚焦真实口语复用：
                1. **万能套用模板**：提炼 1 个最顺手的英文骨架（加粗高亮）。
                2. **3 个高频日常/职场例句**：用 `- ` 列表给出 3 个自然英文口语例句及中文。
                3. **发音/重音提示**：一句提醒连读、弱读或重音落在哪。
                """
            case .context:
                user = targetText
            }
            return (system, user)
        }

        let user: String
        switch scope {
        case .word:
            user = """
            【精读单词】\(targetText)
            【所在原句】\(contextSentence)
            【出处标题】\(articleTitle)

            请按以下结构简明精讲（总字数控制在 220 字以内）：
            1. **语境释义**：它在这句话里的精准中文意思、词性与语气色彩（若一词多义，点明此处为何取该义）。
            2. **语感与替换**：母语者为什么选这个词？常见近义表达有什么差别。
            3. **地道例句**：给 1–2 个贴近日常或科技交流的自然英文例句及中文。
            4. **复用提示**：一句记住怎么在口语里顺手用出来。
            """
        case .phrase:
            user = """
            【精读短语/搭配】\(targetText)
            【所在原句】\(contextSentence)
            【出处标题】\(articleTitle)

            请按以下结构简明精讲（260 字以内）：
            1. **核心含义**：结合当前原句给出自然中文理解和口语/正式度。
            2. **结构拆解**：说明固定搭配或习语的来历/用法规律（比如动词可否变形、介词不可换）。
            3. **地道例句**：2 个真实自然的中英对照例句。
            4. **复用句型**：给出 1 个可直接套用的口语模板。
            """
        case .sentence:
            user = """
            【精读整句】\(targetText)
            【所在语境】\(contextSentence)
            【出处标题】\(articleTitle)

            请按以下结构精讲（320 字以内）：
            1. **自然意译**：地道流畅的中文翻译（不要机翻腔）。
            2. **结构与语法亮点**：抓出主干、从句、省略、倒装或口语连读/衔接逻辑。
            3. **核心表达**：挑出句中最值得积累的 1–3 个词组/表达并给短释。
            4. **Takeaway 复用句型**：提炼 1 个万能句式模板并造 1 个日常例句。
            """
        case .paragraph:
            user = """
            【精读整段】\(targetText)
            【出处标题】\(articleTitle)

            请按以下结构精讲（380 字以内）：
            1. **整段意译**：流畅自然的中文段落译文。
            2. **核心观点与逻辑链**：一句话点破这段在讲什么，以及句与句之间是怎么衔接递进的。
            3. **高价值表达清单**：列出本段最值得抄进生词本的 3–5 个词/短语（附中文短释）。
            """
        }
        return (system, user)
    }

    // MARK: - Protocol Dispatch (Aggregated Stream Diagnostics — Zero Per-Token Spam)

    private func streamCompletion(
        purpose: String,
        scopeLabel: String,
        focusLabel: String,
        systemPrompt: String,
        userPrompt: String,
        provider: LLMProviderConfig,
        temperature: Double,
        traceId: String?,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let preset = AppDiagnostics.safeLabel(provider.presetId)
        let proto = provider.protocolKind.rawValue
        let model = AppDiagnostics.safeLabel(provider.model)
        let epKind = AppDiagnostics.endpointKind(provider.baseURL)

        AppDiagnostics.logger.log(
            .debug,
            module: "llm",
            event: "request_started",
            traceId: trace,
            fields: [
                "purpose": .string(purpose),
                "preset": .string(preset),
                "protocol": .string(proto),
                "model": .string(model),
                "endpoint_kind": .string(epKind),
                "scope": .string(scopeLabel),
                "focus_mode": .string(focusLabel),
                "input_chars": .integer(Int64(userPrompt.count)),
            ]
        )

        do {
            let (output, stats): (String, LLMStreamStats)
            switch provider.protocolKind {
            case .openAICompatible:
                (output, stats) = try await streamOpenAI(start: start, systemPrompt: systemPrompt, userPrompt: userPrompt, provider: provider, temperature: temperature, onDelta: onDelta)
            case .anthropic:
                (output, stats) = try await streamAnthropic(start: start, systemPrompt: systemPrompt, userPrompt: userPrompt, provider: provider, temperature: temperature, onDelta: onDelta)
            case .gemini:
                (output, stats) = try await streamGemini(start: start, systemPrompt: systemPrompt, userPrompt: userPrompt, provider: provider, temperature: temperature, onDelta: onDelta)
            }

            AppDiagnostics.logger.log(
                .info,
                module: "llm",
                event: "request_completed",
                traceId: trace,
                fields: [
                    "purpose": .string(purpose),
                    "preset": .string(preset),
                    "protocol": .string(proto),
                    "model": .string(model),
                    "endpoint_kind": .string(epKind),
                    "first_chunk_ms": .integer(stats.firstChunkMS),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    "chunk_count": .integer(stats.chunkCount),
                    "output_chars": .integer(Int64(output.count)),
                    "non_stream_fallback": .bool(stats.nonStreamFallback),
                ]
            )
            return output
        } catch {
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            if AppDiagnostics.isCancellation(error) {
                AppDiagnostics.logger.log(
                    .debug,
                    module: "llm",
                    event: "request_cancelled",
                    traceId: trace,
                    fields: [
                        "purpose": .string(purpose),
                        "preset": .string(preset),
                        "model": .string(model),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
            } else {
                AppDiagnostics.logger.log(
                    .error,
                    module: "llm",
                    event: "request_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "purpose": .string(purpose),
                        "preset": .string(preset),
                        "protocol": .string(proto),
                        "model": .string(model),
                        "endpoint_kind": .string(epKind),
                        "elapsed_ms": .integer(elapsed),
                    ])
                )
            }
            throw error
        }
    }

    private func streamOpenAI(
        start: Double,
        systemPrompt: String,
        userPrompt: String,
        provider: LLMProviderConfig,
        temperature: Double,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (String, LLMStreamStats) {
        let apiKey = (KeychainStore.load(account: provider.keychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if apiKey.isEmpty && !Self.allowsKeylessLocalEndpoint(provider.baseURL) {
            throw LLMExplainError.missingAPIKey(provider.name)
        }

        let base = provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpointStr = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
        guard let url = URL(string: endpointStr) else {
            throw LLMExplainError.invalidEndpoint(endpointStr)
        }
        let cleanModel = provider.model.trimmingCharacters(in: .whitespacesAndNewlines)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if provider.presetId == "openrouter" {
            req.setValue("Any Read iOS", forHTTPHeaderField: "X-Title")
        }

        let body: [String: Any] = [
            "model": cleanModel,
            "stream": true,
            "temperature": temperature,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw LLMExplainError.httpFailure(0, "非 HTTP 响应")
        }
        if !(200...299).contains(http.statusCode) {
            let errText = try await readNon2xxErrorBody(from: bytes)
            throw LLMExplainError.httpFailure(http.statusCode, errText)
        }

        return try await consumeSSEOrFallbackJSONStream(
            bytes: bytes,
            httpStatus: http.statusCode,
            start: start,
            extractPayload: { data, eventType in
                try Self.extractOpenAIChunkOrThrow(data, eventType: eventType, httpStatus: http.statusCode)
            },
            onDelta: onDelta
        )
    }

    private nonisolated static func extractOpenAIChunkOrThrow(
        _ data: Data,
        eventType: String,
        httpStatus: Int
    ) throws -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let errInfo = extractStreamError(from: obj, eventType: eventType, defaultStatus: httpStatus) {
            throw LLMExplainError.httpFailure(errInfo.status, errInfo.message)
        }
        guard let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else {
            return nil
        }
        if let finishReason = first["finish_reason"] as? String, finishReason.lowercased() == "error" {
            throw LLMExplainError.httpFailure(httpStatus, "模型流式输出异常中断")
        }
        if let delta = first["delta"] as? [String: Any], let text = delta["content"] as? String {
            return text
        }
        if let message = first["message"] as? [String: Any], let text = message["content"] as? String {
            return text
        }
        return nil
    }

    private func streamAnthropic(
        start: Double,
        systemPrompt: String,
        userPrompt: String,
        provider: LLMProviderConfig,
        temperature: Double,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (String, LLMStreamStats) {
        let apiKey = (KeychainStore.load(account: provider.keychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw LLMExplainError.missingAPIKey(provider.name)
        }
        let base = provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpointStr = base.hasSuffix("/messages") ? base : "\(base)/v1/messages"
        guard let url = URL(string: endpointStr) else {
            throw LLMExplainError.invalidEndpoint(endpointStr)
        }
        let cleanModel = provider.model.trimmingCharacters(in: .whitespacesAndNewlines)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = [
            "model": cleanModel,
            "max_tokens": userPrompt.count > 1200 ? 4096 : 1024,
            "temperature": temperature,
            "stream": true,
            "system": systemPrompt,
            "messages": [
                ["role": "user", "content": userPrompt],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw LLMExplainError.httpFailure(0, "非 HTTP 响应")
        }
        if !(200...299).contains(http.statusCode) {
            let errText = try await readNon2xxErrorBody(from: bytes)
            throw LLMExplainError.httpFailure(http.statusCode, errText)
        }

        return try await consumeSSEOrFallbackJSONStream(
            bytes: bytes,
            httpStatus: http.statusCode,
            start: start,
            extractPayload: { data, eventType in
                try Self.extractAnthropicChunkOrThrow(data, eventType: eventType, httpStatus: http.statusCode)
            },
            onDelta: onDelta
        )
    }

    private nonisolated static func extractAnthropicChunkOrThrow(
        _ data: Data,
        eventType: String,
        httpStatus: Int
    ) throws -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let errInfo = extractStreamError(from: obj, eventType: eventType, defaultStatus: httpStatus) {
            throw LLMExplainError.httpFailure(errInfo.status, errInfo.message)
        }
        let type = (obj["type"] as? String) ?? ""
        if type == "content_block_delta",
           let delta = obj["delta"] as? [String: Any],
           let text = delta["text"] as? String {
            return text
        }
        // Non-streaming Anthropic Messages response fallback
        if let blocks = obj["content"] as? [[String: Any]] {
            let combined = blocks.compactMap { $0["text"] as? String }.joined()
            if !combined.isEmpty { return combined }
        }
        return nil
    }

    private func streamGemini(
        start: Double,
        systemPrompt: String,
        userPrompt: String,
        provider: LLMProviderConfig,
        temperature: Double,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (String, LLMStreamStats) {
        let apiKey = (KeychainStore.load(account: provider.keychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw LLMExplainError.missingAPIKey(provider.name)
        }
        let base = provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let rawModel = provider.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedModel = rawModel.hasPrefix("models/") ? String(rawModel.dropFirst("models/".count)) : rawModel
        let safeModelChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")
        guard !strippedModel.isEmpty,
              let encodedModel = strippedModel.addingPercentEncoding(withAllowedCharacters: safeModelChars),
              encodedModel == strippedModel else {
            throw LLMExplainError.invalidEndpoint("\(base)/v1beta/models/\(strippedModel)")
        }
        let endpointStr = "\(base)/v1beta/models/\(encodedModel):streamGenerateContent?alt=sse"
        guard let url = URL(string: endpointStr) else {
            throw LLMExplainError.invalidEndpoint(endpointStr)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": systemPrompt]]],
            "contents": [
                ["role": "user", "parts": [["text": userPrompt]]],
            ],
            "generationConfig": [
                "temperature": temperature,
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw LLMExplainError.httpFailure(0, "非 HTTP 响应")
        }
        if !(200...299).contains(http.statusCode) {
            let errText = try await readNon2xxErrorBody(from: bytes)
            throw LLMExplainError.httpFailure(http.statusCode, errText)
        }

        return try await consumeSSEOrFallbackJSONStream(
            bytes: bytes,
            httpStatus: http.statusCode,
            start: start,
            extractPayload: { data, eventType in
                try Self.extractGeminiChunkOrThrow(data, eventType: eventType, httpStatus: http.statusCode)
            },
            onDelta: onDelta
        )
    }

    private nonisolated static func extractGeminiChunkOrThrow(
        _ data: Data,
        eventType: String,
        httpStatus: Int
    ) throws -> String? {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let objects: [[String: Any]]
        if let single = parsed as? [String: Any] {
            objects = [single]
        } else if let list = parsed as? [[String: Any]] {
            objects = list
        } else {
            return nil
        }
        var collected = ""
        for obj in objects {
            if let errInfo = extractStreamError(from: obj, eventType: eventType, defaultStatus: httpStatus) {
                throw LLMExplainError.httpFailure(errInfo.status, errInfo.message)
            }
            if let candidates = obj["candidates"] as? [[String: Any]],
               let contentObj = candidates.first?["content"] as? [String: Any],
               let parts = contentObj["parts"] as? [[String: Any]] {
                for part in parts {
                    if let text = part["text"] as? String, !text.isEmpty {
                        collected += text
                    }
                }
            }
        }
        return collected.isEmpty ? nil : collected
    }

    // MARK: - Strict `\n` (0x0A) UTF-8 SSE Framer & Multi-Line Non-SSE JSON Fallback

    private nonisolated static func extractStreamError(
        from obj: [String: Any],
        eventType: String,
        defaultStatus: Int
    ) -> (status: Int, message: String)? {
        let typeStr = (obj["type"] as? String)?.lowercased() ?? ""
        let isErrorEvent = (typeStr == "error" || eventType.lowercased() == "error")
        let rawError = obj["error"]
        let hasErrorField = (rawError != nil && !(rawError is NSNull))

        guard isErrorEvent || hasErrorField else { return nil }

        var resolvedStatus = defaultStatus > 0 ? defaultStatus : 500
        if let errDict = rawError as? [String: Any] {
            if let codeInt = errDict["code"] as? Int, (400...599).contains(codeInt) {
                resolvedStatus = codeInt
            }
            if let msg = errDict["message"] as? String, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (resolvedStatus, String(msg.prefix(240)))
            }
            if let errType = errDict["type"] as? String, !errType.isEmpty {
                return (resolvedStatus, String(errType.prefix(160)))
            }
        }
        if let errStr = rawError as? String, !errStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (resolvedStatus, String(errStr.prefix(240)))
        }
        if let topMsg = obj["message"] as? String, !topMsg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (resolvedStatus, String(topMsg.prefix(240)))
        }
        return (resolvedStatus, "AI 流式响应中断")
    }

    private func readNon2xxErrorBody(from bytes: URLSession.AsyncBytes, maxBytes: Int = 4096) async throws -> String {
        var raw = Data()
        raw.reserveCapacity(min(maxBytes, 512))
        for try await byte in bytes {
            raw.append(byte)
            if raw.count >= maxBytes { break }
        }
        if let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let errInfo = Self.extractStreamError(from: obj, eventType: "error", defaultStatus: 0) {
            return errInfo.message
        }
        let text = String(decoding: raw, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(300))
    }

    private func consumeSSEOrFallbackJSONStream(
        bytes: URLSession.AsyncBytes,
        httpStatus: Int,
        start: Double,
        extractPayload: (Data, String) throws -> String?,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (String, LLMStreamStats) {
        let maxFallbackBytes = 512 * 1024
        var lineBuffer = Data()
        lineBuffer.reserveCapacity(1024)
        var nonSSERawBody = Data()
        var sawSSEFrame = false
        var hitDoneSentinel = false
        var currentEventType = ""
        var pendingDataLines: [String] = []
        var full = ""
        var stats = LLMStreamStats()

        func emitExtracted(_ payloadData: Data, eventType: String, isFallback: Bool) throws {
            if let piece = try extractPayload(payloadData, eventType), !piece.isEmpty {
                if stats.firstChunkMS < 0 {
                    stats.firstChunkMS = AppDiagnostics.elapsedMS(since: start)
                }
                stats.chunkCount += 1
                if isFallback {
                    stats.nonStreamFallback = true
                }
                full += piece
                onDelta(piece)
            }
        }

        func flushPendingEvent() throws {
            guard !pendingDataLines.isEmpty else {
                currentEventType = ""
                return
            }
            let joined = pendingDataLines.joined(separator: "\n")
            pendingDataLines.removeAll(keepingCapacity: true)
            let evType = currentEventType
            currentEventType = ""
            if joined == "[DONE]" {
                hitDoneSentinel = true
                return
            }
            let data = Data(joined.utf8)
            try emitExtracted(data, eventType: evType, isFallback: false)
        }

        func processFramedLine(_ rawLine: String) throws {
            if rawLine.isEmpty {
                try flushPendingEvent()
                return
            }
            if rawLine.hasPrefix(":") {
                sawSSEFrame = true
                return
            }
            guard let colonIdx = rawLine.firstIndex(of: ":") else {
                return
            }
            let fieldName = String(rawLine[..<colonIdx])
            let afterColon = rawLine.index(after: colonIdx)
            var fieldValue = String(rawLine[afterColon...])
            if fieldValue.first == " " {
                fieldValue.removeFirst()
            }

            switch fieldName {
            case "event":
                sawSSEFrame = true
                currentEventType = fieldValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            case "id", "retry":
                sawSSEFrame = true
            case "data":
                sawSSEFrame = true
                let trimmedControl = fieldValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                if trimmedControl == "[DONE]" {
                    try flushPendingEvent()
                    hitDoneSentinel = true
                    return
                }
                if pendingDataLines.isEmpty {
                    let singleData = Data(fieldValue.utf8)
                    if (try? JSONSerialization.jsonObject(with: singleData)) != nil {
                        try emitExtracted(singleData, eventType: currentEventType, isFallback: false)
                        return
                    }
                }
                pendingDataLines.append(fieldValue)
                let combinedData = Data(pendingDataLines.joined(separator: "\n").utf8)
                if (try? JSONSerialization.jsonObject(with: combinedData)) != nil {
                    pendingDataLines.removeAll(keepingCapacity: true)
                    try emitExtracted(combinedData, eventType: currentEventType, isFallback: false)
                }
            default:
                break
            }
        }

        for try await byte in bytes {
            if !sawSSEFrame && nonSSERawBody.count < maxFallbackBytes {
                nonSSERawBody.append(byte)
            }
            if byte == 0x0A {
                if lineBuffer.last == 0x0D {
                    lineBuffer.removeLast()
                }
                let line = String(decoding: lineBuffer, as: UTF8.self)
                lineBuffer.removeAll(keepingCapacity: true)
                try processFramedLine(line)
                if hitDoneSentinel { break }
            } else {
                lineBuffer.append(byte)
            }
        }

        if !hitDoneSentinel && !lineBuffer.isEmpty {
            if lineBuffer.last == 0x0D {
                lineBuffer.removeLast()
            }
            let trailingLine = String(decoding: lineBuffer, as: UTF8.self)
            lineBuffer.removeAll(keepingCapacity: true)
            try processFramedLine(trailingLine)
        }
        if !hitDoneSentinel {
            try flushPendingEvent()
        }

        // Multi-line or single-line non-SSE JSON fallback (when gateway ignores `stream: true`)
        if !sawSSEFrame && full.isEmpty && !nonSSERawBody.isEmpty {
            try emitExtracted(nonSSERawBody, eventType: "", isFallback: true)
        }

        let cleaned = full.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw LLMExplainError.emptyResponse }
        return (cleaned, stats)
    }

    private func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LLMExplainError.httpFailure(0, "非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw LLMExplainError.httpFailure(http.statusCode, msg)
        }
    }
}
