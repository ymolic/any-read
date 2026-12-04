import Foundation
import AnyDiagnostics

public protocol StructuredDiagnosticError: Error, Sendable {
    var diagnosticDomain: String { get }
    var diagnosticCode: String { get }
    var diagnosticHTTPStatus: Int? { get }
}

enum AppDiagnostics {
    static let logger = Diagnostics(configuration: DiagnosticConfiguration(
        appId: "anyread",
        appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
        appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    ))

    static var hasConfiguredCollector: Bool {
        configuredCollectorEndpoint != nil
    }

    private static var configuredCollectorEndpoint: URL? {
        guard let raw = Bundle.main.infoDictionary?["AnyDiagnosticsEndpointURL"] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty,
              url.user == nil,
              url.password == nil else {
            return nil
        }
        return url
    }

    #if canImport(UIKit)
    @MainActor static let lifecycle = DiagnosticLifecycle(
        logger: logger,
        endpoint: configuredCollectorEndpoint ?? URL(string: "https://diagnostics.invalid/v1/batches")!,
        credentials: {
            guard let collectorURL = configuredCollectorEndpoint,
                  let collectorHost = collectorURL.host?.lowercased() else {
                return nil
            }
            let store = ReadLibraryStore.shared
            // Only forward a credential when the user is signed into the exact same self-hosted origin.
            guard let syncHost = URL(string: store.preferences.serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased(),
                  syncHost == collectorHost,
                  !store.preferences.loggedInUsername.isEmpty,
                  !store.serverToken.isEmpty else { return nil }
            return DiagnosticCredentials(scope: store.preferences.loggedInUsername, bearer: store.serverToken)
        },
        enabled: { UserDefaults.standard.object(forKey: "AnyDiagnostics.enabled") as? Bool ?? true },
        autoUpload: {
            guard configuredCollectorEndpoint != nil else { return false }
            return UserDefaults.standard.object(forKey: "AnyDiagnostics.autoUpload") as? Bool ?? false
        }
    )
    #endif

    // MARK: - Trace & Monotonic Timing

    static func newTraceId() -> String {
        UUID().uuidString.lowercased()
    }

    static func nowMonotonic() -> Double {
        ProcessInfo.processInfo.systemUptime
    }

    static func elapsedMS(since start: Double) -> Int64 {
        max(0, Int64(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded()))
    }

    // MARK: - Privacy-Safe Field Normalizers (Zero URLs, Zero >=32-char Redaction Collisions)

    /// Produces a short (<16 chars), non-reversible, deterministic ASCII correlation tag for an article or item ID.
    static func shortRef(_ rawId: String) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "none" }
        if trimmed.hasPrefix("local_demo_") {
            return "starter_demo"
        }
        let prefix = trimmed.hasPrefix("local_") ? "loc_" : "ref_"
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in trimmed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        let folded = UInt32((hash >> 32) ^ (hash & 0xffff_ffff))
        return prefix + String(format: "%08x", folded)
    }

    /// Sanitizes technical enum / preset / model labels to safe ASCII strictly under 28 characters
    /// so `DiagnosticPrivacy` never mistakes a model name for a 32-char secret token.
    static func safeLabel(_ raw: String, limit: Int = 28) -> String {
        let clampedLimit = max(1, min(28, limit))
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "empty" }
        // Never allow raw URLs to slip into labels.
        if trimmed.contains("://") {
            return endpointKind(trimmed)
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._/-"))
        let cleaned = String(trimmed.unicodeScalars.filter { $0.isASCII && allowed.contains($0) }.prefix(clampedLimit).map(Character.init))
        return cleaned.isEmpty ? "other" : cleaned
    }

    /// Classifies an endpoint URL into a static service category without ever recording hostnames, paths, slugs, or query parameters.
    static func endpointKind(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "empty" }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return "invalid"
        }
        switch host {
        case "127.0.0.1", "localhost", "::1": return "loopback"
        case "api-free.deepl.com": return "deepl_free"
        case "api.deepl.com": return "deepl_pro"
        case "translation.googleapis.com": return "google_translate"
        case "api.deepseek.com": return "deepseek_official"
        case "api.openai.com": return "openai_official"
        case "api.anthropic.com": return "anthropic_official"
        case "generativelanguage.googleapis.com": return "gemini_official"
        case "openrouter.ai": return "openrouter"
        case "api.groq.com": return "groq"
        case "api.deepgram.com": return "deepgram"
        case "api.x.ai": return "xai"
        default:
            if host.hasSuffix(".local") || host.hasPrefix("192.168.") || host.hasPrefix("10.") { return "lan_local" }
            if host.hasSuffix(".microsofttranslator.com") { return "azure_official" }
            if host.hasSuffix(".caiyunai.com") { return "caiyun_official" }
            if host.hasSuffix(".niutrans.com") { return "niutrans_official" }
            if host.hasSuffix(".siliconflow.cn") { return "siliconflow" }
            if host.hasSuffix(".aliyuncs.com") { return "dashscope" }
            if host.hasSuffix(".bigmodel.cn") { return "zhipu" }
            if host.hasSuffix(".moonshot.cn") { return "moonshot" }
            if scheme == "https" { return "custom_https" }
            if scheme == "http" { return "custom_http" }
            return "custom_other"
        }
    }

    static func keychainCategory(for account: String) -> String {
        if account == "anyread_server_access_token" { return "server_session" }
        if account == "speech_key_groq" { return "speech_groq" }
        if account == "speech_key_deepgram" { return "speech_deepgram" }
        if account.hasPrefix("translator_key_") { return "translator" }
        if account.hasPrefix("llm_key_") { return "llm_provider" }
        return "other"
    }

    // MARK: - Structured Error Classification (Zero Raw Descriptions or Server Payloads)

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    static func errorFields(_ error: any Error, extra: [String: DiagnosticValue] = [:]) -> [String: DiagnosticValue] {
        var out = extra
        if isCancellation(error) {
            out["error_domain"] = .string("cancellation")
            out["error_code"] = .string("cancelled")
            return out
        }
        if let structured = error as? any StructuredDiagnosticError {
            out["error_domain"] = .string(safeLabel(structured.diagnosticDomain))
            out["error_code"] = .string(safeLabel(structured.diagnosticCode))
            if let status = structured.diagnosticHTTPStatus {
                out["http_status"] = .integer(Int64(status))
            }
            return out
        }
        if let decodingErr = error as? DecodingError {
            out["error_domain"] = .string("decoding")
            switch decodingErr {
            case .keyNotFound: out["error_code"] = .string("key_not_found")
            case .typeMismatch: out["error_code"] = .string("type_mismatch")
            case .valueNotFound: out["error_code"] = .string("value_not_found")
            case .dataCorrupted: out["error_code"] = .string("data_corrupted")
            @unknown default: out["error_code"] = .string("decode_other")
            }
            return out
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            let code: URLError.Code? = URLError.Code(rawValue: nsErr.code)
            out["error_domain"] = .string("url_session")
            out["url_error_code"] = .integer(Int64(nsErr.code))
            out["error_code"] = .string(code.map { classifyURLErrorCode($0, rawCode: nsErr.code) } ?? "url_unknown")
            return out
        }
        out["error_domain"] = .string(safeLabel(nsErr.domain))
        out["error_code"] = .string("code_\(nsErr.code)")
        return out
    }

    private static func classifyURLErrorCode(_ code: URLError.Code, rawCode: Int) -> String {
        switch code {
        case .timedOut: return "timed_out"
        case .notConnectedToInternet: return "offline"
        case .networkConnectionLost: return "connection_lost"
        case .cannotFindHost: return "cannot_find_host"
        case .cannotConnectToHost: return "connect_failed"
        case .dnsLookupFailed: return "dns_failed"
        case .secureConnectionFailed,
             .serverCertificateUntrusted,
             .serverCertificateHasBadDate,
             .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot:
            return "tls_failed"
        case .badServerResponse: return "bad_server_response"
        case .dataNotAllowed: return "cellular_restricted"
        case .internationalRoamingOff: return "roaming_off"
        case .cancelled: return "cancelled"
        default: return "url_\(abs(rawCode))"
        }
    }
}
