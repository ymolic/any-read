import AnyDiagnostics
import Foundation

public struct ServerAuthStatus: Decodable, Sendable {
    public let ok: Bool
    public let initialized: Bool
    public let setupTokenRequired: Bool
    public let remoteMcpUrl: String?
    public let consoleUrl: String?

    enum CodingKeys: String, CodingKey {
        case ok, initialized
        case setupTokenRequired = "setup_token_required"
        case remoteMcpUrl = "remote_mcp_url"
        case consoleUrl = "console_url"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? true
        self.initialized = try c.decode(Bool.self, forKey: .initialized)
        self.setupTokenRequired = (try? c.decode(Bool.self, forKey: .setupTokenRequired)) ?? false
        self.remoteMcpUrl = try? c.decode(String.self, forKey: .remoteMcpUrl)
        self.consoleUrl = try? c.decode(String.self, forKey: .consoleUrl)
    }
}

public struct ServerAuthUser: Decodable, Sendable {
    public let id: String
    public let username: String
}

public struct ServerAuthSession: Decodable, Sendable {
    public let ok: Bool
    public let token: String
    public let user: ServerAuthUser
}

public struct ServerSpeechCapabilities: Decodable, Equatable, Sendable {
    public let ffmpegAvailable: Bool
    public let groqEnabled: Bool
    public let groqConfigured: Bool
    public let groqModel: String
    public let deepgramEnabled: Bool
    public let deepgramConfigured: Bool
    public let defaultVoiceId: String
    public let alignmentPriority: String
    public let asrReady: Bool
    public let ttsReady: Bool

    enum CodingKeys: String, CodingKey {
        case ffmpegAvailable = "ffmpeg_available"
        case groqEnabled = "groq_enabled"
        case groqConfigured = "groq_configured"
        case groqModel = "groq_model"
        case deepgramEnabled = "deepgram_enabled"
        case deepgramConfigured = "deepgram_configured"
        case defaultVoiceId = "default_voice_id"
        case alignmentPriority = "alignment_priority"
        case asrReady = "asr_ready"
        case ttsReady = "tts_ready"
    }
}

public struct ServerWhoami: Decodable, Sendable {
    public let ok: Bool
    public let label: String
    public let username: String?
    public let scopes: [String]
    public let defaultSubmittedBy: String
    public let speechCapabilities: ServerSpeechCapabilities?

    enum CodingKeys: String, CodingKey {
        case ok, label, username, scopes
        case defaultSubmittedBy = "default_submitted_by"
        case speechCapabilities = "speech_capabilities"
    }
}

public enum AnyReadAPIError: LocalizedError, StructuredDiagnosticError, Sendable {
    case notConfigured
    case invalidURL(String)
    case insecurePlaintextHTTP
    case originMismatch
    case httpError(Int, String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "请先登录 Any Read 账号"
        case .invalidURL(let s): return "无效的服务端地址：\(s)"
        case .insecurePlaintextHTTP: return "安全限制：公网地址必须使用 https://（明文 http:// 仅限本机与私有局域网）"
        case .originMismatch: return "当前服务端地址已变更，请重新登录对应服务器"
        case .httpError(let code, let msg): return "服务端错误 (\(code))：\(msg)"
        }
    }

    public var diagnosticDomain: String { "anyread_api" }

    public var diagnosticCode: String {
        switch self {
        case .notConfigured: return "not_configured"
        case .invalidURL: return "invalid_url"
        case .insecurePlaintextHTTP: return "insecure_http"
        case .originMismatch: return "origin_mismatch"
        case .httpError(let code, _): return "http_\(code)"
        }
    }

    public var diagnosticHTTPStatus: Int? {
        if case .httpError(let code, _) = self { return code }
        return nil
    }
}

public final class SameOriginAPIRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    public override init() {
        super.init()
    }

    public static func originTuple(_ url: URL?) -> (String, String, Int)? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let rawHost = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased(),
              !rawHost.isEmpty else {
            return nil
        }
        return (scheme, rawHost, url.port ?? (scheme == "https" ? 443 : 80))
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let orig = Self.originTuple(task.originalRequest?.url),
           let dest = Self.originTuple(request.url),
           orig == dest {
            completionHandler(request)
            return
        }
        // Never follow cross-origin redirects with API requests or provider credentials.
        completionHandler(nil)
    }
}

