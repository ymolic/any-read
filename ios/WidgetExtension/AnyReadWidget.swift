import Foundation
import SwiftUI
import WidgetKit

/// Standalone monochrome Home Screen & Lock Screen Widget target (`app.anyread.ios.widget`).
/// Reads `widget_snapshot.json` written by `WidgetSnapshotStore` inside App Group `group.app.anyread.ios`
/// with zero network calls and minimal memory footprint.
///
/// Enablement note: Once explicit provisioning profiles with App Group `group.app.anyread.ios` are configured
/// in your Apple Developer account, expose this target in `ios/Package.swift` / Xcode or `ios/xtool.yml` (`extensions:`).
public struct AnyReadWidgetPayload: Codable {
    public struct Item: Codable, Identifiable {
        public let id: String
        public let term: String
        public let phonetic: String
        public let conciseMeaning: String
        public let contextSentence: String
        public let sourceLabel: String
        public let fsrsState: String
        public let dueAt: Int64
        public let retrievabilityPct: Int
    }

    public let schemaVersion: Int
    public let generatedAt: Int64
    public let dueCount: Int
    public let newCount: Int
    public let masteredCount: Int
    public let totalCount: Int
    public let streakDays: Int
    public let topItems: [Item]

    public var pendingCount: Int { dueCount + newCount }
}

public struct AnyReadTimelineEntry: TimelineEntry {
    public let date: Date
    public let snapshot: AnyReadWidgetPayload
}

public struct AnyReadTimelineProvider: TimelineProvider {
    private static let appGroupId: String = {
        if let explicit = (Bundle.main.object(forInfoDictionaryKey: "AnyReadAppGroupIdentifier") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           !explicit.contains("$(") {
            return explicit
        }
        let bid = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if bid.hasSuffix(".widget") {
            let host = String(bid.dropLast(".widget".count))
            if !host.isEmpty { return "group.\(host)" }
        }
        return "group.app.anyread.ios"
    }()
    private static let fileName = "widget_snapshot.json"

    public init() {}

    public func placeholder(in context: Context) -> AnyReadTimelineEntry {
        AnyReadTimelineEntry(date: Date(), snapshot: Self.sampleSnapshot())
    }

    public func getSnapshot(in context: Context, completion: @escaping (AnyReadTimelineEntry) -> Void) {
        let payload = Self.loadSnapshot() ?? Self.sampleSnapshot()
        completion(AnyReadTimelineEntry(date: Date(), snapshot: payload))
    }

    public func getTimeline(in context: Context, completion: @escaping (Timeline<AnyReadTimelineEntry>) -> Void) {
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        var payload = Self.loadSnapshot() ?? Self.emptySnapshot()
        if payload.generatedAt > 0 && nowMs > payload.generatedAt {
            let newlyMatured = payload.topItems.filter {
                $0.fsrsState != "new" && $0.dueAt > payload.generatedAt && $0.dueAt <= nowMs
            }.count
            if newlyMatured > 0 {
                payload = AnyReadWidgetPayload(
                    schemaVersion: payload.schemaVersion,
                    generatedAt: payload.generatedAt,
                    dueCount: payload.dueCount + newlyMatured,
                    newCount: payload.newCount,
                    masteredCount: payload.masteredCount,
                    totalCount: payload.totalCount,
                    streakDays: payload.streakDays,
                    topItems: payload.topItems
                )
            }
        }
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 30, to: now) ?? now.addingTimeInterval(1800)
        completion(Timeline(entries: [AnyReadTimelineEntry(date: now, snapshot: payload)], policy: .after(nextRefresh)))
    }

    private static func loadSnapshot() -> AnyReadWidgetPayload? {
        guard let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) else {
            return nil
        }
        let url = dir.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AnyReadWidgetPayload.self, from: data)
    }

    private static func sampleSnapshot() -> AnyReadWidgetPayload {
        AnyReadWidgetPayload(
            schemaVersion: 1,
            generatedAt: Int64(Date().timeIntervalSince1970 * 1000),
            dueCount: 4,
            newCount: 2,
            masteredCount: 18,
            totalCount: 24,
            streakDays: 5,
            topItems: [
                .init(
                    id: "sample",
                    term: "boil down to",
                    phonetic: "",
                    conciseMeaning: "归结为；核心在于",
                    contextSentence: "It all boils down to one simple rule of thumb.",
                    sourceLabel: "抖音 · Why Most People Never Finish Learning English",
                    fsrsState: "review",
                    dueAt: 0,
                    retrievabilityPct: 86
                ),
            ]
        )
    }

    private static func emptySnapshot() -> AnyReadWidgetPayload {
        AnyReadWidgetPayload(
            schemaVersion: 1,
            generatedAt: Int64(Date().timeIntervalSince1970 * 1000),
            dueCount: 0,
            newCount: 0,
            masteredCount: 0,
            totalCount: 0,
            streakDays: 0,
            topItems: []
        )
    }
}

