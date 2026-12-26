import AnyDiagnostics
import Foundation

public struct AudioCacheEntryInfo: Equatable, Sendable {
    public let key: String
    public let fileName: String
    public let byteSize: Int64
    public let lastAccessedAt: Date

    public init(key: String, fileName: String, byteSize: Int64, lastAccessedAt: Date) {
        self.key = key
        self.fileName = fileName
        self.byteSize = byteSize
        self.lastAccessedAt = lastAccessedAt
    }
}

public struct AudioCacheStats: Equatable, Sendable {
    public let fileCount: Int
    public let totalBytes: Int64
    public let maxBytes: Int64

    public init(fileCount: Int, totalBytes: Int64, maxBytes: Int64) {
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.maxBytes = maxBytes
    }

    public var formattedSummary: String {
        if fileCount == 0 || totalBytes <= 0 {
            return "0 MB"
        }
        let mb = Double(totalBytes) / (1024.0 * 1024.0)
        if mb < 0.1 {
            return String(format: "%.0f KB · %d 篇", Double(totalBytes) / 1024.0, fileCount)
        }
        return String(format: "%.1f MB · %d 篇", mb, fileCount)
    }
}

public enum AudioCacheError: LocalizedError, StructuredDiagnosticError, Sendable {
    case invalidRemoteURL
    case httpStatus(Int)
    case emptyPayload
    case incompleteDownload(expected: Int64, actual: Int64)
    case invalidAudioHeader

    public var errorDescription: String? {
        switch self {
        case .invalidRemoteURL: return "音轨下载地址无效"
        case .httpStatus(let code): return "下载音轨失败 (HTTP \(code))"
        case .emptyPayload: return "下载的音轨文件为空"
        case .incompleteDownload: return "音轨下载不完整，请重试"
        case .invalidAudioHeader: return "下载的数据不是有效音频格式"
        }
    }

    public var diagnosticDomain: String { "audio_cache" }

    public var diagnosticCode: String {
        switch self {
        case .invalidRemoteURL: return "invalid_url"
        case .httpStatus(let code): return "http_\(code)"
        case .emptyPayload: return "empty_payload"
        case .incompleteDownload: return "truncated_payload"
        case .invalidAudioHeader: return "invalid_header"
        }
    }

    public var diagnosticHTTPStatus: Int? {
        if case .httpStatus(let code) = self { return code }
        return nil
    }
}

private final class StripCrossOriginAuthRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private static func originTuple(_ url: URL?) -> (String, String, Int)? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return (scheme, host, url.port ?? (scheme == "https" ? 443 : 80))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        var next = request
        if let orig = Self.originTuple(task.originalRequest?.url),
           let dest = Self.originTuple(request.url),
           orig == dest {
            completionHandler(next)
            return
        }
        next.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(next)
    }
}

/// Thread-safe on-device offline audio cache (`Application Support/AnyReadAudioCache/`).
/// Enforces `isExcludedFromBackup = true`, atomic temp-file writes, 500 MiB LRU eviction,
/// and strict protection of any currently playing article track.
public final class AudioDiskCache: @unchecked Sendable {
    public static let shared = AudioDiskCache()
    public static let defaultMaxBytes: Int64 = 500 * 1024 * 1024 // 500 MiB

    private let cacheDir: URL
    private let maxBytes: Int64
    private let ioLock = NSLock()
    private let providerLock = NSLock()
    private var liveProtectedKeysProvider: (@Sendable () -> Set<String>)? = nil
    private let downloadActor = InFlightDownloadCoordinator()

    public init(directory: URL? = nil, maxBytes: Int64 = AudioDiskCache.defaultMaxBytes) {
        if let directory {
            self.cacheDir = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.cacheDir = appSupport.appendingPathComponent("AnyReadAudioCache", isDirectory: true)
        }
        self.maxBytes = max(10 * 1024 * 1024, maxBytes)
        ensureCacheDirectoryReady()
    }

