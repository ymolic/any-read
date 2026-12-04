import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct DiagnosticCredentials: Sendable, Equatable {
    public let scope: String
    public let bearer: String
    public init(scope: String, bearer: String) { self.scope = scope; self.bearer = bearer }
}

public struct DiagnosticUploadResult: Sendable {
    public let status: Int
    public let acknowledgedBatch: String?
    public let retryAfter: TimeInterval?
    public init(status: Int, acknowledgedBatch: String? = nil, retryAfter: TimeInterval? = nil) {
        self.status = status; self.acknowledgedBatch = acknowledgedBatch; self.retryAfter = retryAfter
    }
}

public protocol DiagnosticTransport: Sendable {
    func send(_ batch: DiagnosticBatch, bearer: String) async throws -> DiagnosticUploadResult
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class DiagnosticHTTPTransport: DiagnosticTransport {
    private let endpoint: URL
    private let session: URLSession
    public init(endpoint: URL) {
        precondition(endpoint.scheme == "https" && endpoint.user == nil && endpoint.password == nil)
        self.endpoint = endpoint
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20; cfg.timeoutIntervalForResource = 30
        cfg.httpCookieStorage = nil; cfg.urlCache = nil; cfg.httpShouldSetCookies = false
        self.session = URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    public func send(_ batch: DiagnosticBatch, bearer: String) async throws -> DiagnosticUploadResult {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue(batch.appId, forHTTPHeaderField: "X-Any-App")
        let (data, response) = try await session.upload(for: request, from: JSONEncoder().encode(batch))
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        struct Receipt: Decodable { let ok: Bool; let batchId: String }
        let receipt = data.count < 8192 ? try? JSONDecoder().decode(Receipt.self, from: data) : nil
        return DiagnosticUploadResult(status: http.statusCode,
            acknowledgedBatch: receipt?.ok == true ? receipt?.batchId : nil,
            retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
    }
}

/// Owns an upload attempt; retries survive restarts, receipts live beside immutable local chunks.
@MainActor
public final class DiagnosticUploader {
    private let logger: Diagnostics
    private let transport: any DiagnosticTransport
    private let defaults: UserDefaults
    private let key: String
    private var busy = false
    public private(set) var status = "idle"
    public init(logger: Diagnostics, transport: any DiagnosticTransport, defaults: UserDefaults = .standard) {
        self.logger = logger; self.transport = transport; self.defaults = defaults
        key = "AnyDiagnostics.retry." + logger.configuration.appId
    }
    /// Provider is re-read before each send and ACK. Guest files never migrate into an account.
    public func upload(force: Bool = false,
        credentials: @MainActor () -> DiagnosticCredentials?,
        allowed: @MainActor () -> Bool = { true }) async throws -> Int {
        guard !busy, let captured = credentials(), captured.scope != "guest", allowed() else { return 0 }
        let retryKey = key + "." + captured.scope
        guard force || Date().timeIntervalSince1970 >= defaults.double(forKey: retryKey) else { return 0 }
        busy = true; defer { busy = false }
        var count = 0
        do {
            // Bounded work per tick; avoids starving app traffic after a long offline period.
            for _ in 0..<4 {
                try Task.checkCancellation()
                guard credentials() == captured, allowed() else { throw CancellationError() }
                guard let (batch, file) = try await logger.nextBatch(scope: captured.scope) else { break }
                guard credentials() == captured, allowed() else { throw CancellationError() }
                let result = try await transport.send(batch, bearer: captured.bearer)
                try Task.checkCancellation()
                guard credentials() == captured, allowed() else { throw CancellationError() }
                if result.status == 200 || result.status == 201 {
                    guard result.acknowledgedBatch == batch.batchId else { throw URLError(.badServerResponse) }
                    try await logger.acknowledge(file); count += 1
                    defaults.removeObject(forKey: retryKey); defaults.removeObject(forKey: retryKey + ".attempt")
                    status = "uploaded"
                } else if [400, 409, 413, 422].contains(result.status) {
                    try await logger.acknowledge(file, rejected: true)
                    status = "batch_rejected"
                    logger.log(.error, module: "diagnostics", event: "upload_rejected", fields: ["http_status": .integer(Int64(result.status))])
                } else {
                    let seconds = result.status == 401 || result.status == 403 ? 300 : result.retryAfter
                    backoff(retryKey, seconds: seconds)
                    status = result.status == 401 || result.status == 403 ? "authentication_required" : "retry_pending"
                    return count
                }
            }
            return count
        } catch {
            if !(error is CancellationError) { backoff(retryKey, seconds: nil); status = "retry_pending" }
            throw error
        }
    }
    private func backoff(_ key: String, seconds: Double?) {
        let attempt = min(8, defaults.integer(forKey: key + ".attempt") + 1)
        defaults.set(attempt, forKey: key + ".attempt")
        let delay = min(3600, max(30, seconds ?? (pow(2, Double(attempt)) * 15 + Double.random(in: 0...15))))
        defaults.set(Date().timeIntervalSince1970 + delay, forKey: key)
    }
}
