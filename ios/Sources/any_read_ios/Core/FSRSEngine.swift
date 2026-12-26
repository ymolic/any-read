import Foundation

/// Spaced-repetition memory state under FSRS-5.
public enum FSRSState: String, Codable, CaseIterable, Identifiable, Sendable {
    case new = "new"
    case learning = "learning"
    case review = "review"
    case relearning = "relearning"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .new: return "新词"
        case .learning: return "学习中"
        case .review: return "复习期"
        case .relearning: return "重记中"
        }
    }
}

/// Standard 4-grade active recall rating for FSRS-5.
public enum FSRSRating: Int, Codable, CaseIterable, Identifiable, Sendable {
    case again = 1
    case hard = 2
    case good = 3
    case easy = 4

    public var id: Int { rawValue }

    public var code: String {
        switch self {
        case .again: return "again"
        case .hard: return "hard"
        case .good: return "good"
        case .easy: return "easy"
        }
    }

    public var title: String {
        switch self {
        case .again: return "忘记"
        case .hard: return "模糊"
        case .good: return "记得"
        case .easy: return "秒懂"
        }
    }
}

/// Active-recall flashcard prompt mode:
/// - `recognition`: English headword + cloze sentence -> recall meaning (`看词回忆`)
/// - `clozeProduction`: Masked skeleton + Chinese meaning + cloze sentence -> produce English term (`语境默写`)
public enum ReviewRecallMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case recognition = "recognition"
    case clozeProduction = "clozeProduction"

    public var id: String { rawValue }

    public init(storedValue: String) {
        switch storedValue.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "clozeProduction", "cloze":
            self = .clozeProduction
        default:
            self = .recognition
        }
    }

    public var shortTitle: String {
        switch self {
        case .recognition: return "看词"
        case .clozeProduction: return "默写"
        }
    }

    public var displayName: String {
        switch self {
        case .recognition: return "看词回忆"
        case .clozeProduction: return "语境默写"
        }
    }
}

/// Snapshot of FSRS memory parameters produced by scheduling one rating.
public struct FSRSScheduleOutcome: Equatable, Sendable {
    public let state: FSRSState
    public let derivedStatus: VocabStatus
    public let stability: Double
    public let difficulty: Double
    public let reps: Int
    public let lapses: Int
    public let scheduledDays: Double
    public let dueAt: Int64
    public let lastReviewedAt: Int64
    public let intervalPreview: String
}

/// Pure Swift 6, zero-dependency FSRS-5 spaced-repetition scheduler.
/// Uses standard FSRS-5 19-parameter defaults with 90% target retention (`R(t=S) = 0.90`).
public enum FSRSEngine {
    /// Official open-spaced-repetition FSRS-5 default weights (19 parameters).
    public static let defaultWeights: [Double] = [
        0.40255, 1.18385, 3.17300, 15.69105,
        7.19490, 0.53450, 1.46040, 0.00460,
        1.54575, 0.11920, 1.01925, 1.93950,
        0.11000, 0.29605, 2.26980, 0.23150,
        2.98980, 0.51655, 0.66210,
    ]

    public static let requestRetention: Double = 0.90
    public static let maximumIntervalDays: Int = 36500
    public static let masteryStabilityThreshold: Double = 21.0

    private static let decay: Double = -0.5
    private static let factor: Double = 19.0 / 81.0
    private static let dayMS: Double = 86_400_000.0
    private static let minuteMS: Int64 = 60_000

    // MARK: - Retrievability & Status Derivation

    /// Computes instantaneous memory retrievability `R in [0, 1]` at `nowMs`.
    /// At `elapsedDays == stability`, `R == 0.90`.
    public static func retrievability(
        state: FSRSState,
        stability: Double,
        lastReviewedAt: Int64?,
        at nowMs: Int64 = currentEpochMS()
    ) -> Double {
        guard state != .new, stability > 0, let last = lastReviewedAt else {
            return 0.0
        }
        let elapsedDays = max(0.0, Double(nowMs - last) / dayMS)
        if elapsedDays <= 0 { return 1.0 }
        let r = pow(1.0 + factor * (elapsedDays / max(0.05, stability)), decay)
        return min(1.0, max(0.0, r))
    }

