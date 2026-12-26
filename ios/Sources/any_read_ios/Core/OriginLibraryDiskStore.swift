import Foundation

/// Explicit ownership and monotonic sequence metadata for the global `articles.json` / `vocab.json` mirror files.
public struct LibraryDiskStateManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var globalFilesOwnerOrigin: String
    public var writeSequence: UInt64
    public var updatedAtMs: Int64

    public init(
        schemaVersion: Int = 1,
        globalFilesOwnerOrigin: String,
        writeSequence: UInt64,
        updatedAtMs: Int64
    ) {
        self.schemaVersion = schemaVersion
        self.globalFilesOwnerOrigin = globalFilesOwnerOrigin
        self.writeSequence = writeSequence
        self.updatedAtMs = updatedAtMs
    }
}

/// Authoritative per-origin persisted library state (`origin_<32-hex>.json`).
/// Backward-compatible with v1 snapshots (`{ remoteArticles, vocabItems }`) written in v0.5.4.
public struct PerOriginLibrarySnapshot: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var origin: String
    public var writeSequence: UInt64
    public var updatedAtMs: Int64
    public var remoteArticles: [ReadArticle]
    public var vocabItems: [VocabItem]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case origin
        case writeSequence
        case updatedAtMs
        case remoteArticles
        case vocabItems
    }

    public init(
        schemaVersion: Int = 2,
        origin: String,
        writeSequence: UInt64,
        updatedAtMs: Int64,
        remoteArticles: [ReadArticle],
        vocabItems: [VocabItem]
    ) {
        self.schemaVersion = schemaVersion
        self.origin = origin
        self.writeSequence = writeSequence
        self.updatedAtMs = updatedAtMs
        self.remoteArticles = remoteArticles
        self.vocabItems = vocabItems
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        self.origin = (try? c.decode(String.self, forKey: .origin)) ?? ""
        self.writeSequence = (try? c.decode(UInt64.self, forKey: .writeSequence)) ?? 0
        self.updatedAtMs = (try? c.decode(Int64.self, forKey: .updatedAtMs)) ?? 0
        self.remoteArticles = (try? c.decode([ReadArticle].self, forKey: .remoteArticles)) ?? []
        self.vocabItems = (try? c.decode([VocabItem].self, forKey: .vocabItems)) ?? []
    }
}

public struct DiskReadFailureRecord: Sendable {
    public let target: String
    public let error: Error
    public let fileBytes: Int64

    public init(target: String, error: Error, fileBytes: Int64) {
        self.target = target
        self.error = error
        self.fileBytes = fileBytes
    }
}

public struct LibraryBootstrapResult: Sendable {
    public let ownerOriginKey: String
    public let articles: [ReadArticle]
    public let vocabItems: [VocabItem]
    public let nextWriteSequence: UInt64
    public let hadManifestOnDisk: Bool
    public let readFailures: [DiskReadFailureRecord]
}

/// Crash-safe, origin-isolated disk persistence coordinator for `ReadLibraryStore`.
///
/// Guarantees:
/// 1. `articles.json` and `vocab.json` are strictly attributed to `LibraryDiskStateManifest.globalFilesOwnerOrigin`
///    and can never contaminate a different server origin after an interrupted/killed switch (`A -> B` + SIGKILL).
/// 2. Authoritative per-origin snapshots (`origin_<32-hex>.json`) carry monotonic `writeSequence` stamps and are written
///    BEFORE global mirror files and `preferences.json`, preventing stale async writes or old v1 snapshots from
///    overwriting newer reading progress, annotations, audio revisions, or vocabulary items.
/// 3. User-created offline articles (`local_*`, excluding starter `local_demo_*`) are persisted independently in
///    `local_articles.json` so switching across servers (`A -> B -> A` or offline) never drops local documents.
public enum OriginLibraryDiskStore {
    public static func normalizeBucketOrigin(_ rawOriginOrURL: String?) -> String {
        guard let raw = rawOriginOrURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw != ServerOriginGuard.localUnboundBucketKey else {
            return ServerOriginGuard.localUnboundBucketKey
        }
        if let canonical = ServerOriginGuard.canonicalOrigin(for: raw) {
            return canonical
        }
        return ServerOriginGuard.localUnboundBucketKey
    }

