import Foundation

/// All filesystem work is confined to io. A bounded producer queue prevents logging storms.
public final class Diagnostics: @unchecked Sendable {
    public let configuration: DiagnosticConfiguration
    private let io = DispatchQueue(label: "any.diagnostics.io", qos: .utility)
    private let lock = NSLock()
    private var pending: [(String, DiagnosticEvent)] = []
    private var draining = false
    private var dropped = 0
    private var scope = "guest"
    private var enabled = true
    private var minimum: DiagnosticLevel = .debug
    private var overrides: [String: DiagnosticLevel] = [:]
    private var sessionId = UUID().uuidString.lowercased()
    private var active: [String: URL] = [:] // io only
    private var installationId: String? // io only
    private var initialized = false // io only; failed recovery must be retried
    private var lastMaintenance = Date.distantPast
    private var diskFailures = 0
    private var evictedFiles = 0
    public init(configuration: DiagnosticConfiguration) { self.configuration = configuration }

    public func configure(scope: String?, enabled: Bool = true, minimum: DiagnosticLevel = .debug,
                          moduleLevels: [String: DiagnosticLevel] = [:]) {
        lock.lock(); defer { lock.unlock() }
        let s = scope.flatMap { $0.isEmpty ? nil : $0 } ?? "guest"
        // Reject rather than truncate identities: two accounts must never share a local scope.
        let clean = s.count <= 128 && s == DiagnosticPrivacy.label(s, limit: 128) && s != "." && s != ".." ? s : "guest"
        if self.scope != clean { sessionId = UUID().uuidString.lowercased() }
        self.scope = clean; self.enabled = enabled; self.minimum = minimum; self.overrides = moduleLevels
    }

