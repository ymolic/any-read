import AnyDiagnostics
import Foundation

public struct TranslationResult: Equatable, Sendable {
    public let engineId: String
    public let engineName: String
    public let translatedText: String
    public let detectedSourceLang: String?
}

public enum TranslationError: LocalizedError, StructuredDiagnosticError, Sendable {
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case httpFailure(Int, String)
    case decodingFailure(String)
    case llmNotConfigured

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let name): return "尚未配置 \(name) 的 API Key，请在「设置 → 翻译引擎」填写"
        case .invalidEndpoint(let url): return "无效的接口地址：\(url)"
        case .httpFailure(let code, let msg): return "翻译请求失败 (HTTP \(code))：\(msg)"
        case .decodingFailure(let msg): return "翻译结果解析失败：\(msg)"
        case .llmNotConfigured: return "尚未配置可用的 AI Provider，请在「设置 → AI 精讲引擎」填写 API Key"
        }
    }

    public var diagnosticDomain: String { "translation" }

    public var diagnosticCode: String {
        switch self {
        case .missingAPIKey: return "missing_auth"
        case .invalidEndpoint: return "invalid_endpoint"
        case .httpFailure(let code, _): return "http_\(code)"
        case .decodingFailure: return "decode_failed"
        case .llmNotConfigured: return "llm_not_configured"
        }
    }

    public var diagnosticHTTPStatus: Int? {
        if case .httpFailure(let code, _) = self { return code }
        return nil
    }
}