private final class TokenOriginRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var bindings: [String: String] = [:]

    func bind(token: String, toOrigin rawOrigin: String) {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOrigin = ServerOriginGuard.canonicalOrigin(for: rawOrigin)
            ?? rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanToken.isEmpty, !cleanOrigin.isEmpty, cleanOrigin != ServerOriginGuard.localUnboundBucketKey else {
            return
        }
        let digest = ServerOriginGuard.originDigestHex(cleanToken)
        lock.lock()
        bindings[digest] = cleanOrigin
        lock.unlock()
    }

    func unbind(token: String) {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }
        let digest = ServerOriginGuard.originDigestHex(cleanToken)
        lock.lock()
        bindings.removeValue(forKey: digest)
        lock.unlock()
    }

    func boundOrigin(forToken token: String) -> String? {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return nil }
        let digest = ServerOriginGuard.originDigestHex(cleanToken)
        lock.lock()
        defer { lock.unlock() }
        return bindings[digest]
    }

    func clearAll() {
        lock.lock()
        bindings.removeAll()
        lock.unlock()
    }
}

public actor AnyReadAPIClient {
    public static let shared = AnyReadAPIClient()

    private static let safeSegmentChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    public nonisolated static func encodePathSegment(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: safeSegmentChars),
              !encoded.isEmpty else {
            throw AnyReadAPIError.invalidURL(raw)
        }
        return encoded
    }

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 18
        cfg.timeoutIntervalForResource = 35
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: SameOriginAPIRedirectDelegate(), delegateQueue: nil)
    }()

    private let mediaSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 240
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: SameOriginAPIRedirectDelegate(), delegateQueue: nil)
    }()

    private let tokenRegistry = TokenOriginRegistry()

    public init() {}

    public nonisolated func bindToken(_ token: String, toOrigin origin: String) {
        tokenRegistry.bind(token: token, toOrigin: origin)
    }

    public nonisolated func unbindToken(_ token: String) {
        tokenRegistry.unbind(token: token)
    }

    public nonisolated func boundOrigin(forToken token: String) -> String? {
        tokenRegistry.boundOrigin(forToken: token)
    }

    public nonisolated func resetTokenBindingsForTesting() {
        tokenRegistry.clearAll()
    }

    public nonisolated static func validateRequestTarget(
        baseURL: String,
        path: String,
        token: String?,
        boundOriginForToken: (String) -> String?
    ) throws -> (url: URL, cleanBase: String, origin: String) {
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleanBase.isEmpty else { throw AnyReadAPIError.notConfigured }
        guard let origin = ServerOriginGuard.canonicalOrigin(for: cleanBase) else {
            throw AnyReadAPIError.invalidURL(cleanBase)
        }
        guard ServerOriginGuard.isTransportAllowed(for: cleanBase) else {
            throw AnyReadAPIError.insecurePlaintextHTTP
        }
        if let token {
            let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanToken.isEmpty else { throw AnyReadAPIError.notConfigured }
            // Strictly fail-closed: an unbound token or a token bound to a different origin is rejected immediately.
            guard let boundOrigin = boundOriginForToken(cleanToken),
                  boundOrigin == origin else {
                throw AnyReadAPIError.originMismatch
            }
        }
        guard let url = URL(string: cleanBase + path),
              ServerOriginGuard.canonicalOrigin(for: url.absoluteString) == origin else {
            throw AnyReadAPIError.invalidURL(cleanBase + path)
        }
        return (url, cleanBase, origin)
    }

    private nonisolated static func buildPathWithQuery(_ path: String, queryItems: [URLQueryItem]) -> String {
        var comps = URLComponents()
        comps.path = path
        comps.queryItems = queryItems
        let encodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        if let encodedQuery, !encodedQuery.isEmpty {
            return "\(path)?\(encodedQuery)"
        }
        return path
    }

    private func verifyValidatedURL(baseURL: String, path: String, token: String?) throws -> (url: URL, cleanBase: String, origin: String) {
        try Self.validateRequestTarget(
            baseURL: baseURL,
            path: path,
            token: token,
            boundOriginForToken: { tokenRegistry.boundOrigin(forToken: $0) }
        )
    }

    public func fetchAuthStatus(baseURL: String, traceId: String? = nil) async throws -> ServerAuthStatus {
        let data = try await sendPublic(baseURL: baseURL, path: "/auth/status", route: "auth_status", method: "GET", body: nil, traceId: traceId)
        return try JSONDecoder().decode(ServerAuthStatus.self, from: data)
    }

    public func register(
        baseURL: String,
        username: String,
        password: String,
        deviceName: String,
        setupToken: String? = nil,
        traceId: String? = nil
    ) async throws -> ServerAuthSession {
        var payload: [String: Any] = [
            "username": username,
            "password": password,
            "device_name": deviceName,
        ]
        if let st = setupToken?.trimmingCharacters(in: .whitespacesAndNewlines), !st.isEmpty {
            payload["setup_token"] = st
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (_, _, origin) = try verifyValidatedURL(baseURL: baseURL, path: "/auth/register", token: nil)
        let data = try await sendPublic(baseURL: baseURL, path: "/auth/register", route: "auth_register", method: "POST", body: body, traceId: traceId)
        let session = try JSONDecoder().decode(ServerAuthSession.self, from: data)
        bindToken(session.token, toOrigin: origin)
        return session
    }

    public func login(baseURL: String, username: String, password: String, deviceName: String, traceId: String? = nil) async throws -> ServerAuthSession {
        let body = try JSONSerialization.data(withJSONObject: [
            "username": username,
            "password": password,
            "device_name": deviceName,
        ])
        let (_, _, origin) = try verifyValidatedURL(baseURL: baseURL, path: "/auth/login", token: nil)
        let data = try await sendPublic(baseURL: baseURL, path: "/auth/login", route: "auth_login", method: "POST", body: body, traceId: traceId)
        let session = try JSONDecoder().decode(ServerAuthSession.self, from: data)
        bindToken(session.token, toOrigin: origin)
        return session
    }

    public func logout(baseURL: String, token: String, traceId: String? = nil) async throws {
        _ = try await send(baseURL: baseURL, token: token, path: "/auth/logout", route: "auth_logout", method: "POST", body: nil, traceId: traceId)
    }

    public func whoami(baseURL: String, token: String, traceId: String? = nil) async throws -> ServerWhoami {
        let data = try await send(baseURL: baseURL, token: token, path: "/whoami", route: "whoami", method: "GET", body: nil, traceId: traceId)
        return try JSONDecoder().decode(ServerWhoami.self, from: data)
    }

    public func fetchSpeechConfig(baseURL: String, token: String, traceId: String? = nil) async throws -> ServerSpeechCapabilities {
        let data = try await send(baseURL: baseURL, token: token, path: "/speech/config", route: "speech_config_get", method: "GET", body: nil, traceId: traceId)
        struct Resp: Decodable { let config: ServerSpeechCapabilities }
        return try JSONDecoder().decode(Resp.self, from: data).config
    }

    public func updateSpeechConfig(
        groqEnabled: Bool,
        groqKey: String?,
        groqModel: String,
        clearGroqKey: Bool = false,
        deepgramEnabled: Bool,
        deepgramKey: String?,
        defaultVoiceId: String,
        clearDeepgramKey: Bool = false,
        alignmentPriority: String,
        baseURL: String,
        token: String,
        traceId: String? = nil
    ) async throws -> ServerSpeechCapabilities {
        var payload: [String: Any] = [
            "groq_enabled": groqEnabled,
            "groq_model": groqModel,
            "deepgram_enabled": deepgramEnabled,
            "default_voice_id": defaultVoiceId,
            "alignment_priority": alignmentPriority,
        ]
        if clearGroqKey {
            payload["clear_groq_key"] = true
        } else if let gk = groqKey?.trimmingCharacters(in: .whitespacesAndNewlines), !gk.isEmpty {
            payload["groq_api_key"] = gk
        }
        if clearDeepgramKey {
            payload["clear_deepgram_key"] = true
        } else if let dk = deepgramKey?.trimmingCharacters(in: .whitespacesAndNewlines), !dk.isEmpty {
            payload["deepgram_api_key"] = dk
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await send(baseURL: baseURL, token: token, path: "/speech/config", route: "speech_config_put", method: "PUT", body: body, traceId: traceId)
        struct Resp: Decodable { let config: ServerSpeechCapabilities }
        return try JSONDecoder().decode(Resp.self, from: data).config
    }

    public func fetchArticles(baseURL: String, token: String, traceId: String? = nil) async throws -> [ReadArticle] {
        struct Page: Decodable {
            let articles: [ReadArticle]
            let next_cursor: String?
            let total: Int?
        }
        var result: [ReadArticle] = []
        var cursor = ""
        repeat {
            let path = Self.buildPathWithQuery(
                "/articles",
                queryItems: [
                    URLQueryItem(name: "limit", value: "100"),
                    URLQueryItem(name: "offset", value: String(result.count)),
                    URLQueryItem(name: "sync_after", value: cursor),
                ]
            )
            let data = try await send(baseURL: baseURL, token: token, path: path, route: "articles_list", method: "GET", body: nil, traceId: traceId)
            let page = try JSONDecoder().decode(Page.self, from: data)
            result.append(contentsOf: page.articles)
            if let next = page.next_cursor {
                guard next > cursor else { throw URLError(.cannotParseResponse) }
                cursor = next
            } else if result.count >= (page.total ?? result.count) || page.articles.isEmpty {
                break
            }
        } while true
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }.sorted {
            if $0.isStarred != $1.isStarred { return $0.isStarred }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }
    }

    public func fetchArticleDetail(id: String, baseURL: String, token: String, traceId: String? = nil) async throws -> ReadArticle {
        let safeId = try Self.encodePathSegment(id)
        let data = try await send(baseURL: baseURL, token: token, path: "/articles/\(safeId)", route: "article_detail", method: "GET", body: nil, traceId: traceId)
        struct Resp: Decodable { let article: ReadArticle }
        return try JSONDecoder().decode(Resp.self, from: data).article
    }

    public func uploadArticle(payloadData: Data, baseURL: String, token: String, traceId: String? = nil) async throws -> ReadArticle {
        let data = try await send(baseURL: baseURL, token: token, path: "/articles", route: "article_upload", method: "POST", body: payloadData, traceId: traceId)
        struct Resp: Decodable { let article: ReadArticle }
        return try JSONDecoder().decode(Resp.self, from: data).article
    }

    public func deleteArticle(id: String, baseURL: String, token: String, traceId: String? = nil) async throws {
        let safeId = try Self.encodePathSegment(id)
        _ = try await send(baseURL: baseURL, token: token, path: "/articles/\(safeId)", route: "article_delete", method: "DELETE", body: nil, traceId: traceId)
    }

    public func uploadArticleAudio(
        articleId: String,
        fileURL: URL,
        mimeType: String,
        audioSource: ArticleAudioSource,
        durationSec: Int?,
        baseURL: String,
        token: String,
        traceId: String? = nil
    ) async throws -> ReadArticle {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeId = try Self.encodePathSegment(articleId)
        let path = "/articles/\(safeId)/audio"
        let (url, cleanBase, _) = try verifyValidatedURL(baseURL: baseURL, path: path, token: cleanToken)

        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(audioSource.rawValue.isEmpty ? "original" : audioSource.rawValue, forHTTPHeaderField: "X-Audio-Source")
        if let durationSec, durationSec >= 0 {
            req.setValue(String(durationSec), forHTTPHeaderField: "X-Audio-Duration-Sec")
        }

        let start = AppDiagnostics.nowMonotonic()
        let endpointKind = AppDiagnostics.endpointKind(cleanBase)
        let reqBytes = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)

        do {
            let (data, response) = try await mediaSession.upload(for: req, fromFile: fileURL)
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            guard let http = response as? HTTPURLResponse else {
                throw AnyReadAPIError.httpError(0, "非 HTTP 响应")
            }
            guard (200...299).contains(http.statusCode) else {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "api",
                    event: "request_failed",
                    traceId: traceId,
                    fields: [
                        "route": .string("article_audio_upload"),
                        "method": .string("PUT"),
                        "endpoint_kind": .string(endpointKind),
                        "http_status": .integer(Int64(http.statusCode)),
                        "req_bytes": .integer(reqBytes),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
                struct ErrBody: Decodable { let error: String? }
                let msg = (try? JSONDecoder().decode(ErrBody.self, from: data))?.error
                    ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                throw AnyReadAPIError.httpError(http.statusCode, msg)
            }
            AppDiagnostics.logger.log(
                .info,
                module: "api",
                event: "request_succeeded",
                traceId: traceId,
                fields: [
                    "route": .string("article_audio_upload"),
                    "method": .string("PUT"),
                    "endpoint_kind": .string(endpointKind),
                    "http_status": .integer(Int64(http.statusCode)),
                    "req_bytes": .integer(reqBytes),
                    "resp_bytes": .integer(Int64(data.count)),
                    "elapsed_ms": .integer(elapsed),
                ]
            )
            struct Resp: Decodable { let article: ReadArticle }
            return try JSONDecoder().decode(Resp.self, from: data).article
        } catch let apiErr as AnyReadAPIError {
            throw apiErr
        } catch {
            if !AppDiagnostics.isCancellation(error) {
                AppDiagnostics.logger.log(
                    .error,
                    module: "api",
                    event: "request_failed",
                    traceId: traceId,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "route": .string("article_audio_upload"),
                        "method": .string("PUT"),
                        "endpoint_kind": .string(endpointKind),
                        "req_bytes": .integer(reqBytes),
                    ])
                )
            }
            throw error
        }
    }

    public func patchArticleTimestamps(
        articleId: String,
        timestamps: [AlignedSentenceTimestamp],
        durationSec: Int?,
        baseURL: String,
        token: String,
        traceId: String? = nil
    ) async throws -> ReadArticle {
        let sentencesPayload: [[String: Any]] = timestamps.map { ts in
            [
                "id": ts.sentenceId,
                "paragraph_index": ts.paragraphIndex,
                "sentence_index": ts.sentenceIndex,
                "start_ms": ts.startMs,
                "end_ms": ts.endMs,
            ]
        }
        var dict: [String: Any] = ["sentences": sentencesPayload]
        if let durationSec {
            dict["duration_sec"] = durationSec
        }
        let body = try JSONSerialization.data(withJSONObject: dict)
        let safeId = try Self.encodePathSegment(articleId)
        let data = try await send(
            baseURL: baseURL,
            token: token,
            path: "/articles/\(safeId)/timestamps",
            route: "article_timestamps",
            method: "PATCH",
            body: body,
            traceId: traceId
        )
        struct Resp: Decodable { let article: ReadArticle }
        return try JSONDecoder().decode(Resp.self, from: data).article
    }

    public func clearArticleTimestamps(
        articleId: String,
        paragraphs: [ArticleParagraph],
        baseURL: String,
        token: String,
        traceId: String? = nil
    ) async throws -> ReadArticle {
        var sentencesPayload: [[String: Any]] = []
        for para in paragraphs {
            for sent in para.sentences {
                sentencesPayload.append([
                    "id": sent.id,
                    "paragraph_index": para.index,
                    "sentence_index": sent.index,
                    "start_ms": NSNull(),
                    "end_ms": NSNull(),
                ])
            }
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "duration_sec": NSNull(),
            "sentences": sentencesPayload,
        ])
        let safeId = try Self.encodePathSegment(articleId)
        let data = try await send(
            baseURL: baseURL,
            token: token,
            path: "/articles/\(safeId)/timestamps",
            route: "article_timestamps",
            method: "PATCH",
            body: body,
            traceId: traceId
        )
        struct Resp: Decodable { let article: ReadArticle }
        return try JSONDecoder().decode(Resp.self, from: data).article
    }

    public func deleteArticleAudio(
        articleId: String,
        baseURL: String,
        token: String,
        traceId: String? = nil
    ) async throws -> ReadArticle {
        let safeId = try Self.encodePathSegment(articleId)
        let data = try await send(
            baseURL: baseURL,
            token: token,
            path: "/articles/\(safeId)/audio",
            route: "article_audio_delete",
            method: "DELETE",
            body: nil,
            traceId: traceId
        )
        struct Resp: Decodable { let article: ReadArticle }
        return try JSONDecoder().decode(Resp.self, from: data).article
    }

    @discardableResult
    public func updateProgress(
        articleId: String,
        progress: Double,
        lastParagraphIndex: Int,
        isStarred: Bool? = nil,
        baseURL: String,
        token: String,
        traceId: String? = nil
    ) async throws -> Int64? {
        var dict: [String: Any] = [
            "read_progress": progress,
            "last_paragraph_index": lastParagraphIndex,
        ]
        if let isStarred { dict["is_starred"] = isStarred }
        let body = try JSONSerialization.data(withJSONObject: dict)
        let safeId = try Self.encodePathSegment(articleId)
        let data = try await send(baseURL: baseURL, token: token, path: "/articles/\(safeId)/progress", route: "article_progress", method: "PUT", body: body, traceId: traceId)
        struct ProgressResp: Decodable {
            struct ArticleStamp: Decodable {
                let updated_at: Int64?
            }
            let article: ArticleStamp?
        }
        return (try? JSONDecoder().decode(ProgressResp.self, from: data))?.article?.updated_at
    }

    public func saveAnnotation(
        articleId: String,
        scopeType: String,
        rangeKey: String,
        kind: String,
        engineId: String,
        sourceText: String,
        resultText: String,
        baseURL: String,
        token: String,
        traceId: String? = nil
    ) async throws -> ReadAnnotation {
        let dict: [String: Any] = [
            "scope_type": scopeType,
            "range_key": rangeKey,
            "kind": kind,
            "engine_id": engineId,
            "source_text": sourceText,
            "result_text": resultText,
        ]
        let body = try JSONSerialization.data(withJSONObject: dict)
        let safeId = try Self.encodePathSegment(articleId)
        let data = try await send(baseURL: baseURL, token: token, path: "/articles/\(safeId)/annotations", route: "article_annotation", method: "PUT", body: body, traceId: traceId)
        struct Resp: Decodable { let annotation: ReadAnnotation }
        return try JSONDecoder().decode(Resp.self, from: data).annotation
    }

    public func fetchVocab(baseURL: String, token: String, traceId: String? = nil) async throws -> [VocabItem] {
        struct Page: Decodable {
            let items: [VocabItem]
            let next_cursor: String?
        }
        var result: [VocabItem] = []
        var cursor = ""
        repeat {
            let path = Self.buildPathWithQuery(
                "/vocab",
                queryItems: [URLQueryItem(name: "sync_after", value: cursor)]
            )
            let data = try await send(baseURL: baseURL, token: token, path: path, route: "vocab_list", method: "GET", body: nil, traceId: traceId)
            let page = try JSONDecoder().decode(Page.self, from: data)
            result.append(contentsOf: page.items)
            guard let next = page.next_cursor else {
                // Legacy servers truncate at 2,000. Never apply that partial snapshot.
                if page.items.count == 2000 { throw URLError(.cannotParseResponse) }
                break
            }
            guard next > cursor else { throw URLError(.cannotParseResponse) }
            cursor = next
        } while true
        return result
    }

    public func upsertVocab(_ item: VocabItem, baseURL: String, token: String, traceId: String? = nil) async throws -> VocabItem {
        let encountersPayload: [[String: Any]] = item.encounters.map { enc in
            var obj: [String: Any] = [
                "id": enc.id,
                "article_title": enc.articleTitle,
                "source_platform": enc.sourcePlatform,
                "source_author": enc.sourceAuthor,
                "sentence": enc.sentence,
                "seen_at": enc.seenAt,
            ]
            if let aid = enc.articleId { obj["article_id"] = aid }
            if let pIdx = enc.paragraphIndex { obj["paragraph_index"] = pIdx }
            return obj
        }
        var dict: [String: Any] = [
            "term": item.term,
            "item_type": item.itemType,
            "phonetic": item.phonetic,
            "meaning": item.meaning,
            "ai_note": item.aiNote,
            "status": item.status.rawValue,
            "context_sentence": item.contextSentence,
            "source_title": item.sourceTitle,
            "source_platform": item.sourcePlatform,
            "source_author": item.sourceAuthor,
            "encounters": encountersPayload,
            "review_count": item.reviewCount,
            "fsrs_state": item.fsrsState.rawValue,
            "stability": item.stability,
            "difficulty": item.difficulty,
            "reps": item.reps,
            "lapses": item.lapses,
            "due_at": item.dueAt,
            "scheduled_days": item.scheduledDays,
            "updated_at": item.updatedAt,
        ]
        if let aid = item.sourceArticleId { dict["source_article_id"] = aid }
        if let lastRev = item.lastReviewedAt { dict["last_reviewed_at"] = lastRev }
        let body = try JSONSerialization.data(withJSONObject: dict)
        let data = try await send(baseURL: baseURL, token: token, path: "/vocab", route: "vocab_upsert", method: "POST", body: body, traceId: traceId)
        struct Resp: Decodable { let item: VocabItem }
        return try JSONDecoder().decode(Resp.self, from: data).item
    }

    public func updateVocabReviewAndState(_ item: VocabItem, baseURL: String, token: String, traceId: String? = nil) async throws -> VocabItem {
        let encountersPayload: [[String: Any]] = item.encounters.map { enc in
            var obj: [String: Any] = [
                "id": enc.id,
                "article_title": enc.articleTitle,
                "source_platform": enc.sourcePlatform,
                "source_author": enc.sourceAuthor,
                "sentence": enc.sentence,
                "seen_at": enc.seenAt,
            ]
            if let aid = enc.articleId { obj["article_id"] = aid }
            if let pIdx = enc.paragraphIndex { obj["paragraph_index"] = pIdx }
            return obj
        }
        var payload: [String: Any] = [
            "status": item.status.rawValue,
            "meaning": item.meaning,
            "ai_note": item.aiNote,
            "review_count": item.reviewCount,
            "encounters": encountersPayload,
            "fsrs_state": item.fsrsState.rawValue,
            "stability": item.stability,
            "difficulty": item.difficulty,
            "reps": item.reps,
            "lapses": item.lapses,
            "due_at": item.dueAt,
            "scheduled_days": item.scheduledDays,
            "updated_at": item.updatedAt,
        ]
        if let lastRev = item.lastReviewedAt {
            payload["last_reviewed_at"] = lastRev
        } else {
            payload["last_reviewed_at"] = NSNull()
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let safeId = try Self.encodePathSegment(item.id)
        let data = try await send(baseURL: baseURL, token: token, path: "/vocab/\(safeId)", route: "vocab_status", method: "PATCH", body: body, traceId: traceId)
        struct Resp: Decodable { let item: VocabItem }
        return try JSONDecoder().decode(Resp.self, from: data).item
    }

    public func updateVocabStatus(id: String, status: VocabStatus, baseURL: String, token: String, traceId: String? = nil) async throws -> VocabItem {
        let body = try JSONSerialization.data(withJSONObject: [
            "status": status.rawValue,
            "increment_review": true,
        ])
        let safeId = try Self.encodePathSegment(id)
        let data = try await send(baseURL: baseURL, token: token, path: "/vocab/\(safeId)", route: "vocab_status", method: "PATCH", body: body, traceId: traceId)
        struct Resp: Decodable { let item: VocabItem }
        return try JSONDecoder().decode(Resp.self, from: data).item
    }

    public func deleteVocab(id: String, baseURL: String, token: String, traceId: String? = nil) async throws {
        let safeId = try Self.encodePathSegment(id)
        _ = try await send(baseURL: baseURL, token: token, path: "/vocab/\(safeId)", route: "vocab_delete", method: "DELETE", body: nil, traceId: traceId)
    }

    private func sendPublic(baseURL: String, path: String, route: String, method: String, body: Data?, traceId: String?) async throws -> Data {
        let (url, cleanBase, _) = try verifyValidatedURL(baseURL: baseURL, path: path, token: nil)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return try await execute(req, route: route, endpointKind: AppDiagnostics.endpointKind(cleanBase), traceId: traceId)
    }

    private func send(baseURL: String, token: String, path: String, route: String, method: String, body: Data?, traceId: String?) async throws -> Data {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let (url, cleanBase, _) = try verifyValidatedURL(baseURL: baseURL, path: path, token: cleanToken)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return try await execute(req, route: route, endpointKind: AppDiagnostics.endpointKind(cleanBase), traceId: traceId)
    }

    private func execute(_ req: URLRequest, route: String, endpointKind: String, traceId: String?) async throws -> Data {
        let start = AppDiagnostics.nowMonotonic()
        let method = req.httpMethod ?? "GET"
        let reqBytes = Int64(req.httpBody?.count ?? 0)
        do {
            let (data, response) = try await session.data(for: req)
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            let respBytes = Int64(data.count)
            guard let http = response as? HTTPURLResponse else {
                AppDiagnostics.logger.log(
                    .error,
                    module: "api",
                    event: "request_failed",
                    traceId: traceId,
                    fields: [
                        "route": .string(route),
                        "method": .string(method),
                        "endpoint_kind": .string(endpointKind),
                        "error_domain": .string("anyread_api"),
                        "error_code": .string("non_http_response"),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
                throw AnyReadAPIError.httpError(0, "非 HTTP 响应")
            }
            guard (200...299).contains(http.statusCode) else {
                let level: DiagnosticLevel = (http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 404 || http.statusCode == 429) ? .warning : .error
                AppDiagnostics.logger.log(
                    level,
                    module: "api",
                    event: "request_failed",
                    traceId: traceId,
                    fields: [
                        "route": .string(route),
                        "method": .string(method),
                        "endpoint_kind": .string(endpointKind),
                        "http_status": .integer(Int64(http.statusCode)),
                        "req_bytes": .integer(reqBytes),
                        "resp_bytes": .integer(respBytes),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
                struct ErrBody: Decodable { let error: String?; let details: [String]? }
                if let eb = try? JSONDecoder().decode(ErrBody.self, from: data) {
                    let extra = (eb.details?.isEmpty == false) ? "：\(eb.details!.joined(separator: "；"))" : ""
                    throw AnyReadAPIError.httpError(http.statusCode, (eb.error ?? "请求失败") + extra)
                }
                throw AnyReadAPIError.httpError(http.statusCode, HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
            }
            AppDiagnostics.logger.log(
                .debug,
                module: "api",
                event: "request_succeeded",
                traceId: traceId,
                fields: [
                    "route": .string(route),
                    "method": .string(method),
                    "endpoint_kind": .string(endpointKind),
                    "http_status": .integer(Int64(http.statusCode)),
                    "req_bytes": .integer(reqBytes),
                    "resp_bytes": .integer(respBytes),
                    "elapsed_ms": .integer(elapsed),
                ]
            )
            return data
        } catch let apiErr as AnyReadAPIError {
            throw apiErr
        } catch {
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            if AppDiagnostics.isCancellation(error) {
                AppDiagnostics.logger.log(
                    .debug,
                    module: "api",
                    event: "request_cancelled",
                    traceId: traceId,
                    fields: [
                        "route": .string(route),
                        "method": .string(method),
                        "endpoint_kind": .string(endpointKind),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
            } else {
                AppDiagnostics.logger.log(
                    .error,
                    module: "api",
                    event: "request_failed",
                    traceId: traceId,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "route": .string(route),
                        "method": .string(method),
                        "endpoint_kind": .string(endpointKind),
                        "req_bytes": .integer(reqBytes),
                        "elapsed_ms": .integer(elapsed),
                    ])
                )
            }
            throw error
        }
    }
}
