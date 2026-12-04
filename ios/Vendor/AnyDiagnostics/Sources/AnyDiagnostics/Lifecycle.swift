#if canImport(UIKit)
import UIKit

/// Start once from App.init. Existing audio background modes are not modified.
@MainActor
public final class DiagnosticLifecycle {
    private let logger: Diagnostics
    public let uploader: DiagnosticUploader
    private let credentials: @MainActor () -> DiagnosticCredentials?
    private let enabled: @MainActor () -> Bool
    private let autoUpload: @MainActor () -> Bool
    private var timer: Task<Void, Never>?
    private var attempt: Task<Void, Never>?
    private var lastCredentials: DiagnosticCredentials?
    private var foregroundObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    public init(logger: Diagnostics, endpoint: URL,
        credentials: @escaping @MainActor () -> DiagnosticCredentials?,
        enabled: @escaping @MainActor () -> Bool = { true },
        autoUpload: @escaping @MainActor () -> Bool = { true }) {
        self.logger = logger; self.credentials = credentials; self.enabled = enabled; self.autoUpload = autoUpload
        uploader = DiagnosticUploader(logger: logger, transport: DiagnosticHTTPTransport(endpoint: endpoint))
    }
    public func refreshIdentity() {
        let current = credentials()
        if current != lastCredentials { attempt?.cancel(); lastCredentials = current }
        let value = UserDefaults.standard.string(forKey: "AnyDiagnostics.minimumLevel") ?? "debug"
        var overrides: [String: DiagnosticLevel] = [:]
        for (k, v) in UserDefaults.standard.dictionary(forKey: "AnyDiagnostics.moduleLevels") ?? [:] {
            if let raw = v as? String, let level = DiagnosticLevel(rawValue: raw) { overrides[k] = level }
        }
        logger.configure(scope: current?.scope, enabled: enabled(), minimum: DiagnosticLevel(rawValue: value) ?? .debug, moduleLevels: overrides)
    }
    public func start() {
        guard timer == nil else { return }
        refreshIdentity()
        logger.log(.info, module: "app", event: "launch", fields: [
            "os_version": .string(UIDevice.current.systemVersion), "device_class": .string(UIDevice.current.model)])
        foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.foreground() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.background() }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { break }
            }
        }
    }
    private func foreground() { refreshIdentity(); logger.log(.info, module: "app", event: "foreground"); tick() }
    private func background() {
        refreshIdentity(); logger.log(.info, module: "app", event: "background")
        Task { try? await logger.flush() }
    }
    private func tick() {
        refreshIdentity()
        guard UIApplication.shared.applicationState == .active, attempt == nil else { return }
        attempt = Task { [weak self] in
            guard let self else { return }
            defer { self.attempt = nil }
            _ = try? await self.uploader.upload(credentials: self.credentials, allowed: { self.enabled() && self.autoUpload() })
        }
    }
    public func uploadNow() async throws -> Int {
        refreshIdentity()
        return try await uploader.upload(force: true, credentials: credentials, allowed: enabled)
    }
}
#endif