    public static func safeCacheKey(for articleId: String) -> String {
        let trimmed = articleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "empty_article" }
        let isCleanASCII = trimmed.count <= 96 && trimmed.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        if isCleanASCII {
            return trimmed
        }
        var hash: UInt64 = 0xcbf29ce484222325
        for b in trimmed.utf8 {
            hash ^= UInt64(b)
            hash &*= 0x100000001b3
        }
        return String(format: "art_%016llx", hash)
    }

    /// Namespaces an article cache key by canonical server origin (`o_<16-hex>__<key>`) or `local__<key>`
    /// so identical article IDs on different Any Read servers never share or evict each other's audio files.
    public static func scopedCacheKey(for articleId: String, origin: String?) -> String {
        let trimmed = articleId.trimmingCharacters(in: .whitespacesAndNewlines)
        if origin == nil && (trimmed.hasPrefix("o_") || trimmed.hasPrefix("local__") || trimmed.hasPrefix("u__")),
           trimmed.contains("__") {
            return safeCacheKey(for: trimmed)
        }
        let baseKey = safeCacheKey(for: trimmed)
        if trimmed.hasPrefix("local_") {
            return "local__\(baseKey)"
        }
        if let rawOrigin = origin?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOrigin.isEmpty,
           rawOrigin != ServerOriginGuard.localUnboundBucketKey {
            let canon = ServerOriginGuard.canonicalOrigin(for: rawOrigin) ?? rawOrigin.lowercased()
            let ns = String(ServerOriginGuard.originDigestHex(canon).prefix(16))
            return "o_\(ns)__\(baseKey)"
        }
        return "u__\(baseKey)"
    }

    public static func extractRawArticleCacheKey(fromScopedKey scoped: String) -> String {
        if let range = scoped.range(of: "__") {
            return String(scoped[range.upperBound...])
        }
        return scoped
    }

    /// Pure deterministic LRU planner: returns file names to evict (oldest `lastAccessedAt` first)
    /// until remaining bytes `<= maxBytes`, never evicting keys inside `protectedKeys`.
    public static func selectFilesForEviction(
        entries: [AudioCacheEntryInfo],
        maxBytes: Int64,
        protectedKeys: Set<String>
    ) -> [String] {
        var total = entries.reduce(Int64(0)) { $0 + max(0, $1.byteSize) }
        guard total > maxBytes else { return [] }

        let candidates = entries
            .filter { !protectedKeys.contains($0.key) }
            .sorted { lhs, rhs in
                if lhs.lastAccessedAt != rhs.lastAccessedAt {
                    return lhs.lastAccessedAt < rhs.lastAccessedAt
                }
                return lhs.fileName < rhs.fileName
            }

        var toEvict: [String] = []
        for entry in candidates {
            guard total > maxBytes else { break }
            toEvict.append(entry.fileName)
            total -= max(0, entry.byteSize)
        }
        return toEvict
    }

    public static func looksLikeValidAudioHeader(_ head: Data) -> (valid: Bool, preferredExt: String) {
        guard head.count >= 12 else { return (false, "m4a") }
        let bytes = [UInt8](head)
        // MP4 / M4A container (`ftyp` at offset 4..8)
        if bytes.count >= 8 && bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 {
            return (true, "m4a")
        }
        // WAV PCM container (`RIFF` .... `WAVE`)
        if bytes.count >= 12
            && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x41 && bytes[10] == 0x56 && bytes[11] == 0x45 {
            return (true, "wav")
        }
        // Skip optional leading zero-padding bytes before `ID3` tag or MPEG ADTS frame sync
        var offset = 0
        while offset < bytes.count && bytes[offset] == 0x00 {
            offset += 1
        }
        // MP3 with ID3v2 tag (`ID3`)
        if offset + 3 <= bytes.count
            && bytes[offset] == 0x49 && bytes[offset + 1] == 0x44 && bytes[offset + 2] == 0x33 {
            return (true, "mp3")
        }
        // Raw MPEG ADTS audio frame sync
        if offset + 3 <= bytes.count
            && bytes[offset] == 0xFF
            && (bytes[offset + 1] & 0xE0) == 0xE0
            && (bytes[offset + 1] & 0x18) != 0x08
            && (bytes[offset + 1] & 0x06) != 0x00
            && (bytes[offset + 2] & 0xF0) != 0xF0
            && (bytes[offset + 2] & 0x0C) != 0x0C {
            return (true, "mp3")
        }
        return (false, "m4a")
    }

    /// Registers a live callback queried at eviction time so any currently playing track is always protected.
    public func setLiveProtectedKeysProvider(_ provider: (@Sendable () -> Set<String>)?) {
        providerLock.lock()
        liveProtectedKeysProvider = provider
        providerLock.unlock()
    }

    private func currentLiveProtectedKeys() -> Set<String> {
        providerLock.lock()
        let provider = liveProtectedKeysProvider
        providerLock.unlock()
        guard let rawKeys = provider?() else { return [] }
        return Set(rawKeys.map { Self.scopedCacheKey(for: $0, origin: nil) })
    }

    public func hasCachedAudio(articleId: String, origin: String? = nil) -> Bool {
        cachedFileURL(for: articleId, origin: origin, touchAccessDate: false) != nil
    }

    public func cachedFileURL(for articleId: String, origin: String? = nil, touchAccessDate: Bool = true) -> URL? {
        let key = Self.scopedCacheKey(for: articleId, origin: origin)
        ioLock.lock()
        defer { ioLock.unlock() }

        for ext in ["m4a", "mp3", "wav"] {
            let url = cacheDir.appendingPathComponent("\(key).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) {
                if touchAccessDate {
                    try? FileManager.default.setAttributes(
                        [.modificationDate: Date()],
                        ofItemAtPath: url.path
                    )
                }
                return url
            }
        }
        return nil
    }

    @discardableResult
    public func storeLocalAudioFile(
        from sourceURL: URL,
        articleId: String,
        origin: String? = nil,
        preferredExt: String = "m4a",
        protectedArticleIds: Set<String> = [],
        traceId: String? = nil
    ) throws -> URL {
        ensureCacheDirectoryReady()
        let key = Self.scopedCacheKey(for: articleId, origin: origin)
        let lowerExt = preferredExt.lowercased()
        let ext = (lowerExt == "mp3" || lowerExt == "wav") ? lowerExt : "m4a"
        let liveProtected = currentLiveProtectedKeys()

        ioLock.lock()
        defer { ioLock.unlock() }

        let tmpURL = cacheDir.appendingPathComponent(".tmp_\(key)_\(UUID().uuidString).\(ext)")
        let finalURL = cacheDir.appendingPathComponent("\(key).\(ext)")

        try? FileManager.default.removeItem(at: tmpURL)
        try FileManager.default.copyItem(at: sourceURL, to: tmpURL)
        applyExcludedFromBackup(to: tmpURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)

        if FileManager.default.fileExists(atPath: finalURL.path) {
            _ = try FileManager.default.replaceItemAt(finalURL, withItemAt: tmpURL)
        } else {
            try FileManager.default.moveItem(at: tmpURL, to: finalURL)
        }
        applyExcludedFromBackup(to: finalURL)
        for otherExt in ["m4a", "mp3", "wav"] where otherExt != ext {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("\(key).\(otherExt)"))
        }

        let byteSize = Int64((try? finalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        var protectedKeys = Set(protectedArticleIds.map { Self.scopedCacheKey(for: $0, origin: origin) })
        for rawProtected in protectedArticleIds {
            protectedKeys.insert(Self.scopedCacheKey(for: rawProtected, origin: nil))
        }
        protectedKeys.formUnion(liveProtected)
        protectedKeys.insert(key)
        evictIfNeededLocked(protectedKeys: protectedKeys, traceId: traceId)

        AppDiagnostics.logger.log(
            .debug,
            module: "speech",
            event: "cache_saved",
            traceId: traceId,
            fields: [
                "article_ref": .string(AppDiagnostics.shortRef(articleId)),
                "audio_bytes": .integer(byteSize),
                "format": .string(ext),
            ]
        )
        return finalURL
    }

    public func downloadAndCacheIfNeeded(
        articleId: String,
        origin: String? = nil,
        remoteURL: URL,
        bearerToken: String,
        protectedArticleIds: Set<String> = [],
        traceId: String? = nil
    ) async throws -> URL {
        let effectiveOrigin = origin ?? ServerOriginGuard.canonicalOrigin(for: remoteURL.absoluteString)
        let scopedId = Self.scopedCacheKey(for: articleId, origin: effectiveOrigin)
        if let local = cachedFileURL(for: scopedId, origin: nil, touchAccessDate: true) {
            AppDiagnostics.logger.log(
                .debug,
                module: "speech",
                event: "cache_hit",
                traceId: traceId,
                fields: ["article_ref": .string(AppDiagnostics.shortRef(articleId))]
            )
            return local
        }

        return try await downloadActor.runDeduplicated(articleId: scopedId) {
            if let already = self.cachedFileURL(for: scopedId, origin: nil, touchAccessDate: true) {
                return already
            }
            let start = AppDiagnostics.nowMonotonic()
            var req = URLRequest(url: remoteURL)
            req.httpMethod = "GET"
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.timeoutInterval = 60
            let cleanTok = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTok.isEmpty {
                req.setValue("Bearer \(cleanTok)", forHTTPHeaderField: "Authorization")
            }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 120
            let session = URLSession(configuration: cfg, delegate: StripCrossOriginAuthRedirectDelegate(), delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let (downloadedTempURL, response) = try await session.download(for: req)
            defer { try? FileManager.default.removeItem(at: downloadedTempURL) }

            guard let http = response as? HTTPURLResponse else {
                throw AudioCacheError.httpStatus(0)
            }
            guard (200...299).contains(http.statusCode) else {
                throw AudioCacheError.httpStatus(http.statusCode)
            }

            let resourceSize = (try? downloadedTempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            let downloadedBytes = resourceSize
                ?? ((try? FileManager.default.attributesOfItem(atPath: downloadedTempURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
            guard downloadedBytes > 0 else {
                throw AudioCacheError.emptyPayload
            }
            let expectedLength = http.expectedContentLength
            if expectedLength > 0 && downloadedBytes != expectedLength {
                throw AudioCacheError.incompleteDownload(expected: expectedLength, actual: downloadedBytes)
            }

            let fh = try FileHandle(forReadingFrom: downloadedTempURL)
            let headData = (try? fh.read(upToCount: 4096)) ?? Data()
            try? fh.close()
            guard !headData.isEmpty else {
                throw AudioCacheError.emptyPayload
            }
            let check = Self.looksLikeValidAudioHeader(headData)
            guard check.valid else {
                throw AudioCacheError.invalidAudioHeader
            }

            let saved = try self.storeLocalAudioFile(
                from: downloadedTempURL,
                articleId: scopedId,
                origin: nil,
                preferredExt: check.preferredExt,
                protectedArticleIds: protectedArticleIds,
                traceId: traceId
            )
            let bytes = Int64((try? saved.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            AppDiagnostics.logger.log(
                .info,
                module: "speech",
                event: "cache_downloaded",
                traceId: traceId,
                fields: [
                    "article_ref": .string(AppDiagnostics.shortRef(articleId)),
                    "audio_bytes": .integer(bytes),
                    "format": .string(check.preferredExt),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            return saved
        }
    }

    public func removeCachedAudio(articleId: String, origin: String? = nil) {
        let key = Self.scopedCacheKey(for: articleId, origin: origin)
        ioLock.lock()
        defer { ioLock.unlock() }
        for ext in ["m4a", "mp3", "wav"] {
            let url = cacheDir.appendingPathComponent("\(key).\(ext)")
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func removeArticleVersions(_ articleId: String, origin: String? = nil) {
        let key = Self.scopedCacheKey(for: articleId, origin: origin)
        ioLock.lock()
        defer { ioLock.unlock() }
        for entry in listEntriesLocked() where entry.key == key || entry.key.hasPrefix(key + "_v") {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(entry.fileName))
        }
    }

    /// One-time upgrade helper: attributes pre-namespace flat `.m4a`/`.mp3` files to `origin`
    /// so existing offline tracks remain available without ever leaking across distinct servers.
    public func migrateUnscopedLegacyFilesIfNeeded(toOrigin rawOrigin: String?) {
        ioLock.lock()
        defer { ioLock.unlock() }
        for entry in listEntriesLocked() {
            if entry.key.hasPrefix("o_") || entry.key.hasPrefix("local__") || entry.key.hasPrefix("u__") {
                continue
            }
            let targetKey = Self.scopedCacheKey(for: entry.key, origin: rawOrigin)
            guard targetKey != entry.key else { continue }
            let ext = (entry.fileName as NSString).pathExtension
            let src = cacheDir.appendingPathComponent(entry.fileName)
            let dst = cacheDir.appendingPathComponent("\(targetKey).\(ext)")
            if FileManager.default.fileExists(atPath: dst.path) {
                try? FileManager.default.removeItem(at: src)
            } else {
                try? FileManager.default.moveItem(at: src, to: dst)
            }
        }
    }

    public func stats() -> AudioCacheStats {
        ioLock.lock()
        defer { ioLock.unlock() }
        let entries = listEntriesLocked()
        let total = entries.reduce(Int64(0)) { $0 + $1.byteSize }
        return AudioCacheStats(fileCount: entries.count, totalBytes: total, maxBytes: maxBytes)
    }

    @discardableResult
    public func clearAll(protectedArticleIds: Set<String> = [], traceId: String? = nil) -> AudioCacheStats {
        var protectedKeys = Set(protectedArticleIds.map { Self.scopedCacheKey(for: $0, origin: nil) })
        protectedKeys.formUnion(currentLiveProtectedKeys())
        ioLock.lock()
        defer { ioLock.unlock() }

        let entries = listEntriesLocked()
        var removedCount = 0
        var removedBytes: Int64 = 0

        for entry in entries where !protectedKeys.contains(entry.key) {
            let url = cacheDir.appendingPathComponent(entry.fileName)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                removedCount += 1
                removedBytes += entry.byteSize
            }
        }

        let remaining = listEntriesLocked()
        let remainingBytes = remaining.reduce(Int64(0)) { $0 + $1.byteSize }
        AppDiagnostics.logger.log(
            .info,
            module: "speech",
            event: "cache_cleared",
            traceId: traceId,
            fields: [
                "removed_files": .integer(Int64(removedCount)),
                "removed_bytes": .integer(removedBytes),
                "remaining_files": .integer(Int64(remaining.count)),
            ]
        )
        return AudioCacheStats(fileCount: remaining.count, totalBytes: remainingBytes, maxBytes: maxBytes)
    }

    // MARK: - Internal Helpers

    private func ensureCacheDirectoryReady() {
        ioLock.lock()
        defer { ioLock.unlock() }
        if !FileManager.default.fileExists(atPath: cacheDir.path) {
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        }
        applyExcludedFromBackup(to: cacheDir)
    }

    private func applyExcludedFromBackup(to url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    private func listEntriesLocked() -> [AudioCacheEntryInfo] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var out: [AudioCacheEntryInfo] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "m4a" || ext == "mp3" || ext == "wav" else { continue }
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard vals?.isRegularFile != false else { continue }
            let key = url.deletingPathExtension().lastPathComponent
            let size = Int64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? .distantPast
            out.append(AudioCacheEntryInfo(
                key: key,
                fileName: url.lastPathComponent,
                byteSize: size,
                lastAccessedAt: date
            ))
        }
        return out
    }

    private func evictIfNeededLocked(protectedKeys: Set<String>, traceId: String?) {
        let entries = listEntriesLocked()
        let victims = Self.selectFilesForEviction(entries: entries, maxBytes: maxBytes, protectedKeys: protectedKeys)
        guard !victims.isEmpty else { return }

        var evictedBytes: Int64 = 0
        for name in victims {
            let url = cacheDir.appendingPathComponent(name)
            let sz = entries.first(where: { $0.fileName == name })?.byteSize ?? 0
            if (try? FileManager.default.removeItem(at: url)) != nil {
                evictedBytes += sz
            }
        }
        AppDiagnostics.logger.log(
            .info,
            module: "speech",
            event: "cache_evicted",
            traceId: traceId,
            fields: [
                "evicted_files": .integer(Int64(victims.count)),
                "evicted_bytes": .integer(evictedBytes),
            ]
        )
    }
}

private actor InFlightDownloadCoordinator {
    private var tasks: [String: Task<URL, Error>] = [:]

    func runDeduplicated(
        articleId: String,
        operation: @escaping @Sendable () async throws -> URL
    ) async throws -> URL {
        let key = AudioDiskCache.safeCacheKey(for: articleId)
        if let existing = tasks[key] {
            return try await existing.value
        }
        let task = Task {
            try await operation()
        }
        tasks[key] = task
        defer { tasks.removeValue(forKey: key) }
        return try await task.value
    }
}
