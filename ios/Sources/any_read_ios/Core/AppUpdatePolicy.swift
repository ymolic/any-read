import Foundation

public struct OTAAppVersionEntry: Codable, Equatable, Sendable {
    public let appKey: String?
    public let bundleId: String
    public let title: String
    public let version: String
    public let build: Int
    public let minRequiredBuild: Int
    public let force: Bool
    public let notes: String
    public let publishedAt: String?
    public let bytes: Int?
    public let plistURL: String
    public let installURL: String
    public let portalURL: String?

    public init(
        appKey: String? = nil,
        bundleId: String,
        title: String,
        version: String,
        build: Int,
        minRequiredBuild: Int = 0,
        force: Bool = false,
        notes: String = "",
        publishedAt: String? = nil,
        bytes: Int? = nil,
        plistURL: String,
        installURL: String,
        portalURL: String? = nil
    ) {
        self.appKey = appKey
        self.bundleId = bundleId
        self.title = title
        self.version = version
        self.build = build
        self.minRequiredBuild = minRequiredBuild
        self.force = force
        self.notes = notes
        self.publishedAt = publishedAt
        self.bytes = bytes
        self.plistURL = plistURL
        self.installURL = installURL
        self.portalURL = portalURL
    }
}

public struct OTAVersionsManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String?
    public let apps: [String: OTAAppVersionEntry]

    public init(schemaVersion: Int = 1, generatedAt: String? = nil, apps: [String: OTAAppVersionEntry]) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.apps = apps
    }
}

public enum AppUpdateDecision: Equatable, Sendable {
    case upToDate
    case optionalUpdate(entry: OTAAppVersionEntry, shouldShowTopBanner: Bool)
    case forcedUpdate(entry: OTAAppVersionEntry)

    public var availableEntry: OTAAppVersionEntry? {
        switch self {
        case .upToDate:
            return nil
        case .optionalUpdate(let entry, _), .forcedUpdate(let entry):
            return entry
        }
    }

    public var isForced: Bool {
        if case .forcedUpdate = self { return true }
        return false
    }

    public var topBannerEntry: OTAAppVersionEntry? {
        if case .optionalUpdate(let entry, let show) = self, show {
            return entry
        }
        return nil
    }
}

public enum AppUpdatePolicy {
    public static func isValidHTTPSURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("https://"),
              let url = URL(string: trimmed),
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    public static func isValidInstallURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "itms-services://?action=download-manifest&url="
        guard trimmed.hasPrefix(prefix),
              URL(string: trimmed) != nil else {
            return false
        }
        let manifestPart = String(trimmed.dropFirst(prefix.count))
        let decoded = manifestPart.removingPercentEncoding ?? manifestPart
        return isValidHTTPSURL(decoded)
    }

    public static func evaluate(
        manifest: OTAVersionsManifest,
        appKey: String,
        bundleId: String,
        localBuild: Int,
        dismissedBuild: Int
    ) -> AppUpdateDecision {
        guard manifest.schemaVersion == 1 else { return .upToDate }
        let candidate = manifest.apps[appKey]
            ?? manifest.apps.values.first(where: { $0.bundleId == bundleId })
        guard let entry = candidate else { return .upToDate }
        guard entry.bundleId == bundleId else { return .upToDate }
        guard entry.build > localBuild else { return .upToDate }
        guard isValidHTTPSURL(entry.plistURL), isValidInstallURL(entry.installURL) else {
            return .upToDate
        }

        let isMandatory = entry.force || (entry.minRequiredBuild > 0 && localBuild < entry.minRequiredBuild)
        if isMandatory {
            return .forcedUpdate(entry: entry)
        }
        let shouldShowBanner = entry.build > dismissedBuild
        return .optionalUpdate(entry: entry, shouldShowTopBanner: shouldShowBanner)
    }

    public static func formattedSize(bytes: Int?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }
}