    public func log(_ level: DiagnosticLevel = .info, module: String, event: String,
                    traceId: String? = nil, fields: [String: DiagnosticValue] = [:]) {
        lock.lock()
        guard enabled, level >= (overrides[module] ?? minimum) else { lock.unlock(); return }
        guard pending.count < configuration.queueLimit else { dropped += 1; lock.unlock(); return }
        let row = DiagnosticEvent(schemaVersion: 1, eventId: UUID().uuidString.lowercased(),
            timestampMS: Int64(Date().timeIntervalSince1970 * 1000), sessionId: sessionId,
            appVersion: DiagnosticPrivacy.label(configuration.appVersion, limit: 32),
            appBuild: DiagnosticPrivacy.label(configuration.appBuild, limit: 16), level: level,
            module: DiagnosticPrivacy.label(module), event: DiagnosticPrivacy.label(event),
            traceId: traceId.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }, fields: DiagnosticPrivacy.fields(fields))
        guard !row.module.isEmpty, !row.event.isEmpty else { lock.unlock(); return }
        pending.append((scope, row))
        let schedule = !draining; draining = true
        lock.unlock()
        if schedule { io.async { self.drain() } }
    }

    private func drain() {
        lock.lock()
        let work = pending; pending.removeAll(keepingCapacity: true)
        let lost = dropped; dropped = 0; draining = false
        lock.unlock()
        do {
            try initialize()
            if Date().timeIntervalSince(lastMaintenance) > 60 { try maintenance(now: Date()) }
            for (scope, row) in work { try append(scope: scope, row: row) }
            if let last = work.last, lost + diskFailures + evictedFiles > 0 {
                let row = DiagnosticEvent(schemaVersion: 1, eventId: UUID().uuidString.lowercased(),
                    timestampMS: Int64(Date().timeIntervalSince1970 * 1000), sessionId: last.1.sessionId,
                    appVersion: configuration.appVersion, appBuild: configuration.appBuild, level: .warning,
                    module: "diagnostics", event: "data_loss", traceId: nil,
                    fields: ["queue_dropped": .integer(Int64(lost)), "disk_failures": .integer(Int64(diskFailures)), "evicted_files": .integer(Int64(evictedFiles))])
                diskFailures = 0; evictedFiles = 0; try append(scope: last.0, row: row)
            }
            try enforceQuota()
        } catch { diskFailures += work.count }
    }

    private func protect(_ url: URL, directory: Bool = false) throws {
        try FileManager.default.setAttributes([.posixPermissions: directory ? 0o700 : 0o600], ofItemAtPath: url.path)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        var u = url; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try u.setResourceValues(values)
        #endif
    }

    private func initialize() throws {
        guard !initialized else { return }
        try FileManager.default.createDirectory(at: configuration.root, withIntermediateDirectories: true)
        try protect(configuration.root, directory: true)
        let identity = configuration.root.appendingPathComponent("installation-id")
        if let value = try? String(contentsOf: identity, encoding: .utf8), UUID(uuidString: value) != nil {
            installationId = value
        } else {
            let value = UUID().uuidString.lowercased()
            try Data(value.utf8).write(to: identity, options: .atomic); try protect(identity)
            installationId = value
        }
        // Recover a kill during append: retain complete JSON records only, then seal.
        for file in allFiles() where file.pathExtension == "open" {
            let data = try Data(contentsOf: file)
            let lines = data.split(separator: 10).filter { (try? JSONDecoder().decode(DiagnosticEvent.self, from: Data($0))) != nil }
            let recovered = lines.reduce(into: Data()) { $0.append(contentsOf: $1); $0.append(10) }
            if recovered.isEmpty { try FileManager.default.removeItem(at: file) }
            else { try recovered.write(to: file, options: .atomic); try protect(file); try seal(file) }
        }
        try maintenance(now: Date())
        initialized = true
    }

    private func allFiles() -> [URL] {
        guard let e = FileManager.default.enumerator(at: configuration.root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        return e.compactMap { $0 as? URL }.filter { ["open", "jsonl", "sent", "blocked"].contains($0.pathExtension) }
    }
    private func size(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
    private func seal(_ url: URL) throws {
        let h = try FileHandle(forWritingTo: url); try h.synchronize(); try h.close()
        try FileManager.default.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("jsonl"))
    }
    private func sealActive() throws {
        for url in active.values where FileManager.default.fileExists(atPath: url.path) { try seal(url) }
        active.removeAll()
    }
    private func append(scope: String, row: DiagnosticEvent) throws {
        let day = DiagnosticCalendar.day(Date(timeIntervalSince1970: Double(row.timestampMS) / 1000))
        let folder = configuration.root.appendingPathComponent(day).appendingPathComponent(scope)
        let key = day + "/" + scope
        let data = try JSONEncoder().encode(row) + Data([10])
        if let url = active[key], size(url) + data.count > configuration.chunkBytes {
            try seal(url); active.removeValue(forKey: key)
        }
        let url: URL
        if let existing = active[key] { url = existing }
        else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try protect(folder, directory: true)
            url = folder.appendingPathComponent(UUID().uuidString.lowercased()).appendingPathExtension("open")
            try Data().write(to: url, options: .atomic); try protect(url); active[key] = url
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: data)
        if row.level >= .error { try handle.synchronize() }
    }
    private func maintenance(now: Date) throws {
        let cutoff = DiagnosticCalendar.cutoff(now)
        let dirs = (try? FileManager.default.contentsOfDirectory(at: configuration.root, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs where dir.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            if dir.lastPathComponent < cutoff {
                try FileManager.default.removeItem(at: dir)
                active = active.filter { !$0.key.hasPrefix(dir.lastPathComponent + "/") }
            }
        }
        try enforceQuota(); lastMaintenance = now
    }
    private func enforceQuota() throws {
        let files = allFiles().sorted { $0.path < $1.path }
        var total = files.reduce(0) { $0 + size($1) }
        for f in files where total > configuration.maximumBytes {
            let n = size(f); try FileManager.default.removeItem(at: f); total -= n; evictedFiles += 1
            active = active.filter { $0.value != f }
        }
    }

    private func onIO<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            io.async { do { continuation.resume(returning: try body()) } catch { continuation.resume(throwing: error) } }
        }
    }
    public func flush() async throws {
        try await onIO { self.drain(); try self.initialize(); try self.sealActive(); try self.maintenance(now: Date()) }
    }
    public func files(scope: String) async throws -> [DiagnosticFile] {
        try await flush()
        return try await onIO {
            self.allFiles().filter { $0.deletingLastPathComponent().lastPathComponent == scope }.map {
                DiagnosticFile(day: $0.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent,
                    url: $0, bytes: self.size($0), uploaded: $0.pathExtension == "sent")
            }.sorted { $0.url.path > $1.url.path }
        }
    }
    public func preview(scope: String, day: String) async throws -> String {
        let files = try await files(scope: scope).filter { $0.day == day }
        return try await onIO {
            var data = Data()
            for f in files { data.append(try Data(contentsOf: f.url)); if data.count > 65536 { data = Data(data.suffix(65536)) } }
            return String(decoding: data, as: UTF8.self)
        }
    }
    public func nextBatch(scope: String) async throws -> (DiagnosticBatch, URL)? {
        let files = try await files(scope: scope).filter { $0.url.pathExtension == "jsonl" }.sorted { $0.url.path < $1.url.path }
        guard let file = files.first else { return nil }
        return try await onIO {
            let data = try Data(contentsOf: file.url)
            let events = try data.split(separator: 10).map { try JSONDecoder().decode(DiagnosticEvent.self, from: Data($0)) }
            return (DiagnosticBatch(schemaVersion: 1, appId: self.configuration.appId,
                installationId: self.installationId!, batchId: file.url.deletingPathExtension().lastPathComponent,
                day: file.day, events: events), file.url)
        }
    }
    public func acknowledge(_ file: URL, rejected: Bool = false) async throws {
        try await onIO {
            guard file.standardizedFileURL.path.hasPrefix(self.configuration.root.standardizedFileURL.path + "/"), file.pathExtension == "jsonl" else { throw CocoaError(.fileReadNoPermission) }
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.moveItem(at: file, to: file.deletingPathExtension().appendingPathExtension(rejected ? "blocked" : "sent"))
            }
        }
    }
}