    public static func retrievability(of item: VocabItem, at nowMs: Int64 = currentEpochMS()) -> Double {
        retrievability(
            state: item.fsrsState,
            stability: item.stability,
            lastReviewedAt: item.lastReviewedAt,
            at: nowMs
        )
    }

    /// Derives backward-compatible 3-tier `VocabStatus` (`new / learning / mastered`) from FSRS state.
    public static func deriveVocabStatus(
        state: FSRSState,
        stability: Double,
        scheduledDays: Double
    ) -> VocabStatus {
        switch state {
        case .new:
            return .new
        case .learning, .relearning:
            return .learning
        case .review:
            if stability >= masteryStabilityThreshold || scheduledDays >= masteryStabilityThreshold {
                return .mastered
            }
            return .learning
        }
    }

    /// Initializes FSRS fields smoothly from legacy `VocabStatus` + `reviewCount` when migrating stored items.
    public static func migratedParameters(
        legacyStatus: VocabStatus,
        reviewCount: Int,
        createdAt: Int64,
        updatedAt: Int64
    ) -> (
        state: FSRSState,
        stability: Double,
        difficulty: Double,
        reps: Int,
        lapses: Int,
        scheduledDays: Double,
        dueAt: Int64,
        lastReviewedAt: Int64?
    ) {
        let anchorTime = updatedAt > 0 ? updatedAt : (createdAt > 0 ? createdAt : currentEpochMS())
        switch legacyStatus {
        case .new:
            if reviewCount <= 0 {
                let due = createdAt > 0 ? createdAt : anchorTime
                return (.new, 0.0, 0.0, 0, 0, 0.0, due, nil)
            }
            let stab = Double(max(1, min(7, reviewCount)))
            let due = anchorTime + Int64(stab * dayMS)
            return (.learning, stab, 6.2, reviewCount, 0, stab, due, anchorTime)

        case .learning:
            let reps = max(1, reviewCount)
            let stab = Double(max(1, min(14, reps * 2)))
            let state: FSRSState = reps >= 2 ? .review : .learning
            let due = anchorTime + Int64(stab * dayMS)
            return (state, stab, 5.6, reps, 0, stab, due, anchorTime)

        case .mastered:
            let reps = max(3, reviewCount)
            let stab = Double(max(28, min(180, reps * 8)))
            let due = anchorTime + Int64(stab * dayMS)
            return (.review, stab, 4.2, reps, 0, stab, due, anchorTime)
        }
    }

    // MARK: - Core FSRS-5 Scheduling

