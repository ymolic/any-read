import Foundation

/// Pure Swift 6 origin normalizer, plaintext HTTP transport guard, per-origin Keychain account binder,
/// monotonic session-epoch race guard, and origin-partitioned offline sync ledgers.
public enum ServerOriginGuard {
    public static let localUnboundBucketKey = "__local__"
    public static let legacyKeychainAccount = "anyread_server_access_token"
    public static let scopedKeychainPrefix = "anyread_server_access_token::"

    /// Canonicalizes a server URL (e.g. `https://Read.Example.com/read/v1/`) to `scheme://host:port`
    /// (`https://read.example.com:443`). Rejects userinfo, fragments, non-HTTP(S) schemes, and invalid ports.
    public static func canonicalOrigin(for rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let rawScheme = comps.scheme?.lowercased(),
              (rawScheme == "https" || rawScheme == "http"),
              comps.user == nil,
              comps.password == nil,
              comps.fragment == nil,
              let rawHost = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty else {
            return nil
        }

        let bareHost = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !bareHost.isEmpty, !bareHost.contains("/"), !bareHost.contains("\\"), !bareHost.contains("@") else {
            return nil
        }

        let port: Int
        if let explicitPort = comps.port {
            guard (1...65535).contains(explicitPort) else { return nil }
            port = explicitPort
        } else {
            port = (rawScheme == "https") ? 443 : 80
        }

        let formattedHost = bareHost.contains(":") ? "[\(bareHost)]" : bareHost
        return "\(rawScheme)://\(formattedHost):\(port)"
    }

    /// Returns `true` when `rawHost` is loopback or private/local LAN where plaintext `http://` is permitted
    /// for local development (`127.0.0.0/8`, `::1`, RFC1918, link-local, Tailscale CGNAT `100.64.0.0/10`, `.local`).
    public static func isAllowedPlaintextHTTPHost(_ rawHost: String) -> Bool {
        let clean = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .components(separatedBy: "%").first ?? ""
        guard !clean.isEmpty else { return false }

        if clean == "localhost"
            || clean == "::1"
            || clean.hasSuffix(".localhost")
            || clean.hasSuffix(".local")
            || clean.hasSuffix(".internal")
            || clean.hasSuffix(".home.arpa") {
            return true
        }

        if let octets = parseIPv4Octets(clean) {
            let a = octets[0]
            let b = octets[1]
            return a == 127
                || a == 10
                || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168)
                || (a == 169 && b == 254)
                || (a == 100 && (64...127).contains(b))
        }

        if clean.contains(":") {
            if clean.hasPrefix("::ffff:") {
                let tail = String(clean.dropFirst("::ffff:".count))
                if let octets = parseIPv4Octets(tail) {
                    let a = octets[0]
                    let b = octets[1]
                    return a == 127 || a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                }
            }
            return clean.hasPrefix("fc")
                || clean.hasPrefix("fd")
                || clean.hasPrefix("fe8")
                || clean.hasPrefix("fe9")
                || clean.hasPrefix("fea")
                || clean.hasPrefix("feb")
        }

        // Single-label local hostname (e.g. "macmini", "homelab")
        if !clean.contains(".") {
            return clean.unicodeScalars.allSatisfy {
                ($0.value >= 97 && $0.value <= 122)
                    || ($0.value >= 48 && $0.value <= 57)
                    || $0.value == 45
            }
        }

        return false
    }

    /// Enforces `https://` for all public hosts, permitting `http://` strictly on loopback and private LAN hosts.
    public static func isTransportAllowed(for rawURL: String) -> Bool {
        guard canonicalOrigin(for: rawURL) != nil,
              let comps = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host else {
            return false
        }
        if scheme == "https" { return true }
        if scheme == "http" { return isAllowedPlaintextHTTPHost(host) }
        return false
    }

    /// Produces a deterministic origin-bound Keychain account identifier (`anyread_server_access_token::<32-hex>`).
    public static func keychainAccount(forOrigin origin: String) -> String {
        scopedKeychainPrefix + originDigestHex(origin)
    }

    /// Produces a safe filename tag (`origin_<32-hex>.json`) for per-origin cached remote state.
    public static func cacheFileTag(forOrigin origin: String) -> String {
        "origin_" + originDigestHex(origin)
    }

    /// Deterministic 128-bit dual-seed FNV-1a hex digest (32 lowercase hex chars, portable across iOS/macOS/Linux).
    public static func originDigestHex(_ origin: String) -> String {
        let normalized = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in normalized.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 0x100000001b3
            h2 ^= UInt64(byte ^ 0x5c)
            h2 &*= 0x100000001b3
        }
        return String(format: "%016llx%016llx", h1, h2)
    }

    private static func parseIPv4Octets(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(4)
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let val = Int(p), (0...255).contains(val) else {
                return nil
            }
            nums.append(val)
        }
        return nums
    }
}

/// Immutable snapshot of the authenticated server session captured before an `await` suspension point.
public struct BoundServerSession: Equatable, Sendable {
    public let epoch: UInt64
    public let origin: String
    public let baseURL: String
    public let token: String

    public init(epoch: UInt64, origin: String, baseURL: String, token: String) {
        self.epoch = epoch
        self.origin = origin
        self.baseURL = baseURL
        self.token = token
    }

    public func matches(currentEpoch: UInt64, currentOrigin: String?) -> Bool {
        epoch == currentEpoch && currentOrigin == origin && !origin.isEmpty && !token.isEmpty
    }
}

/// Origin-partitioned pending vocabulary sync ledger with lossless migration from pre-v0.5.5 flat JSON.
public struct PendingVocabOriginBucket: Codable, Equatable, Sendable {
    public var pendingUpsertTerms: Set<String>
    public var pendingDeleteIds: Set<String>

