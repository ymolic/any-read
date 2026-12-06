import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Compact, zero-network snapshot entry shared with Home Screen & Lock Screen Widgets.
public struct WidgetVocabEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let term: String
    public let phonetic: String
    public let conciseMeaning: String
    public let contextSentence: String
    public let sourceLabel: String
    public let fsrsState: String
    public let dueAt: Int64
    public let retrievabilityPct: Int

    public init(
        id: String,
        term: String,
        phonetic: String,
        conciseMeaning: String,
        contextSentence: String,
        sourceLabel: String,
        fsrsState: String,
        dueAt: Int64,
        retrievabilityPct: Int
    ) {
        self.id = id
        self.term = term
        self.phonetic = phonetic
        self.conciseMeaning = conciseMeaning
        self.contextSentence = contextSentence
        self.sourceLabel = sourceLabel
        self.fsrsState = fsrsState
        self.dueAt = dueAt
        self.retrievabilityPct = retrievabilityPct
    }
}

/// Complete lightweight Widget payload stored in `widget_snapshot.json`.
public struct WidgetStudySnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: Int64
    public let dueCount: Int
    public let newCount: Int
    public let masteredCount: Int
    public let totalCount: Int
    public let streakDays: Int
    public let topItems: [WidgetVocabEntry]

    public init(
        schemaVersion: Int = 1,
        generatedAt: Int64,
        dueCount: Int,
        newCount: Int,
        masteredCount: Int,
        totalCount: Int,
        streakDays: Int,
        topItems: [WidgetVocabEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.dueCount = dueCount
        self.newCount = newCount
        self.masteredCount = masteredCount
        self.totalCount = totalCount
        self.streakDays = streakDays
        self.topItems = topItems
    }

    public var pendingActionCount: Int {
        dueCount + newCount
    }
}

/// Deep-link routes supported by `anyread://`.
public enum AnyReadDeepLink: Equatable, Sendable {
    case startReview
    case openVocabDetail(id: String)
    case openScanner

    public static func parse(_ url: URL) -> AnyReadDeepLink? {
        guard url.scheme?.lowercased() == "anyread" else { return nil }
        let host = (url.host ?? "").lowercased()
        let pathParts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }

        switch host {
        case "review":
            return .startReview
        case "scan", "ocr":
            return .openScanner
        case "vocab":
            if let itemId = pathParts.first, !itemId.isEmpty {
                return .openVocabDetail(id: itemId)
            }
            return .startReview
        default:
            if pathParts.first?.lowercased() == "review" {
                return .startReview
            }
            if pathParts.first?.lowercased() == "vocab", pathParts.count >= 2 {
                return .openVocabDetail(id: pathParts[1])
            }
            return nil
        }
    }
}