    public static func manifestURL(in storeDir: URL) -> URL {
        storeDir.appendingPathComponent("library_manifest.json")
    }

    public static func localArticlesURL(in storeDir: URL) -> URL {
        storeDir.appendingPathComponent("local_articles.json")
    }

    public static func articlesURL(in storeDir: URL) -> URL {
        storeDir.appendingPathComponent("articles.json")
    }

    public static func vocabURL(in storeDir: URL) -> URL {
        storeDir.appendingPathComponent("vocab.json")
    }

    public static func originSnapshotURL(for originKey: String, in storeDir: URL) -> URL {
        let normalized = normalizeBucketOrigin(originKey)
        return storeDir.appendingPathComponent("\(ServerOriginGuard.cacheFileTag(forOrigin: normalized)).json")
    }

    public static func extractUserLocalArticles(from articles: [ReadArticle]) -> [ReadArticle] {
        var seen = Set<String>()
        var out: [ReadArticle] = []
        for a in articles where a.id.hasPrefix("local_") && !a.id.hasPrefix("local_demo_") {
            if seen.insert(a.id).inserted {
                out.append(a)
            }
        }
        return out
    }

    public static func extractRemoteArticles(from articles: [ReadArticle]) -> [ReadArticle] {
        var seen = Set<String>()
        var out: [ReadArticle] = []
        for a in articles where !a.id.hasPrefix("local_") {
            if seen.insert(a.id).inserted {
                out.append(a)
            }
        }
        return out
    }

    /// Reconciles an owned global mirror (`articles.json` / `vocab.json`) with an older or v1 per-origin snapshot
    /// so stale snapshot state can never clobber newer progress, audio revisions, or vocabulary changes.
    public static func reconcileOwnedGlobalWithSnapshot(
        ownerOriginKey: String,
        existingSnapshot: PerOriginLibrarySnapshot?,
        globalArticles: [ReadArticle]?,
        globalVocab: [VocabItem]?,
        sequence: UInt64,
        nowMs: Int64
    ) -> PerOriginLibrarySnapshot {
        let snapById: [String: ReadArticle] = Dictionary(
            uniqueKeysWithValues: (existingSnapshot?.remoteArticles ?? []).map { ($0.id, $0) }
        )

        let resolvedRemote: [ReadArticle]
        if let globalArticles {
            let globalRemote = extractRemoteArticles(from: globalArticles)
            resolvedRemote = globalRemote.map { gArt in
                guard let sArt = snapById[gArt.id] else { return gArt }
                if sArt.updatedAt > gArt.updatedAt {
                    var newer = sArt
                    if !newer.hasBodyLoaded && gArt.hasBodyLoaded {
                        newer.paragraphs = gArt.paragraphs
                        newer.annotations = gArt.annotations
                    }
                    return newer
                } else if gArt.updatedAt > sArt.updatedAt {
                    var newer = gArt
                    if !newer.hasBodyLoaded && sArt.hasBodyLoaded {
                        newer.paragraphs = sArt.paragraphs
                        newer.annotations = sArt.annotations
                    }
                    return newer
                } else {
                    var newer = gArt
                    if sArt.readProgress > newer.readProgress {
                        newer.readProgress = sArt.readProgress
                        newer.lastParagraphIndex = max(newer.lastParagraphIndex, sArt.lastParagraphIndex)
                    }
                    if !newer.hasBodyLoaded && sArt.hasBodyLoaded {
                        newer.paragraphs = sArt.paragraphs
                        newer.annotations = sArt.annotations
                    }
                    return newer
                }
            }
        } else {
            resolvedRemote = existingSnapshot?.remoteArticles ?? []
        }

        let resolvedVocab: [VocabItem]
        if let globalVocab {
            let snapVocabByNorm = Dictionary(
                (existingSnapshot?.vocabItems ?? []).map { ($0.normalizedTerm, $0) },
                uniquingKeysWith: { a, _ in a }
            )
            resolvedVocab = globalVocab.map { gItem in
                guard let sItem = snapVocabByNorm[gItem.normalizedTerm] else { return gItem }
                let gStamp = max(gItem.lastReviewedAt ?? 0, gItem.updatedAt)
                let sStamp = max(sItem.lastReviewedAt ?? 0, sItem.updatedAt)
                return (sStamp > gStamp) ? sItem : gItem
            }
        } else {
            resolvedVocab = existingSnapshot?.vocabItems ?? []
        }

        return PerOriginLibrarySnapshot(
            schemaVersion: 2,
            origin: ownerOriginKey,
            writeSequence: sequence,
            updatedAtMs: nowMs,
            remoteArticles: resolvedRemote,
            vocabItems: resolvedVocab
        )
    }