    public init(pendingUpsertTerms: Set<String> = [], pendingDeleteIds: Set<String> = []) {
        self.pendingUpsertTerms = pendingUpsertTerms
        self.pendingDeleteIds = pendingDeleteIds
    }

    public var isEmpty: Bool {
        pendingUpsertTerms.isEmpty && pendingDeleteIds.isEmpty
    }
}

public struct ScopedPendingVocabSyncLedger: Codable, Equatable, Sendable {
    public var byOrigin: [String: PendingVocabOriginBucket] = [:]
    public var legacyUnassigned: PendingVocabOriginBucket? = nil

    enum CodingKeys: String, CodingKey {
        case byOrigin
        case pendingUpsertTerms
        case pendingDeleteIds
    }

    public init(byOrigin: [String: PendingVocabOriginBucket] = [:]) {
        self.byOrigin = byOrigin
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let scoped = try? c.decode([String: PendingVocabOriginBucket].self, forKey: .byOrigin) {
            self.byOrigin = scoped
            self.legacyUnassigned = nil
            return
        }
        let upserts = (try? c.decode(Set<String>.self, forKey: .pendingUpsertTerms)) ?? []
        let deletes = (try? c.decode(Set<String>.self, forKey: .pendingDeleteIds)) ?? []
        let bucket = PendingVocabOriginBucket(pendingUpsertTerms: upserts, pendingDeleteIds: deletes)
        self.byOrigin = [:]
        self.legacyUnassigned = bucket.isEmpty ? nil : bucket
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let compacted = byOrigin.filter { !$0.value.isEmpty }
        try c.encode(compacted, forKey: .byOrigin)
    }

    public mutating func assignLegacyIfNeeded(to originKey: String) -> Bool {
        guard let legacy = legacyUnassigned, !legacy.isEmpty else {
            legacyUnassigned = nil
            return false
        }
        var existing = byOrigin[originKey] ?? PendingVocabOriginBucket()
        existing.pendingUpsertTerms.formUnion(legacy.pendingUpsertTerms)
        existing.pendingDeleteIds.formUnion(legacy.pendingDeleteIds)
        byOrigin[originKey] = existing
        legacyUnassigned = nil
        return true
    }

    public mutating func promoteLocalUnboundUpserts(to origin: String) -> Bool {
        guard !origin.isEmpty, origin != ServerOriginGuard.localUnboundBucketKey,
              let localBucket = byOrigin[ServerOriginGuard.localUnboundBucketKey],
              !localBucket.pendingUpsertTerms.isEmpty else {
            return false
        }
        var target = byOrigin[origin] ?? PendingVocabOriginBucket()
        target.pendingUpsertTerms.formUnion(localBucket.pendingUpsertTerms)
        byOrigin[origin] = target
        byOrigin.removeValue(forKey: ServerOriginGuard.localUnboundBucketKey)
        return true
    }

    public func bucket(for originKey: String) -> PendingVocabOriginBucket {
        byOrigin[originKey] ?? PendingVocabOriginBucket()
    }

    public mutating func updateBucket(for originKey: String, _ mutate: (inout PendingVocabOriginBucket) -> Void) {
        var b = byOrigin[originKey] ?? PendingVocabOriginBucket()
        mutate(&b)
        if b.isEmpty {
            byOrigin.removeValue(forKey: originKey)
        } else {
            byOrigin[originKey] = b
        }
    }
}

/// Origin-partitioned pending article deletion queue with lossless migration from pre-v0.5.5 flat array JSON.
public struct ScopedPendingArticleDeletes: Codable, Equatable, Sendable {
    public var byOrigin: [String: Set<String>] = [:]
    public var legacyUnassigned: Set<String>? = nil

    enum CodingKeys: String, CodingKey {
        case byOrigin
    }

    public init(byOrigin: [String: Set<String>] = [:]) {
        self.byOrigin = byOrigin
    }

    public init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: CodingKeys.self),
           let scoped = try? c.decode([String: Set<String>].self, forKey: .byOrigin) {
            self.byOrigin = scoped
            self.legacyUnassigned = nil
            return
        }
        let single = try decoder.singleValueContainer()
        let flat = (try? single.decode(Set<String>.self)) ?? []
        self.byOrigin = [:]
        self.legacyUnassigned = flat.isEmpty ? nil : flat
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let compacted = byOrigin.filter { !$0.value.isEmpty }
        try c.encode(compacted, forKey: .byOrigin)
    }

    public mutating func assignLegacyIfNeeded(to originKey: String) -> Bool {
        guard let legacy = legacyUnassigned, !legacy.isEmpty else {
            legacyUnassigned = nil
            return false
        }
        guard !originKey.isEmpty, originKey != ServerOriginGuard.localUnboundBucketKey else {
            legacyUnassigned = nil
            return true
        }
        var set = byOrigin[originKey] ?? []
        set.formUnion(legacy)
        byOrigin[originKey] = set
        legacyUnassigned = nil
        return true
    }

    public func ids(for origin: String?) -> Set<String> {
        guard let origin, !origin.isEmpty else { return [] }
        return byOrigin[origin] ?? []
    }

    public mutating func insert(_ articleId: String, for origin: String?) {
        guard let origin, !origin.isEmpty else { return }
        var set = byOrigin[origin] ?? []
        set.insert(articleId)
        byOrigin[origin] = set
    }

    public mutating func subtract(_ confirmed: Set<String>, for origin: String?) {
        guard let origin, !origin.isEmpty, var set = byOrigin[origin] else { return }
        set.subtract(confirmed)
        if set.isEmpty {
            byOrigin.removeValue(forKey: origin)
        } else {
            byOrigin[origin] = set
        }
    }
}
