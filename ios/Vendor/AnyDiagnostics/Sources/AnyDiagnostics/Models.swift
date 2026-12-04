import Foundation

public enum DiagnosticLevel: String, Codable, CaseIterable, Sendable, Comparable {
    case trace, debug, info, warning, error, critical
    public var rank: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public enum DiagnosticValue: Codable, Sendable, Equatable {
    case string(String), integer(Int64), number(Double), bool(Bool)
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else { self = .string(try c.decode(String.self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .number(let v): try c.encode(v.isFinite ? v : 0)
        case .bool(let v): try c.encode(v)
        }
    }
}

public struct DiagnosticEvent: Codable, Sendable {
    public let schemaVersion: Int
    public let eventId: String
    public let timestampMS: Int64
    public let sessionId: String
    public let appVersion: String
    public let appBuild: String
    public let level: DiagnosticLevel
    public let module: String
    public let event: String
    public let traceId: String?
    public let fields: [String: DiagnosticValue]
}

public struct DiagnosticFile: Sendable {
    public let day: String
    public let url: URL
    public let bytes: Int
    public let uploaded: Bool
}

public struct DiagnosticBatch: Codable, Sendable {
    public let schemaVersion: Int
    public let appId: String
    public let installationId: String
    public let batchId: String
    public let day: String
    public let events: [DiagnosticEvent]
}

public struct DiagnosticConfiguration: Sendable {
    public let appId: String
    public let root: URL
    public var appVersion: String
    public var appBuild: String
    public var maximumBytes = 64 * 1024 * 1024
    public var chunkBytes = 256 * 1024
    public var queueLimit = 2048
    public init(appId: String, root: URL? = nil, appVersion: String = "0", appBuild: String = "0") {
        precondition(!appId.isEmpty && appId == DiagnosticPrivacy.label(appId, limit: 32))
        self.appId = appId
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AnyDiagnostics", isDirectory: true)
        self.appVersion = appVersion; self.appBuild = appBuild
    }
}

/// Defence in depth; callers must never supply raw credentials, bodies or personal content.
public enum DiagnosticPrivacy {
    private static let sensitive = try! NSRegularExpression(pattern: "(?i)token|secret|password|passwd|cookie|authorization|api.?key|credential|body|prompt|content|email|phone")
    private static let patterns: [NSRegularExpression] = [
        #"(?i)\b(?:https?|file|wss?)://[^\s<>\"]+"#,
        #"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#,
        #"(?i)\b(?:token|secret|password|passwd|cookie|authorization|api[_-]?key|session)\b[\"']?\s*[:=]\s*[^\r\n,;]+"#,
        #"\b[A-Za-z0-9_-]{32,}\b"#,
        #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#,
        #"\b1[3-9][0-9]{9}\b"#
    ].map { try! NSRegularExpression(pattern: $0) }
    public static func text(_ input: String) -> String {
        var s = String(input.prefix(2048)).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        for p in patterns { s = p.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "[redacted]") }
        return String(s.prefix(512))
    }
    public static func label(_ input: String, limit: Int = 64) -> String {
        String(input.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }.prefix(limit).map(Character.init))
    }
    public static func fields(_ input: [String: DiagnosticValue]) -> [String: DiagnosticValue] {
        var output: [String: DiagnosticValue] = [:]
        for key in input.keys.sorted().prefix(16) {
            guard !key.isEmpty, key == label(key), sensitive.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) == nil else { continue }
            switch input[key]! {
            case .string(let s): output[key] = .string(text(s))
            default: output[key] = input[key]
            }
        }
        return output
    }
}

public enum DiagnosticCalendar {
    public static func day(_ date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone; f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
    public static func cutoff(_ now: Date) -> String { day(now.addingTimeInterval(-6 * 86400)) }
}