    public static func bootstrapOrRecover(
        storeDir: URL,
        targetOrigin: String?,
        legacyTokenOriginHint: String?,
        pendingDeletedArticleIds: Set<String>,
        starterArticlesProvider: () -> [ReadArticle],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> LibraryBootstrapResult {
        try? FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        var failures: [DiskReadFailureRecord] = []

        let targetKey = normalizeBucketOrigin(targetOrigin)
        let manifest: LibraryDiskStateManifest? = readJSONChecked(
            manifestURL(in: storeDir),
            target: "library_manifest",
            failures: &failures
        )
        let hadManifest = (manifest != nil)

        var maxSeq: UInt64 = manifest?.writeSequence ?? 0
        var didMutateOrMigrate = false
        var localArticles: [ReadArticle] = readJSONChecked(
            localArticlesURL(in: storeDir),
            target: "local_articles",
            failures: &failures
        ) ?? []

        if let manifest {
            let globalOwner = normalizeBucketOrigin(manifest.globalFilesOwnerOrigin)
            if globalOwner != targetKey {
                didMutateOrMigrate = true
            }
            let ownerSnap: PerOriginLibrarySnapshot? = readValidatedSnapshot(
                for: globalOwner,
                in: storeDir,
                failures: &failures
            )
            if let ownerSnap, ownerSnap.writeSequence > maxSeq {
                maxSeq = ownerSnap.writeSequence
            }
            // Salvage global mirror into `globalOwner` ONLY if `manifest` belongs to `globalOwner` AND has a newer
            // sequence than `origin_<globalOwner>.json` (protects against external stale snapshot replacement).
            if ownerSnap == nil || manifest.writeSequence > (ownerSnap?.writeSequence ?? 0) {
                let globalArticles: [ReadArticle]? = readJSONChecked(
                    articlesURL(in: storeDir),
                    target: "articles",
                    failures: &failures
                )
                let globalVocab: [VocabItem]? = readJSONChecked(
                    vocabURL(in: storeDir),
                    target: "vocab",
                    failures: &failures
                )
                if globalArticles != nil || globalVocab != nil {
                    if let globalArticles {
                        localArticles = mergeLocalArticles(primary: extractUserLocalArticles(from: globalArticles), secondary: localArticles)
                    }
                    maxSeq &+= 1
                    let salvaged = reconcileOwnedGlobalWithSnapshot(
                        ownerOriginKey: globalOwner,
                        existingSnapshot: ownerSnap,
                        globalArticles: globalArticles,
                        globalVocab: globalVocab,
                        sequence: maxSeq,
                        nowMs: nowMs
                    )
                    try? writeAtomic(salvaged, to: originSnapshotURL(for: globalOwner, in: storeDir))
                    didMutateOrMigrate = true
                }
            }
        } else {
            didMutateOrMigrate = true
            // One-time upgrade from pre-manifest store (<= v0.5.4 / 254e3f9) or deleted manifest:
            let legacyOwner: String = {
                if let hint = legacyTokenOriginHint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let normHint = normalizeBucketOrigin(hint)
                    if normHint != ServerOriginGuard.localUnboundBucketKey {
                        return normHint
                    }
                }
                return targetKey
            }()

            let globalArticles: [ReadArticle]? = readJSONChecked(
                articlesURL(in: storeDir),
                target: "articles",
                failures: &failures
            )
            let globalVocab: [VocabItem]? = readJSONChecked(
                vocabURL(in: storeDir),
                target: "vocab",
                failures: &failures
            )
            if let globalArticles {
                localArticles = mergeLocalArticles(primary: extractUserLocalArticles(from: globalArticles), secondary: localArticles)
            }

            let existingLegacySnap = readValidatedSnapshot(
                for: legacyOwner,
                in: storeDir,
                failures: &failures
            )
            if let existingLegacySnap, existingLegacySnap.writeSequence > maxSeq {
                maxSeq = existingLegacySnap.writeSequence
            }

            if globalArticles != nil || globalVocab != nil || existingLegacySnap != nil {
                maxSeq &+= 1
                let migratedSnap = reconcileOwnedGlobalWithSnapshot(
                    ownerOriginKey: legacyOwner,
                    existingSnapshot: existingLegacySnap,
                    globalArticles: globalArticles,
                    globalVocab: globalVocab,
                    sequence: maxSeq,
                    nowMs: nowMs
                )
                try? writeAtomic(migratedSnap, to: originSnapshotURL(for: legacyOwner, in: storeDir))
            }
        }

        // Now load strictly from `targetKey`'s own snapshot + shared user `local_articles.json`
        let targetSnap = readValidatedSnapshot(for: targetKey, in: storeDir, failures: &failures)
        if let targetSnap, targetSnap.writeSequence > maxSeq {
            maxSeq = targetSnap.writeSequence
        }
        if targetSnap == nil {
            didMutateOrMigrate = true
        }

        let assembledArticles = assembleWorkingArticles(
            remoteArticles: targetSnap?.remoteArticles ?? [],
            localUserArticles: localArticles,
            pendingDeletedIds: pendingDeletedArticleIds,
            starterArticlesProvider: starterArticlesProvider
        )
        let assembledVocab = targetSnap?.vocabItems ?? []

        // Skip redundant 5-file rewrite on steady-state cold start when manifest already owns `targetKey` and no salvage occurred
        if didMutateOrMigrate {
            maxSeq &+= 1
            _ = try? persistStateSynchronously(
                storeDir: storeDir,
                ownerOriginKey: targetKey,
                articles: assembledArticles,
                vocabItems: assembledVocab,
                sequence: maxSeq,
                nowMs: nowMs
            )
        }

        return LibraryBootstrapResult(
            ownerOriginKey: targetKey,
            articles: assembledArticles,
            vocabItems: assembledVocab,
            nextWriteSequence: maxSeq &+ 1,
            hadManifestOnDisk: hadManifest,
            readFailures: failures
        )
    }