/// Multi-engine translation client supporting DeepL (Free/Pro + free `context` disambiguation),
/// DeepLX, Azure Translator, Google Cloud Translate, Caiyun, NiuTrans, and LLM fast-translate.
public actor TranslationService {
    public static let shared = TranslationService()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: SameOriginAPIRedirectDelegate(), delegateQueue: nil)
    }()

    public func translate(
        text: String,
        context: String?,
        config: TranslationProviderConfig,
        activeLLM: LLMProviderConfig?,
        traceId: String? = nil
    ) async throws -> TranslationResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TranslationResult(engineId: config.kind.rawValue, engineName: config.kind.shortName, translatedText: "", detectedSourceLang: nil)
        }

        let trace = traceId ?? AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let resolvedEpKind = resolvedEndpointKind(config: config, activeLLM: activeLLM)
        let ctxTrimmed = context?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasContext = !ctxTrimmed.isEmpty && ctxTrimmed.lowercased() != trimmed.lowercased()

        AppDiagnostics.logger.log(
            .debug,
            module: "translate",
            event: "started",
            traceId: trace,
            fields: [
                "engine": .string(config.kind.rawValue),
                "endpoint_kind": .string(resolvedEpKind),
                "input_chars": .integer(Int64(trimmed.count)),
                "has_context": .bool(hasContext),
                "context_chars": .integer(Int64(hasContext ? ctxTrimmed.count : 0)),
            ]
        )

        do {
            let result: TranslationResult
            switch config.kind {
            case .deepl:
                result = try await translateDeepL(text: trimmed, context: context, config: config)
            case .deeplx:
                result = try await translateDeepLX(text: trimmed, config: config)
            case .azure:
                result = try await translateAzure(text: trimmed, config: config)
            case .google:
                result = try await translateGoogle(text: trimmed, config: config)
            case .caiyun:
                result = try await translateCaiyun(text: trimmed, config: config)
            case .niutrans:
                result = try await translateNiuTrans(text: trimmed, config: config)
            case .llm:
                guard let llm = activeLLM,
                      (llm.hasAPIKey || (llm.protocolKind == .openAICompatible && LLMExplainService.allowsKeylessLocalEndpoint(llm.baseURL))) else {
                    throw TranslationError.llmNotConfigured
                }
                let output = try await LLMExplainService.shared.fastTranslate(text: trimmed, context: context, provider: llm, traceId: trace)
                result = TranslationResult(
                    engineId: "llm:\(llm.engineIdentifier)",
                    engineName: "AI(\(llm.name))",
                    translatedText: output,
                    detectedSourceLang: "EN"
                )
            }
            AppDiagnostics.logger.log(
                .debug,
                module: "translate",
                event: "succeeded",
                traceId: trace,
                fields: [
                    "engine": .string(config.kind.rawValue),
                    "endpoint_kind": .string(resolvedEpKind),
                    "input_chars": .integer(Int64(trimmed.count)),
                    "output_chars": .integer(Int64(result.translatedText.count)),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            return result
        } catch {
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            if AppDiagnostics.isCancellation(error) {
                AppDiagnostics.logger.log(
                    .debug,
                    module: "translate",
                    event: "cancelled",
                    traceId: trace,
                    fields: [
                        "engine": .string(config.kind.rawValue),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
            } else {
                AppDiagnostics.logger.log(
                    .error,
                    module: "translate",
                    event: "failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "engine": .string(config.kind.rawValue),
                        "endpoint_kind": .string(resolvedEpKind),
                        "input_chars": .integer(Int64(trimmed.count)),
                        "elapsed_ms": .integer(elapsed),
                    ])
                )
            }
            throw error
        }
    }

    public func testConnection(config: TranslationProviderConfig, activeLLM: LLMProviderConfig?) async throws -> String {
        let trace = AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        AppDiagnostics.logger.log(
            .info,
            module: "translate",
            event: "connectivity_test_started",
            traceId: trace,
            fields: [
                "engine": .string(config.kind.rawValue),
                "endpoint_kind": .string(resolvedEndpointKind(config: config, activeLLM: activeLLM)),
            ]
        )
        do {
            let res = try await translate(
                text: "At the end of the day, small tools make life easier.",
                context: nil,
                config: config,
                activeLLM: activeLLM,
                traceId: trace
            )
            var output = res.translatedText
            if config.kind == .deepl, let usage = try? await fetchDeepLUsage(config: config, traceId: trace) {
                output = "\(res.translatedText)\n（额度：已用 \(usage.used.formatted()) / \(usage.limit.formatted()) 字符）"
            }
            AppDiagnostics.logger.log(
                .info,
                module: "translate",
                event: "connectivity_test_succeeded",
                traceId: trace,
                fields: [
                    "engine": .string(config.kind.rawValue),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            return output
        } catch {
            AppDiagnostics.logger.log(
                .warning,
                module: "translate",
                event: "connectivity_test_failed",
                traceId: trace,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "engine": .string(config.kind.rawValue),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
            throw error
        }
    }

    private nonisolated static func isOfficialDeepLBaseURL(_ rawBase: String) -> Bool {
        let trimmed = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard let host = URL(string: trimmed)?.host?.lowercased() else { return false }
        return host == "api-free.deepl.com" || host == "api.deepl.com"
    }

    public func fetchDeepLUsage(config: TranslationProviderConfig, traceId: String? = nil) async throws -> (used: Int, limit: Int) {
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()
        let apiKey = (KeychainStore.load(account: config.kind.keychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw TranslationError.missingAPIKey(config.kind.displayName)
        }
        var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isOfficialDeepLBaseURL(base) {
            base = apiKey.hasSuffix(":fx") ? "https://api-free.deepl.com" : "https://api.deepl.com"
        }
        let cleanBase = base
            .replacingOccurrences(of: "/v2/translate", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(cleanBase)/v2/usage") else {
            throw TranslationError.invalidEndpoint(cleanBase)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: req)
            try validateHTTP(response, data: data)
            struct UsageResp: Decodable {
                let character_count: Int
                let character_limit: Int
            }
            let u = try JSONDecoder().decode(UsageResp.self, from: data)
            let pct = u.character_limit > 0 ? Int64((Double(u.character_count) / Double(u.character_limit) * 100.0).rounded()) : 0
            AppDiagnostics.logger.log(
                .debug,
                module: "translate",
                event: "deepl_usage_checked",
                traceId: trace,
                fields: [
                    "endpoint_kind": .string(AppDiagnostics.endpointKind(cleanBase)),
                    "used_pct": .integer(pct),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            return (u.character_count, u.character_limit)
        } catch {
            AppDiagnostics.logger.log(
                .warning,
                module: "translate",
                event: "deepl_usage_failed",
                traceId: trace,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "endpoint_kind": .string(AppDiagnostics.endpointKind(cleanBase)),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
            throw error
        }
    }

    private func resolvedEndpointKind(config: TranslationProviderConfig, activeLLM: LLMProviderConfig?) -> String {
        switch config.kind {
        case .llm:
            return activeLLM.map { AppDiagnostics.endpointKind($0.baseURL) } ?? "none"
        case .deepl:
            let base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.isOfficialDeepLBaseURL(base) {
                let key = (KeychainStore.load(account: config.kind.keychainAccount) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return key.hasSuffix(":fx") ? "deepl_free" : "deepl_pro"
            }
            return AppDiagnostics.endpointKind(base)
        default:
            return AppDiagnostics.endpointKind(config.baseURL)
        }
    }

    // MARK: - DeepL Official API (auto Free vs Pro endpoint + free `context` parameter!)

    private func translateDeepL(text: String, context: String?, config: TranslationProviderConfig) async throws -> TranslationResult {
        let apiKey = (KeychainStore.load(account: config.kind.keychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw TranslationError.missingAPIKey(config.kind.displayName)
        }

        // Auto-resolve official Free vs Pro endpoint unless user specified a custom proxy host
        var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isOfficialDeepLBaseURL(base) {
            base = apiKey.hasSuffix(":fx") ? "https://api-free.deepl.com" : "https://api.deepl.com"
        }
        let endpointStr = base.hasSuffix("/v2/translate")
            ? base
            : base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v2/translate"

        guard let url = URL(string: endpointStr) else {
            throw TranslationError.invalidEndpoint(endpointStr)
        }

        var payload: [String: Any] = [
            "text": [text],
            "target_lang": "ZH",
        ]
        // DeepL `context` parameter is NOT billed and greatly improves disambiguation for tapped phrases/words!
        if config.useContextParam,
           let ctx = context?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ctx.isEmpty,
           ctx.lowercased() != text.lowercased() {
            payload["context"] = String(ctx.prefix(1500))
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)

        struct Resp: Decodable {
            struct Item: Decodable {
                let text: String
                let detected_source_language: String?
            }
            let translations: [Item]
        }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        guard let first = decoded.translations.first else {
            throw TranslationError.decodingFailure("DeepL 未返回译文")
        }
        return TranslationResult(
            engineId: "deepl",
            engineName: "DeepL",
            translatedText: first.text.trimmingCharacters(in: .whitespacesAndNewlines),
            detectedSourceLang: first.detected_source_language
        )
    }

    // MARK: - DeepLX / Custom DeepL-compatible proxy

    private func translateDeepLX(text: String, config: TranslationProviderConfig) async throws -> TranslationResult {
        let rawURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL) else {
            throw TranslationError.invalidEndpoint(rawURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = KeychainStore.load(account: config.kind.keychainAccount), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "text": text,
            "source_lang": "EN",
            "target_lang": "ZH",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)

        struct Resp: Decodable {
            let data: String?
            let message: String?
        }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        guard let result = decoded.data, !result.isEmpty else {
            throw TranslationError.decodingFailure(decoded.message ?? "DeepLX 未返回译文")
        }
        return TranslationResult(engineId: "deeplx", engineName: "DeepLX", translatedText: result, detectedSourceLang: "EN")
    }

    // MARK: - Microsoft Azure Translator

    private func translateAzure(text: String, config: TranslationProviderConfig) async throws -> TranslationResult {
        guard let apiKey = KeychainStore.load(account: config.kind.keychainAccount), !apiKey.isEmpty else {
            throw TranslationError.missingAPIKey(config.kind.displayName)
        }
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpointStr = "\(base)/translate?api-version=3.0&to=zh-Hans"
        guard let url = URL(string: endpointStr) else {
            throw TranslationError.invalidEndpoint(endpointStr)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        let region = config.region.trimmingCharacters(in: .whitespacesAndNewlines)
        if !region.isEmpty {
            req.setValue(region, forHTTPHeaderField: "Ocp-Apim-Subscription-Region")
        }
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [["Text": text]])

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)

        struct RespItem: Decodable {
            struct Trans: Decodable { let text: String }
            let translations: [Trans]
        }
        let decoded = try JSONDecoder().decode([RespItem].self, from: data)
        guard let first = decoded.first?.translations.first?.text else {
            throw TranslationError.decodingFailure("Azure 未返回译文")
        }
        return TranslationResult(engineId: "azure", engineName: "Azure", translatedText: first, detectedSourceLang: "EN")
    }

    // MARK: - Google Cloud Translation v2

    private func translateGoogle(text: String, config: TranslationProviderConfig) async throws -> TranslationResult {
        let apiKey = (KeychainStore.load(account: config.kind.keychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw TranslationError.missingAPIKey(config.kind.displayName)
        }
        let base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty,
              var comps = URLComponents(string: base),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = comps.host,
              !host.isEmpty else {
            throw TranslationError.invalidEndpoint(base)
        }
        if let items = comps.queryItems {
            let filtered = items.filter { $0.name.lowercased() != "key" }
            comps.queryItems = filtered.isEmpty ? nil : filtered
        }
        guard let url = comps.url else {
            throw TranslationError.invalidEndpoint(base)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "q": text,
            "target": "zh-CN",
            "format": "text",
        ])

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)

        struct Resp: Decodable {
            struct DataBox: Decodable {
                struct Item: Decodable {
                    let translatedText: String
                    let detectedSourceLanguage: String?
                }
                let translations: [Item]
            }
            let data: DataBox
        }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        guard let first = decoded.data.translations.first else {
            throw TranslationError.decodingFailure("Google Translate 未返回译文")
        }
        return TranslationResult(
            engineId: "google",
            engineName: "Google",
            translatedText: first.translatedText,
            detectedSourceLang: first.detectedSourceLanguage
        )
    }

    // MARK: - Caiyun Translator (彩云小译)

    private func translateCaiyun(text: String, config: TranslationProviderConfig) async throws -> TranslationResult {
        guard let token = KeychainStore.load(account: config.kind.keychainAccount), !token.isEmpty else {
            throw TranslationError.missingAPIKey(config.kind.displayName)
        }
        let rawURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL) else {
            throw TranslationError.invalidEndpoint(rawURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("token \(token)", forHTTPHeaderField: "x-authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "source": [text],
            "trans_type": "auto2zh",
            "request_id": UUID().uuidString,
            "detect": true,
        ])

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)

        struct Resp: Decodable { let target: [String]? }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        guard let first = decoded.target?.first, !first.isEmpty else {
            throw TranslationError.decodingFailure("彩云小译未返回译文")
        }
        return TranslationResult(engineId: "caiyun", engineName: "彩云小译", translatedText: first, detectedSourceLang: "EN")
    }

    // MARK: - NiuTrans (小牛翻译)

    private func translateNiuTrans(text: String, config: TranslationProviderConfig) async throws -> TranslationResult {
        guard let apiKey = KeychainStore.load(account: config.kind.keychainAccount), !apiKey.isEmpty else {
            throw TranslationError.missingAPIKey(config.kind.displayName)
        }
        let rawURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL) else {
            throw TranslationError.invalidEndpoint(rawURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "from": "en",
            "to": "zh",
            "apikey": apiKey,
            "src_text": text,
        ])

        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)

        struct Resp: Decodable {
            let tgt_text: String?
            let error_msg: String?
        }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        guard let res = decoded.tgt_text, !res.isEmpty else {
            throw TranslationError.decodingFailure(decoded.error_msg ?? "小牛翻译未返回译文")
        }
        return TranslationResult(engineId: "niutrans", engineName: "小牛翻译", translatedText: res, detectedSourceLang: "EN")
    }

    private func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.httpFailure(0, "非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let snippet = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw TranslationError.httpFailure(http.statusCode, snippet.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: http.statusCode) : snippet)
        }
    }
}