    /// Computes all 4 rating outcomes (`Again / Hard / Good / Easy`) for a card at `nowMs`,
    /// guaranteeing strictly monotonic intervals across `Again < Hard < Good < Easy`.
    public static func previewAllRatings(
        for item: VocabItem,
        at nowMs: Int64 = currentEpochMS()
    ) -> [FSRSRating: FSRSScheduleOutcome] {
        let w = defaultWeights
        let currentState = item.fsrsState
        let currentReps = max(0, item.reps)
        let currentLapses = max(0, item.lapses)
        let elapsedDays: Double = {
            guard let last = item.lastReviewedAt, last > 0 else { return 0.0 }
            return max(0.0, Double(nowMs - last) / dayMS)
        }()

        if currentState == .new || item.stability <= 0 || currentReps == 0 {
            let sAgain = initStability(.again, w: w)
            let sHard = initStability(.hard, w: w)
            let sGood = initStability(.good, w: w)
            let sEasy = initStability(.easy, w: w)

            let dAgain = initDifficulty(.again, w: w)
            let dHard = initDifficulty(.hard, w: w)
            let dGood = initDifficulty(.good, w: w)
            let dEasy = initDifficulty(.easy, w: w)

            let hardDays = max(1, nextIntervalDays(stability: sHard))
            let goodDays = max(hardDays + 1, nextIntervalDays(stability: sGood))
            let easyDays = max(goodDays + 2, nextIntervalDays(stability: sEasy))

            return [
                .again: makeSubDayOutcome(
                    state: .learning,
                    stability: sAgain,
                    difficulty: dAgain,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    minutes: 10,
                    nowMs: nowMs
                ),
                .hard: makeDayOutcome(
                    state: .learning,
                    stability: sHard,
                    difficulty: dHard,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: hardDays,
                    nowMs: nowMs
                ),
                .good: makeDayOutcome(
                    state: .review,
                    stability: sGood,
                    difficulty: dGood,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: goodDays,
                    nowMs: nowMs
                ),
                .easy: makeDayOutcome(
                    state: .review,
                    stability: sEasy,
                    difficulty: dEasy,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: easyDays,
                    nowMs: nowMs
                ),
            ]
        }

        let baseS = max(0.1, item.stability)
        let baseD = clampDifficulty(item.difficulty > 0 ? item.difficulty : initDifficulty(.good, w: w))
        let isSameStudyDayReview = (currentState == .review)
            && elapsedDays < 1.0
            && !hasCrossedStudyDayBoundary(lastReviewedAt: item.lastReviewedAt, nowMs: nowMs)
            && !(item.scheduledDays >= 1.0 && nowMs >= item.dueAt)

        // Short-term / same-study-day step (`learning`, `relearning`, or true intra-day ahead `.review`)
        if currentState == .learning || currentState == .relearning || isSameStudyDayReview {
            let sAgain = shortTermStability(s: baseS, rating: .again, w: w)
            let sHard = shortTermStability(s: baseS, rating: .hard, w: w)
            let sGood = shortTermStability(s: baseS, rating: .good, w: w)
            let sEasy = shortTermStability(s: baseS, rating: .easy, w: w)

            let dAgain = nextDifficulty(d: baseD, rating: .again, w: w)
            let dHard = nextDifficulty(d: baseD, rating: .hard, w: w)
            let dGood = nextDifficulty(d: baseD, rating: .good, w: w)
            let dEasy = nextDifficulty(d: baseD, rating: .easy, w: w)

            let againState: FSRSState = (currentState == .review || currentState == .relearning) ? .relearning : .learning
            let againLapses = (currentState == .review) ? (currentLapses + 1) : currentLapses
            let hardState: FSRSState = (currentState == .review) ? .review : ((currentState == .relearning) ? .relearning : .learning)

            let rawGoodDays = nextIntervalDays(stability: sGood)
            if sGood < 1.0 || (sHard < 1.0 && rawGoodDays == 1) {
                let goodDays = 1
                let easyDays = max(goodDays + (currentState == .review ? 1 : 2), nextIntervalDays(stability: sEasy))
                return [
                    .again: makeSubDayOutcome(
                        state: againState,
                        stability: sAgain,
                        difficulty: dAgain,
                        reps: currentReps + 1,
                        lapses: againLapses,
                        minutes: 10,
                        nowMs: nowMs
                    ),
                    .hard: makeSubDayOutcome(
                        state: hardState,
                        stability: sHard,
                        difficulty: dHard,
                        reps: currentReps + 1,
                        lapses: currentLapses,
                        minutes: 30,
                        nowMs: nowMs
                    ),
                    .good: makeDayOutcome(
                        state: .review,
                        stability: sGood,
                        difficulty: dGood,
                        reps: currentReps + 1,
                        lapses: currentLapses,
                        days: goodDays,
                        nowMs: nowMs
                    ),
                    .easy: makeDayOutcome(
                        state: .review,
                        stability: sEasy,
                        difficulty: dEasy,
                        reps: currentReps + 1,
                        lapses: currentLapses,
                        days: easyDays,
                        nowMs: nowMs
                    ),
                ]
            }

            let hardDays = max(1, nextIntervalDays(stability: sHard))
            let goodDays = max(hardDays + 1, rawGoodDays)
            let easyDays = max(goodDays + (currentState == .review ? 1 : 2), nextIntervalDays(stability: sEasy))

            return [
                .again: makeSubDayOutcome(
                    state: againState,
                    stability: sAgain,
                    difficulty: dAgain,
                    reps: currentReps + 1,
                    lapses: againLapses,
                    minutes: 10,
                    nowMs: nowMs
                ),
                .hard: makeDayOutcome(
                    state: hardState,
                    stability: sHard,
                    difficulty: dHard,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: hardDays,
                    nowMs: nowMs
                ),
                .good: makeDayOutcome(
                    state: .review,
                    stability: sGood,
                    difficulty: dGood,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: goodDays,
                    nowMs: nowMs
                ),
                .easy: makeDayOutcome(
                    state: .review,
                    stability: sEasy,
                    difficulty: dEasy,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: easyDays,
                    nowMs: nowMs
                ),
            ]
        }

        // Long-term review card update (`elapsedDays >= 1.0`)
        let r = retrievability(
            state: .review,
            stability: baseS,
            lastReviewedAt: item.lastReviewedAt,
            at: nowMs
        )

        let dAgain = nextDifficulty(d: baseD, rating: .again, w: w)
        let dHard = nextDifficulty(d: baseD, rating: .hard, w: w)
        let dGood = nextDifficulty(d: baseD, rating: .good, w: w)
        let dEasy = nextDifficulty(d: baseD, rating: .easy, w: w)

        let sForget = forgetStability(d: dAgain, s: baseS, r: r, w: w)
        let sHard = recallStability(d: dHard, s: baseS, r: r, rating: .hard, w: w)
        let sGood = recallStability(d: dGood, s: baseS, r: r, rating: .good, w: w)
        let sEasy = recallStability(d: dEasy, s: baseS, r: r, rating: .easy, w: w)

        let rawGoodDays = nextIntervalDays(stability: sGood)
        if sGood < 1.0 || (sHard < 1.0 && rawGoodDays == 1) {
            let goodDays = 1
            let easyDays = max(goodDays + 1, nextIntervalDays(stability: sEasy))
            return [
                .again: makeSubDayOutcome(
                    state: .relearning,
                    stability: sForget,
                    difficulty: dAgain,
                    reps: currentReps + 1,
                    lapses: currentLapses + 1,
                    minutes: 10,
                    nowMs: nowMs
                ),
                .hard: makeSubDayOutcome(
                    state: .review,
                    stability: sHard,
                    difficulty: dHard,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    minutes: 30,
                    nowMs: nowMs
                ),
                .good: makeDayOutcome(
                    state: .review,
                    stability: sGood,
                    difficulty: dGood,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: goodDays,
                    nowMs: nowMs
                ),
                .easy: makeDayOutcome(
                    state: .review,
                    stability: sEasy,
                    difficulty: dEasy,
                    reps: currentReps + 1,
                    lapses: currentLapses,
                    days: easyDays,
                    nowMs: nowMs
                ),
            ]
        }

        let hardDays = max(1, nextIntervalDays(stability: sHard))
        let goodDays = max(hardDays + 1, rawGoodDays)
        let easyDays = max(goodDays + 1, nextIntervalDays(stability: sEasy))

        return [
            .again: makeSubDayOutcome(
                state: .relearning,
                stability: sForget,
                difficulty: dAgain,
                reps: currentReps + 1,
                lapses: currentLapses + 1,
                minutes: 10,
                nowMs: nowMs
            ),
            .hard: makeDayOutcome(
                state: .review,
                stability: sHard,
                difficulty: dHard,
                reps: currentReps + 1,
                lapses: currentLapses,
                days: hardDays,
                nowMs: nowMs
            ),
            .good: makeDayOutcome(
                state: .review,
                stability: sGood,
                difficulty: dGood,
                reps: currentReps + 1,
                lapses: currentLapses,
                days: goodDays,
                nowMs: nowMs
            ),
            .easy: makeDayOutcome(
                state: .review,
                stability: sEasy,
                difficulty: dEasy,
                reps: currentReps + 1,
                lapses: currentLapses,
                days: easyDays,
                nowMs: nowMs
            ),
        ]
    }