    @discardableResult
    public static func persistStateSynchronously(
        storeDir: URL,
        ownerOriginKey: String,
        articles: [ReadArticle],
        vocabItems: [VocabItem],
        sequence: UInt64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> PerOriginLibrarySnapshot {
        let normalizedOwner = normalizeBucketOrigin(ownerOriginKey)
        let userLocals = extractUserLocalArticles(from: articles)
        let remotes = extractRemoteArticles(from: articles)

        let snap = PerOriginLibrarySnapshot(
            schemaVersion: 2,
            origin: normalizedOwner,
            writeSequence: sequence,
            updatedAtMs: nowMs,
            remoteArticles: remotes,
            vocabItems: vocabItems
        )

        // Crash-safe write ordering:
        // 1. Independent local offline articles (`local_articles.json`)
        // 2. Authoritative per-origin snapshot (`origin_<32-hex>.json`) — guard against older sequence overwrite
        // 3. Global mirror files (`articles.json`, `vocab.json`)
        // 4. Ownership manifest (`library_manifest.json`)
        try writeAtomic(userLocals, to: localArticlesURL(in: storeDir))

        let snapURL = originSnapshotURL(for: normalizedOwner, in: storeDir)
        var dummyFailures: [DiskReadFailureRecord] = []
        if let onDiskSnap = readValidatedSnapshot(for: normalizedOwner, in: storeDir, failures: &dummyFailures),
           onDiskSnap.writeSequence > sequence {
            return onDiskSnap
        }
        try writeAtomic(snap, to: snapURL)

        if let onDiskManifest: LibraryDiskStateManifest = readJSONQuiet(manifestURL(in: storeDir)),
           onDiskManifest.writeSequence > sequence {
            return snap
        }
        try writeAtomic(articles, to: articlesURL(in: storeDir))
        try writeAtomic(vocabItems, to: vocabURL(in: storeDir))
        let manifest = LibraryDiskStateManifest(
            schemaVersion: 1,
            globalFilesOwnerOrigin: normalizedOwner,
            writeSequence: sequence,
            updatedAtMs: nowMs
        )
        try writeAtomic(manifest, to: manifestURL(in: storeDir))
        return snap
    }

    /// Executes an atomic origin switch on disk:
    /// 1. Commits outgoing `fromOriginKey`'s latest snapshot & local articles first (before `preferences.json` changes).
    /// 2. Loads incoming `toOriginKey`'s isolated snapshot + local user articles.
    /// 3. Commits incoming `toOriginKey` snapshot + global mirror + ownership manifest.
    public static func switchOriginSynchronously(
        storeDir: URL,
        fromOriginKey: String?,
        currentArticles: [ReadArticle],
        currentVocabItems: [VocabItem],
        toOriginKey: String?,
        pendingDeletedIdsForTarget: Set<String>,
        starterArticlesProvider: () -> [ReadArticle],
        allocateSequence: () -> UInt64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> (ownerOriginKey: String, articles: [ReadArticle], vocabItems: [VocabItem]) {
        let userLocalsFromMemory = extractUserLocalArticles(from: currentArticles)
        let diskLocals: [ReadArticle] = readJSONQuiet(localArticlesURL(in: storeDir)) ?? []
        let mergedLocals = mergeLocalArticles(primary: userLocalsFromMemory, secondary: diskLocals)
        try? writeAtomic(mergedLocals, to: localArticlesURL(in: storeDir))

        let nextOwner = normalizeBucketOrigin(toOriginKey)
        if let fromRaw = fromOriginKey, !fromRaw.isEmpty {
            let prevOwner = normalizeBucketOrigin(fromRaw)
            if prevOwner != nextOwner {
                let outgoingSeq = allocateSequence()
                let outgoingSnap = PerOriginLibrarySnapshot(
                    schemaVersion: 2,
                    origin: prevOwner,
                    writeSequence: outgoingSeq,
                    updatedAtMs: nowMs,
                    remoteArticles: extractRemoteArticles(from: currentArticles),
                    vocabItems: currentVocabItems
                )
                try? writeAtomic(outgoingSnap, to: originSnapshotURL(for: prevOwner, in: storeDir))
            }
        }

        var dummyFailures: [DiskReadFailureRecord] = []
        let incomingSnap = readValidatedSnapshot(for: nextOwner, in: storeDir, failures: &dummyFailures)
        let nextArticles = assembleWorkingArticles(
            remoteArticles: incomingSnap?.remoteArticles ?? [],
            localUserArticles: mergedLocals,
            pendingDeletedIds: pendingDeletedIdsForTarget,
            starterArticlesProvider: starterArticlesProvider
        )
        let nextVocab = incomingSnap?.vocabItems ?? []

        let incomingSeq = allocateSequence()
        _ = try? persistStateSynchronously(
            storeDir: storeDir,
            ownerOriginKey: nextOwner,
            articles: nextArticles,
            vocabItems: nextVocab,
            sequence: incomingSeq,
            nowMs: nowMs
        )
        return (nextOwner, nextArticles, nextVocab)
    }

    /// Consumes promoted offline vocabulary items from the `__local__` unbound snapshot during a user's first
    /// server sign-in so offline vocabulary collected prior to entering `serverBaseURL` is seamlessly merged and
    /// uploaded to that server, without leaving duplicates in `__local__` or leaking to a second server later.
    public static func consumePromotedLocalUnboundVocab(
        normalizedTerms: Set<String>,
        in storeDir: URL,
        allocateSequence: () -> UInt64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> [VocabItem] {
        guard !normalizedTerms.isEmpty else { return [] }
        var dummyFailures: [DiskReadFailureRecord] = []
        guard var localSnap = readValidatedSnapshot(
            for: ServerOriginGuard.localUnboundBucketKey,
            in: storeDir,
            failures: &dummyFailures
        ), !localSnap.vocabItems.isEmpty else {
            return []
        }
        let promoted = localSnap.vocabItems.filter { normalizedTerms.contains($0.normalizedTerm) }
        guard !promoted.isEmpty else { return [] }
        localSnap.schemaVersion = 2
        localSnap.origin = ServerOriginGuard.localUnboundBucketKey
        localSnap.vocabItems.removeAll { normalizedTerms.contains($0.normalizedTerm) }
        localSnap.writeSequence = allocateSequence()
        localSnap.updatedAtMs = nowMs
        try? writeAtomic(localSnap, to: originSnapshotURL(for: ServerOriginGuard.localUnboundBucketKey, in: storeDir))
        return promoted
    }

    /// Purges a signed-out origin's persisted remote articles and vocabulary snapshot from disk while preserving
    /// user-created offline `local_*` articles, and reconciles global mirror files if `activeOwnerKey` matches.
    public static func purgeSignedOutOriginSynchronously(
        storeDir: URL,
        signedOutOriginKey: String?,
        activeOwnerKey: String,
        preservedArticles: [ReadArticle],
        sequence: UInt64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        let userLocals = extractUserLocalArticles(from: preservedArticles)
        try? writeAtomic(userLocals, to: localArticlesURL(in: storeDir))

        if let rawSignedOut = signedOutOriginKey,
           !rawSignedOut.isEmpty {
            let normSignedOut = normalizeBucketOrigin(rawSignedOut)
            if normSignedOut != ServerOriginGuard.localUnboundBucketKey {
                let emptyTombstone = PerOriginLibrarySnapshot(
                    origin: normSignedOut,
                    writeSequence: sequence,
                    updatedAtMs: nowMs,
                    remoteArticles: [],
                    vocabItems: []
                )
                try? writeAtomic(emptyTombstone, to: originSnapshotURL(for: normSignedOut, in: storeDir))
            }
        }

        let normActive = normalizeBucketOrigin(activeOwnerKey)
        if normActive != ServerOriginGuard.localUnboundBucketKey {
            let emptyActiveTombstone = PerOriginLibrarySnapshot(
                origin: normActive,
                writeSequence: sequence,
                updatedAtMs: nowMs,
                remoteArticles: [],
                vocabItems: []
            )
            try? writeAtomic(emptyActiveTombstone, to: originSnapshotURL(for: normActive, in: storeDir))
        } else {
            try? FileManager.default.removeItem(at: originSnapshotURL(for: normActive, in: storeDir))
        }
        _ = try? persistStateSynchronously(
            storeDir: storeDir,
            ownerOriginKey: normActive,
            articles: preservedArticles,
            vocabItems: [],
            sequence: sequence,
            nowMs: nowMs
        )
    }

    // MARK: - Internal Helpers

    private static func assembleWorkingArticles(
        remoteArticles: [ReadArticle],
        localUserArticles: [ReadArticle],
        pendingDeletedIds: Set<String>,
        starterArticlesProvider: () -> [ReadArticle]
    ) -> [ReadArticle] {
        var out = remoteArticles.filter { !pendingDeletedIds.contains($0.id) }
        var seen = Set(out.map(\.id))
        for loc in localUserArticles where seen.insert(loc.id).inserted {
            out.append(loc)
        }
        return out.isEmpty ? starterArticlesProvider() : out
    }

    private static func mergeLocalArticles(primary: [ReadArticle], secondary: [ReadArticle]) -> [ReadArticle] {
        let secById = Dictionary(uniqueKeysWithValues: secondary.map { ($0.id, $0) })
        var seen = Set<String>()
        var out: [ReadArticle] = []
        for p in primary where seen.insert(p.id).inserted {
            if let s = secById[p.id], s.updatedAt > p.updatedAt {
                out.append(s)
            } else {
                out.append(p)
            }
        }
        for s in secondary where seen.insert(s.id).inserted {
            out.append(s)
        }
        return out
    }

    private static func readValidatedSnapshot(
        for originKey: String,
        in storeDir: URL,
        failures: inout [DiskReadFailureRecord]
    ) -> PerOriginLibrarySnapshot? {
        let normalized = normalizeBucketOrigin(originKey)
        let url = originSnapshotURL(for: normalized, in: storeDir)
        guard let snap: PerOriginLibrarySnapshot = readJSONChecked(url, target: "origin_snapshot", failures: &failures) else {
            return nil
        }
        // Reject cross-origin snapshot file tampering/mismatch if v2 `origin` field is populated
        if !snap.origin.isEmpty && normalizeBucketOrigin(snap.origin) != normalized {
            return nil
        }
        return snap
    }

    private static func writeAtomic<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    private static func readJSONQuiet<T: Decodable>(_ url: URL) -> T? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func readJSONChecked<T: Decodable>(
        _ url: URL,
        target: String,
        failures: inout [DiskReadFailureRecord]
    ) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            failures.append(DiskReadFailureRecord(target: target, error: error, fileBytes: size))
            return nil
        }
    }
}