private struct AnyReadWidgetEntryView: View {
    let entry: AnyReadTimelineEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme

    private var primaryItem: AnyReadWidgetPayload.Item? {
        entry.snapshot.topItems.first
    }

    private var deepLinkURL: URL {
        if let id = primaryItem?.id,
           id != "sample",
           !id.isEmpty,
           entry.snapshot.pendingCount == 0,
           let encoded = id.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))),
           let url = URL(string: "anyread://vocab/\(encoded)") {
            return url
        }
        return URL(string: "anyread://review")!
    }

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                switch family {
                case .accessoryCircular:
                    lockScreenCircularView
                case .accessoryRectangular:
                    lockScreenRectangularView
                case .systemMedium:
                    homeMediumView
                default:
                    homeSmallView
                }
            } else {
                switch family {
                case .systemMedium:
                    homeMediumView
                default:
                    homeSmallView
                }
            }
        }
        .widgetURL(deepLinkURL)
        .compatibleWidgetContainerBackground(isDark: colorScheme == .dark, family: family)
    }

    private var homeSmallView: some View {
        let isDark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text("ANY READ")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                if entry.snapshot.pendingCount > 0 {
                    Text("\(entry.snapshot.pendingCount)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(isDark ? Color.white : Color.black))
                        .foregroundStyle(isDark ? Color.black : Color.white)
                }
            }

            Spacer(minLength: 2)

            if let item = primaryItem {
                Text(item.term)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if !item.phonetic.isEmpty {
                    Text("/\(item.phonetic)/")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text(item.conciseMeaning)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text("今日已清空")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.primary)
                Text("打开精读收集新语境")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var homeMediumView: some View {
        let isDark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let item = primaryItem {
                    Text(item.term)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !item.phonetic.isEmpty {
                        Text("/\(item.phonetic)/")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("Any Read 今日复习")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.primary)
                }
                Spacer()
                Text(entry.snapshot.pendingCount > 0 ? "待复习 \(entry.snapshot.pendingCount)" : "全部完成")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.07)))
                    .foregroundStyle(.primary)
            }

            if let item = primaryItem {
                Text(item.conciseMeaning)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)

                if !item.contextSentence.isEmpty {
                    Text(item.contextSentence)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if !item.sourceLabel.isEmpty {
                    Text(item.sourceLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @available(iOS 16.0, *)
    private var lockScreenCircularView: some View {
        let total = max(1, entry.snapshot.totalCount)
        let doneRatio = min(1.0, max(0.0, Double(total - entry.snapshot.pendingCount) / Double(total)))
        return Gauge(value: doneRatio) {
            Image(systemName: "book.closed.fill")
                .font(.system(size: 9))
        } currentValueLabel: {
            Text("\(entry.snapshot.pendingCount)")
                .font(.system(size: 14, weight: .bold, design: .monospaced))
        }
        .gaugeStyle(.accessoryCircular)
    }

    @available(iOS 16.0, *)
    private var lockScreenRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let item = primaryItem {
                HStack(spacing: 4) {
                    Text(item.term)
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if entry.snapshot.pendingCount > 0 {
                        Text("\(entry.snapshot.pendingCount)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(item.conciseMeaning)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("Any Read")
                    .font(.system(size: 13, weight: .bold))
                Text("今日复习已完成")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

@main
public struct AnyReadWidgetBundle: Widget {
    public let kind: String = "AnyReadVocabWidget"

    public init() {}

    private var supportedFamilies: [WidgetFamily] {
        if #available(iOS 16.0, *) {
            return [.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular]
        }
        return [.systemSmall, .systemMedium]
    }

    public var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AnyReadTimelineProvider()) { entry in
            AnyReadWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Any Read 记忆卡")
        .description("极简黑白生词与 FSRS 今日到期提醒，轻触直达复习。")
        .supportedFamilies(supportedFamilies)
        .compatibleContentMarginsDisabled()
    }
}

private extension View {
    @ViewBuilder
    func compatibleWidgetContainerBackground(isDark: Bool, family: WidgetFamily) -> some View {
        let surface = isDark ? Color.black : Color.white
        if #available(iOS 17.0, *) {
            if family == .accessoryCircular || family == .accessoryRectangular {
                self.containerBackground(.clear, for: .widget)
            } else {
                self.containerBackground(surface, for: .widget)
            }
        } else {
            if #available(iOS 16.0, *), (family == .accessoryCircular || family == .accessoryRectangular) {
                self
            } else {
                self.background(surface)
            }
        }
    }
}

private extension WidgetConfiguration {
    func compatibleContentMarginsDisabled() -> some WidgetConfiguration {
        if #available(iOS 17.0, *) {
            return self.contentMarginsDisabled()
        }
        return self
    }
}