/// Writes & reads `widget_snapshot.json` into App Group `group.app.anyread.ios` (when provisioned)
/// AND local `AnyReadStore/widget_snapshot.json` fallback so both main App and future WidgetExtension share one contract.
public enum WidgetSnapshotStore {
    public static let appGroupIdentifier: String = {
        if let explicit = (Bundle.main.object(forInfoDictionaryKey: "AnyReadAppGroupIdentifier") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           !explicit.contains("$(") {
            return explicit
        }
        let bid = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "group.\(bid.isEmpty ? "app.anyread.ios" : bid)"
    }()
    public static let snapshotFileName = "widget_snapshot.json"
    public static let maxTopItems = 8

    public static func buildSnapshot(
        vocabItems: [VocabItem],
        streakDays: Int,
        nowMs: Int64 = FSRSEngine.currentEpochMS()
    ) -> WidgetStudySnapshot {
        let dueCount = vocabItems.filter { $0.fsrsState != .new && $0.dueAt <= nowMs }.count
        let newCount = vocabItems.filter { $0.fsrsState == .new }.count
        let masteredCount = vocabItems.filter { $0.status == .mastered }.count

        let prioritized = FSRSEngine.buildReviewQueue(from: vocabItems, at: nowMs, includeAheadFallback: true)
        let entries: [WidgetVocabEntry] = prioritized.prefix(maxTopItems).map { item in
            let firstLineMeaning = item.meaning
                .replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""
            let cleanedMeaning = firstLineMeaning.hasPrefix("a. ")
                ? "adj. " + firstLineMeaning.dropFirst(3)
                : firstLineMeaning

            let primaryEncounter = item.encounters.first
            let sentence = primaryEncounter?.sentence.isEmpty == false
                ? (primaryEncounter?.sentence ?? "")
                : item.contextSentence
            let platformRaw = primaryEncounter?.sourcePlatform.isEmpty == false
                ? (primaryEncounter?.sourcePlatform ?? "")
                : item.sourcePlatform
            let titleRaw = primaryEncounter?.articleTitle.isEmpty == false
                ? (primaryEncounter?.articleTitle ?? "")
                : item.sourceTitle
            let sourceParts = [
                platformRaw.isEmpty ? nil : platformDisplayLabel(platformRaw),
                titleRaw.isEmpty ? nil : titleRaw,
            ].compactMap { $0 }

            let rPct = item.fsrsState == .new
                ? 0
                : Int((FSRSEngine.retrievability(of: item, at: nowMs) * 100.0).rounded())

            return WidgetVocabEntry(
                id: item.id,
                term: item.term,
                phonetic: item.phonetic,
                conciseMeaning: String(cleanedMeaning.prefix(80)),
                contextSentence: String(sentence.prefix(160)),
                sourceLabel: String(sourceParts.joined(separator: " · ").prefix(64)),
                fsrsState: item.fsrsState.rawValue,
                dueAt: item.dueAt,
                retrievabilityPct: rPct
            )
        }

        return WidgetStudySnapshot(
            generatedAt: nowMs,
            dueCount: dueCount,
            newCount: newCount,
            masteredCount: masteredCount,
            totalCount: vocabItems.count,
            streakDays: streakDays,
            topItems: entries
        )
    }

    @discardableResult
    public static func writeSnapshot(
        _ snapshot: WidgetStudySnapshot,
        fallbackDirectory: URL
    ) -> (wroteAppGroup: Bool, wroteFallback: Bool) {
        guard let data = try? JSONEncoder().encode(snapshot) else {
            return (false, false)
        }

        var wroteGroup = false
        #if os(iOS) || os(macOS)
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            let target = groupURL.appendingPathComponent(snapshotFileName)
            if (try? data.write(to: target, options: .atomic)) != nil {
                wroteGroup = true
            }
        }
        #endif

        try? FileManager.default.createDirectory(at: fallbackDirectory, withIntermediateDirectories: true)
        let fallbackTarget = fallbackDirectory.appendingPathComponent(snapshotFileName)
        let wroteLocal = (try? data.write(to: fallbackTarget, options: .atomic)) != nil

        #if canImport(WidgetKit)
        if #available(iOS 14.0, *) {
            WidgetKit.WidgetCenter.shared.reloadAllTimelines()
        }
        #endif

        return (wroteGroup, wroteLocal)
    }

    public static func readSnapshot(fallbackDirectory: URL? = nil) -> WidgetStudySnapshot? {
        #if os(iOS) || os(macOS)
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            let target = groupURL.appendingPathComponent(snapshotFileName)
            if let data = try? Data(contentsOf: target),
               let decoded = try? JSONDecoder().decode(WidgetStudySnapshot.self, from: data) {
                return decoded
            }
        }
        #endif
        if let fallbackDirectory {
            let target = fallbackDirectory.appendingPathComponent(snapshotFileName)
            if let data = try? Data(contentsOf: target),
               let decoded = try? JSONDecoder().decode(WidgetStudySnapshot.self, from: data) {
                return decoded
            }
        }
        return nil
    }

    private static func platformDisplayLabel(_ platform: String) -> String {
        switch platform.lowercased() {
        case "douyin": return "抖音"
        case "youtube": return "YouTube"
        case "bilibili": return "B站"
        case "tiktok": return "TikTok"
        case "podcast": return "播客"
        case "web": return "网页"
        case "book": return "书籍"
        case "photo": return "拍照"
        case "manual": return "手动"
        default: return platform.uppercased()
        }
    }
}