    public static func schedule(
        item: VocabItem,
        rating: FSRSRating,
        at nowMs: Int64 = currentEpochMS()
    ) -> FSRSScheduleOutcome {
        let all = previewAllRatings(for: item, at: nowMs)
        return all[rating]!
    }

    /// Applies an `FSRSRating` directly onto a `VocabItem` copy and returns `(updatedItem, outcome)`.
    public static func apply(
        rating: FSRSRating,
        to item: VocabItem,
        at nowMs: Int64 = currentEpochMS()
    ) -> (VocabItem, FSRSScheduleOutcome) {
        let outcome = schedule(item: item, rating: rating, at: nowMs)
        var next = item
        next.fsrsState = outcome.state
        next.status = outcome.derivedStatus
        next.stability = outcome.stability
        next.difficulty = outcome.difficulty
        next.reps = outcome.reps
        next.lapses = outcome.lapses
        next.scheduledDays = outcome.scheduledDays
        next.dueAt = outcome.dueAt
        next.lastReviewedAt = outcome.lastReviewedAt
        next.reviewCount = max(next.reviewCount + 1, outcome.reps)
        next.updatedAt = nowMs
        return (next, outcome)
    }

    /// Builds today's prioritized review queue:
    /// 1. Overdue/due reviewed or learning cards ordered by lowest retrievability first (most urgent decay first);
    /// 2. Unseen `.new` cards ordered by cross-article encounter count descending, then most recently saved;
    /// 3. Optional fallback to lowest-retrievability cards when user explicitly launches ahead-of-schedule study.
    public static func buildReviewQueue(
        from items: [VocabItem],
        at nowMs: Int64 = currentEpochMS(),
        includeAheadFallback: Bool = true
    ) -> [VocabItem] {
        guard !items.isEmpty else { return [] }

        let dueActive = items.filter { $0.fsrsState != .new && $0.dueAt <= nowMs }
            .sorted { a, b in
                let ra = retrievability(of: a, at: nowMs)
                let rb = retrievability(of: b, at: nowMs)
                if abs(ra - rb) > 0.0001 { return ra < rb }
                if a.dueAt != b.dueAt { return a.dueAt < b.dueAt }
                return a.term.localizedCaseInsensitiveCompare(b.term) == .orderedAscending
            }

        let newCards = items.filter { $0.fsrsState == .new }
            .sorted { a, b in
                if a.encounters.count != b.encounters.count {
                    return a.encounters.count > b.encounters.count
                }
                if a.createdAt != b.createdAt {
                    return a.createdAt > b.createdAt
                }
                return a.term.localizedCaseInsensitiveCompare(b.term) == .orderedAscending
            }

        let primary = dueActive + newCards
        if !primary.isEmpty || !includeAheadFallback {
            return primary
        }

        return items.sorted { a, b in
            let ra = retrievability(of: a, at: nowMs)
            let rb = retrievability(of: b, at: nowMs)
            if abs(ra - rb) > 0.0001 { return ra < rb }
            return a.dueAt < b.dueAt
        }
    }

    /// Formats a scheduled interval into ultra-concise Chinese monospace preview (`10分`, `1天`, `4天`, `2.3月`, `1.2年`).
    public static func formatInterval(days: Double) -> String {
        if days < 1.0 {
            let mins = max(1, Int((days * 1440.0).rounded()))
            if mins < 60 {
                return "\(mins)分"
            }
            let hours = max(1, Int((Double(mins) / 60.0).rounded()))
            return "\(hours)时"
        }
        let roundedDays = max(1, Int(days.rounded()))
        if roundedDays < 60 {
            return "\(roundedDays)天"
        }
        if roundedDays < 365 {
            let months = Double(roundedDays) / 30.0
            return String(format: "%.1f月", months).replacingOccurrences(of: ".0月", with: "月")
        }
        let years = Double(roundedDays) / 365.0
        return String(format: "%.1f年", years).replacingOccurrences(of: ".0年", with: "年")
    }

    private final class LockedStreakDateFormatter: @unchecked Sendable {
        let lock = NSLock()
        let formatter: DateFormatter = {
            let fmt = DateFormatter()
            fmt.calendar = Calendar(identifier: .gregorian)
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd"
            return fmt
        }()
    }
    private static let sharedStreakFormatter = LockedStreakDateFormatter()

    /// Computes consecutive daily check-in streak ending on today or yesterday (`YYYY-MM-DD`).
    public static func computeStreakDays(checkInDates: [String], today: String) -> Int {
        let unique = Set(checkInDates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !unique.isEmpty else { return 0 }

        sharedStreakFormatter.lock.lock()
        defer { sharedStreakFormatter.lock.unlock() }
        let fmt = sharedStreakFormatter.formatter
        fmt.timeZone = TimeZone.current

        guard let todayDate = fmt.date(from: today) else { return 0 }
        let cal = fmt.calendar!
        let yesterdayDate = cal.date(byAdding: .day, value: -1, to: todayDate) ?? todayDate
        let yesterdayStr = fmt.string(from: yesterdayDate)

        var cursor: Date
        if unique.contains(today) {
            cursor = todayDate
        } else if unique.contains(yesterdayStr) {
            cursor = yesterdayDate
        } else {
            return 0
        }

        var streak = 0
        while unique.contains(fmt.string(from: cursor)) {
            streak += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = prev
        }
        return streak
    }

    public static func currentEpochMS() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    /// Generates a deterministic active-recall skeleton hint preserving word/hyphen structure and initial letters:
    /// e.g. `"boil down to"` -> `"b___ d___ t_"`, `"slight"` -> `"s_____"`, `"high-agency"` -> `"h___-a_____"`.
    public static func maskedHeadwordHint(for term: String) -> String {
        let collapsed = term
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard !collapsed.isEmpty else { return "____" }

        let words = collapsed.split(separator: " ", omittingEmptySubsequences: true)
        return words.map { wordSub -> String in
            let hyphenParts = wordSub.split(separator: "-", omittingEmptySubsequences: false)
            return hyphenParts.map { part -> String in
                var out = ""
                var revealedFirst = false
                var underscoreCount = 0
                for ch in part {
                    if ch.isLetter || ch.isNumber {
                        if !revealedFirst {
                            out.append(ch)
                            revealedFirst = true
                        } else if underscoreCount < 12 {
                            out.append("_")
                            underscoreCount += 1
                        }
                    } else {
                        out.append(ch)
                    }
                }
                return out
            }.joined(separator: "-")
        }.joined(separator: " ")
    }

    // MARK: - Internal FSRS-5 Math Primitives

    private static func initStability(_ rating: FSRSRating, w: [Double]) -> Double {
        max(0.1, w[rating.rawValue - 1])
    }

    private static func initDifficulty(_ rating: FSRSRating, w: [Double]) -> Double {
        let d = w[4] - exp(w[5] * Double(rating.rawValue - 1)) + 1.0
        return clampDifficulty(d)
    }

    private static func nextDifficulty(d: Double, rating: FSRSRating, w: [Double]) -> Double {
        let deltaD = -w[6] * Double(rating.rawValue - 3)
        let damped = d + deltaD * (10.0 - d) / 9.0
        let d0Easy = initDifficulty(.easy, w: w)
        let reverted = w[7] * d0Easy + (1.0 - w[7]) * damped
        return clampDifficulty(reverted)
    }

    private static func shortTermStability(s: Double, rating: FSRSRating, w: [Double]) -> Double {
        let next = s * exp(w[17] * (Double(rating.rawValue - 3) + w[18]))
        return clampStability(next)
    }

    private static func recallStability(d: Double, s: Double, r: Double, rating: FSRSRating, w: [Double]) -> Double {
        let hardPenalty = (rating == .hard) ? w[15] : 1.0
        let easyBonus = (rating == .easy) ? w[16] : 1.0
        let inc = exp(w[8])
            * (11.0 - d)
            * pow(max(0.1, s), -w[9])
            * (exp(w[10] * (1.0 - r)) - 1.0)
            * hardPenalty
            * easyBonus
        return clampStability(s * (1.0 + max(0.0, inc)))
    }

    private static func forgetStability(d: Double, s: Double, r: Double, w: [Double]) -> Double {
        let sf = w[11]
            * pow(max(1.0, d), -w[12])
            * (pow(s + 1.0, w[13]) - 1.0)
            * exp(w[14] * (1.0 - r))
        return clampStability(min(s, sf))
    }

    private static func nextIntervalDays(stability: Double) -> Int {
        let raw = (stability / factor) * (pow(requestRetention, 1.0 / decay) - 1.0)
        return max(1, min(maximumIntervalDays, Int(raw.rounded())))
    }

    private static func clampDifficulty(_ d: Double) -> Double {
        guard d.isFinite else { return 5.0 }
        return min(10.0, max(1.0, (d * 10000.0).rounded() / 10000.0))
    }

    private static func clampStability(_ s: Double) -> Double {
        guard s.isFinite else { return 0.1 }
        return min(Double(maximumIntervalDays), max(0.1, (s * 10000.0).rounded() / 10000.0))
    }

    private static func makeSubDayOutcome(
        state: FSRSState,
        stability: Double,
        difficulty: Double,
        reps: Int,
        lapses: Int,
        minutes: Int64,
        nowMs: Int64
    ) -> FSRSScheduleOutcome {
        let schedDays = Double(minutes) / 1440.0
        let derived = deriveVocabStatus(state: state, stability: stability, scheduledDays: schedDays)
        return FSRSScheduleOutcome(
            state: state,
            derivedStatus: derived,
            stability: stability,
            difficulty: difficulty,
            reps: reps,
            lapses: lapses,
            scheduledDays: schedDays,
            dueAt: nowMs + minutes * minuteMS,
            lastReviewedAt: nowMs,
            intervalPreview: formatInterval(days: schedDays)
        )
    }

    /// Returns `true` when `nowMs` falls in a strictly later `04:00 AM` local calendar study day than `lastReviewedAt`.
    public static func hasCrossedStudyDayBoundary(lastReviewedAt: Int64?, nowMs: Int64) -> Bool {
        guard let prevMs = lastReviewedAt, nowMs > prevMs else { return false }
        let cal = Calendar.current
        let fourHoursSec: TimeInterval = 4 * 3600
        let shiftedPrev = Date(timeIntervalSince1970: Double(prevMs) / 1000.0 - fourHoursSec)
        let shiftedNow = Date(timeIntervalSince1970: Double(nowMs) / 1000.0 - fourHoursSec)
        return !cal.isDate(shiftedPrev, inSameDayAs: shiftedNow)
    }

    /// Aligns multi-day `dueAt` (`days >= 1`) to the local calendar study-day boundary (`04:00 AM` `Calendar.current`,
    /// `days` calendar days ahead) so late-night reviews (`23:30`) become due next morning (`04:00 AM`) while post-midnight
    /// reviews (`00:00–03:59 AM`) schedule cleanly for the following morning (`24–28h` later, zero 2.5h premature due or 02:00 cliff).
    public static func alignedStudyDayDueAt(days: Int, from nowMs: Int64) -> Int64 {
        let clampedDays = max(1, min(maximumIntervalDays, days))
        let cal = Calendar.current
        let nowDate = Date(timeIntervalSince1970: Double(nowMs) / 1000.0)
        if let todayFourAM = cal.date(bySettingHour: 4, minute: 0, second: 0, of: nowDate),
           let targetDate = cal.date(byAdding: .day, value: clampedDays, to: todayFourAM) {
            let candidateMs = Int64((targetDate.timeIntervalSince1970 * 1000.0).rounded())
            let minSafeMs = nowMs + Int64(clampedDays) * 60 * minuteMS
            return max(candidateMs, minSafeMs)
        }
        return nowMs + Int64(clampedDays) * Int64(dayMS)
    }

    private static func makeDayOutcome(
        state: FSRSState,
        stability: Double,
        difficulty: Double,
        reps: Int,
        lapses: Int,
        days: Int,
        nowMs: Int64
    ) -> FSRSScheduleOutcome {
        let clampedDays = max(1, min(maximumIntervalDays, days))
        let schedDays = Double(clampedDays)
        let derived = deriveVocabStatus(state: state, stability: stability, scheduledDays: schedDays)
        let alignedDueAt = alignedStudyDayDueAt(days: clampedDays, from: nowMs)
        return FSRSScheduleOutcome(
            state: state,
            derivedStatus: derived,
            stability: stability,
            difficulty: difficulty,
            reps: reps,
            lapses: lapses,
            scheduledDays: schedDays,
            dueAt: alignedDueAt,
            lastReviewedAt: nowMs,
            intervalPreview: formatInterval(days: schedDays)
        )
    }
}
