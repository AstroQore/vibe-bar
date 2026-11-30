import Foundation

// MARK: - Raw payload

/// What `GET /backend-api/wham/usage/daily-token-usage-breakdown` answered,
/// kept as the service sent it (minus anything unrecognised): one entry per
/// calendar day. This is the data behind chatgpt.com's Usage › Analytics page.
///
/// `percent` is relative to the busiest day of the requested range — that
/// day's totals are exactly 100 (verified in a signed-in browser, 2026-11) —
/// not a share of any quota window. The scale therefore belongs to one
/// response: every consumer reads the values as relative weights within a
/// period of a single response — shares of what was used — never as points
/// of a window, and never against the numbers of another response.
public struct CodexUsageBreakdownPayload: Codable, Hashable, Sendable {
    public struct Attribution: Codable, Hashable, Sendable {
        public var threadSource: String
        public var turnTrigger: String
        public var model: String
        public var surface: String
        public var value: Double

        public init(threadSource: String, turnTrigger: String, model: String, surface: String, value: Double) {
            self.threadSource = threadSource
            self.turnTrigger = turnTrigger
            self.model = model
            self.surface = surface
            self.value = value
        }
    }

    public struct ModelUsage: Codable, Hashable, Sendable {
        public var model: String
        /// `standard` or `fast` as seen; any other value is kept verbatim.
        public var speed: String
        public var credits: Double

        public init(model: String, speed: String, credits: Double) {
            self.model = model
            self.speed = speed
            self.credits = credits
        }
    }

    public struct Day: Codable, Hashable, Sendable {
        /// `YYYY-MM-DD`, exactly as the service wrote it.
        public var date: String
        public var attribution: [Attribution]
        /// `product_surface_usage_values`, zero entries dropped.
        public var surfaceValues: [String: Double]
        public var models: [ModelUsage]

        public init(date: String, attribution: [Attribution], surfaceValues: [String: Double], models: [ModelUsage]) {
            self.date = date
            self.attribution = attribution
            self.surfaceValues = surfaceValues
            self.models = models
        }
    }

    /// The response's `units` (only `percent` has been seen). Never assumed.
    public var units: String?
    public var groupBy: String?
    /// The range that was asked for, `YYYY-MM-DD`, inclusive.
    public var startDate: String
    public var endDate: String
    public var days: [Day]

    public init(units: String?, groupBy: String?, startDate: String, endDate: String, days: [Day]) {
        self.units = units
        self.groupBy = groupBy
        self.startDate = startDate
        self.endDate = endDate
        self.days = days
    }
}

/// Defensive parser: unknown keys and enum values never fail it, a malformed
/// row is skipped on its own, and only a body that is not the expected
/// object-with-a-`data`-array is an error.
public enum CodexUsageBreakdownParser {
    static let maxDays = 400
    static let maxRowsPerDay = 5_000

    public static func parse(data: Data, startDate: String, endDate: String) throws -> CodexUsageBreakdownPayload {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw QuotaError.parseFailure("usage breakdown: root is not an object")
        }
        guard let entries = root["data"] as? [Any] else {
            throw QuotaError.parseFailure("usage breakdown: missing data")
        }
        var days: [CodexUsageBreakdownPayload.Day] = []
        var seen: Set<String> = []
        for case let entry as [String: Any] in entries.prefix(maxDays) {
            guard let date = entry["date"] as? String, isDay(date), seen.insert(date).inserted else { continue }
            let attribution = ((entry["attribution"] as? [Any]) ?? []).prefix(maxRowsPerDay).compactMap { raw -> CodexUsageBreakdownPayload.Attribution? in
                guard let row = raw as? [String: Any], let value = number(row["value"]), value > 0 else { return nil }
                return .init(
                    threadSource: token(row["thread_source"]),
                    turnTrigger: token(row["turn_trigger"]),
                    model: token(row["model"]),
                    surface: token(row["surface"]),
                    value: value
                )
            }
            var surfaces: [String: Double] = [:]
            for (key, raw) in (entry["product_surface_usage_values"] as? [String: Any]) ?? [:] {
                guard let value = number(raw), value > 0 else { continue }
                surfaces[token(key), default: 0] += value
            }
            let models = ((entry["models"] as? [Any]) ?? []).prefix(maxRowsPerDay).compactMap { raw -> CodexUsageBreakdownPayload.ModelUsage? in
                guard let row = raw as? [String: Any], let credits = number(row["credits"]), credits > 0 else { return nil }
                return .init(model: token(row["model"]), speed: token(row["speed"], fallback: "standard"), credits: credits)
            }
            days.append(.init(date: date, attribution: attribution, surfaceValues: surfaces, models: models))
        }
        return CodexUsageBreakdownPayload(
            units: (root["units"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(32)) },
            groupBy: (root["group_by"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(32)) },
            startDate: startDate,
            endDate: endDate,
            days: days.sorted { $0.date < $1.date }
        )
    }

    static func isDay(_ value: String) -> Bool {
        value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    /// A provider enum value: lower-cased, trimmed, capped, never empty.
    static func token(_ any: Any?, fallback: String = "unknown") -> String {
        guard let raw = any as? String else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(96))
    }

    static func number(_ any: Any?) -> Double? {
        let value: Double?
        switch any {
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): value = n.doubleValue
        case let s as String: value = Double(s)
        default: value = nil
        }
        guard let value, value.isFinite else { return nil }
        return value
    }
}

// MARK: - Grouping

/// How the service's raw keys fold into the rows Vibe Bar shows.
///
/// Feature rows follow the legend chatgpt.com draws on the same data (Chats,
/// GitHub code review, Unknown, Computer history, Subagents, Automations).
/// The smaller background sources it does not name — titles, descriptions,
/// suggestions, memory and review jobs — and any value not seen yet go to
/// Other, which is always shown, never dropped. Surface rows are the
/// product surfaces the service names, IDEs and ChatGPT Work folded into
/// one row each. Labels are the provider's product vocabulary, like the
/// labels Claude and Grok report for their own splits.
public enum CodexUsageGrouping {
    public static let other = "Other"
    public static let unknown = "Unknown"

    static let featureLabels: [String: String] = [
        "user": "Chats",
        "subagent": "Subagents",
        "automation": "Automations",
        "computer_history": "Computer history",
        "codex_web_code_review": "GitHub code review",
        "unknown": unknown
    ]

    static let surfaceLabels: [String: String] = [
        "desktop_app": "Desktop app",
        "cli": "CLI",
        "exec": "Exec",
        "vscode": "IDE extensions",
        "jetbrains": "IDE extensions",
        "web": "Web",
        "mobile": "Mobile",
        "work_web": "ChatGPT Work",
        "work_desktop": "ChatGPT Work",
        "work_mobile": "ChatGPT Work",
        "github_code_review": "GitHub code review",
        "github": "Integrations",
        "slack": "Integrations",
        "linear": "Integrations",
        "sdk": "SDK",
        "agent_identity": other,
        "unknown": unknown
    ]

    public static func feature(threadSource: String) -> String {
        featureLabels[threadSource.lowercased()] ?? other
    }

    public static func surface(_ raw: String) -> String {
        surfaceLabels[raw.lowercased()] ?? other
    }

    /// `gpt-5.5` or `gpt-5.5 · fast`: the canonical model id, with the speed
    /// the service reported when it is not the standard one.
    public static func model(_ raw: String, speed: String) -> String {
        let name = UsageModelNaming.canonicalDisplayName(raw)
        let speed = speed.lowercased()
        return speed == "standard" || speed.isEmpty ? name : "\(name) · \(speed)"
    }
}

// MARK: - Summary carried on the quota

/// An account's usage split, summarised from the daily analytics for the
/// periods Vibe Bar shows. Rides on `AccountQuota.usageBreakdown`, so the
/// quota cache, the Overview, the provider page and MCP all read one value.
public struct QuotaUsageBreakdown: Codable, Hashable, Sendable {
    public struct Row: Codable, Hashable, Sendable {
        public var label: String
        /// The summed service value, in the period's `units` (models: credits).
        public var value: Double
        /// Its part of the dimension's total, 0…1.
        public var fraction: Double
        /// The raw service keys folded into this row.
        public var members: [String]

        public init(label: String, value: Double, fraction: Double, members: [String]) {
            self.label = label
            self.value = value
            self.fraction = fraction
            self.members = members
        }
    }

    public enum PeriodKind: String, Codable, Hashable, Sendable {
        /// The days from the weekly window's first calendar day to today.
        case currentWindow
        /// The trailing calendar days ending today.
        case lastDays
    }

    public struct Period: Codable, Hashable, Sendable {
        public var kind: PeriodKind
        /// The quota bucket a `currentWindow` period was cut for.
        public var bucketId: String?
        /// When that window began (`resetAt − window`); its calendar day is
        /// `firstDay`, which therefore also holds whatever came before it.
        public var windowStart: Date?
        /// Inclusive `YYYY-MM-DD` bounds, UTC calendar days.
        public var firstDay: String
        public var lastDay: String
        public var dayCount: Int
        /// Sum of the service's values over the period, in `units`.
        public var total: Double
        public var features: [Row]
        public var surfaces: [Row]
        public var models: [Row]
        /// What model `value`s count: `credits` from the service's model
        /// list, or the response's units when only attribution rows exist.
        public var modelUnits: String?

        public var isEmpty: Bool { total <= 0 && models.isEmpty }
    }

    public var units: String?
    /// When the daily data was read from the service.
    public var fetchedAt: Date
    /// A kept copy: the last read failed, or it is old.
    public var isStale: Bool
    public var currentWindow: Period?
    public var last7Days: Period?
    public var last30Days: Period?

    public init(
        units: String?,
        fetchedAt: Date,
        isStale: Bool,
        currentWindow: Period?,
        last7Days: Period?,
        last30Days: Period?
    ) {
        self.units = units
        self.fetchedAt = fetchedAt
        self.isStale = isStale
        self.currentWindow = currentWindow
        self.last7Days = last7Days
        self.last30Days = last30Days
    }

    /// At most `limit` rows: the heaviest `limit − 1` named rows, and every
    /// other row (Other included) folded into one Other row, so a table never
    /// outgrows the share palette. Nothing is dropped.
    public static func folded(_ rows: [Row], limit: Int) -> [Row] {
        guard limit > 1, rows.count > limit else { return rows }
        let named = rows.filter { $0.label != CodexUsageGrouping.other }
        let kept = Array(named.prefix(limit - 1))
        let keptLabels = Set(kept.map(\.label))
        let rest = rows.filter { !keptLabels.contains($0.label) }
        guard !rest.isEmpty else { return kept }
        let other = Row(
            label: CodexUsageGrouping.other,
            value: rest.reduce(0) { $0 + $1.value },
            fraction: rest.reduce(0) { $0 + $1.fraction },
            members: rest.flatMap(\.members).sorted()
        )
        return kept + [other]
    }

    /// The period a surface should draw: the current window when there is
    /// one with data, otherwise the last seven days.
    public var displayPeriod: Period? {
        if let currentWindow, !currentWindow.isEmpty { return currentWindow }
        if let last7Days, !last7Days.isEmpty { return last7Days }
        return nil
    }
}

/// Turns the daily payload into `QuotaUsageBreakdown` and the bucket shares.
///
/// Days are UTC calendar days: the request carries no time zone, so the
/// service's day boundary is taken to be UTC. A window's period is every day
/// from the day its window began through today — day-granular, so the first
/// day may include the end of the previous window and today is partial.
public enum CodexUsageBreakdownSummarizer {
    public static let weeklyBucketID = "weekly"

    public static func summarize(
        payload: CodexUsageBreakdownPayload,
        weekly: QuotaBucket?,
        fetchedAt: Date,
        isStale: Bool,
        now: Date
    ) -> QuotaUsageBreakdown {
        let today = utcDay(now)
        let window = weekly.flatMap { windowStart(of: $0, now: now) }.map { start -> QuotaUsageBreakdown.Period in
            period(payload: payload, kind: .currentWindow, firstDay: utcDay(start), lastDay: today,
                   bucketId: weeklyBucketID, windowStart: start)
        }
        // A copy whose range ends before today (UTC) lacks today's row.
        let outdated = CodexUsageBreakdownParser.isDay(payload.endDate) && payload.endDate < today
        return QuotaUsageBreakdown(
            units: payload.units,
            fetchedAt: fetchedAt,
            isStale: isStale || outdated,
            currentWindow: window,
            last7Days: period(payload: payload, kind: .lastDays, firstDay: utcDay(now.addingTimeInterval(-6 * 86_400)), lastDay: today),
            last30Days: period(payload: payload, kind: .lastDays, firstDay: utcDay(now.addingTimeInterval(-29 * 86_400)), lastDay: today)
        )
    }

    /// The surface split as shares of the weekly bucket's used percent, for
    /// the legend and bar segments. Nil unless the bucket is the weekly one,
    /// its window is known and the window's days carry data.
    public static func shares(for breakdown: QuotaUsageBreakdown, bucket: QuotaBucket) -> [QuotaBucketShare]? {
        guard bucket.id == weeklyBucketID, bucket.hasPercentage, bucket.usedPercent > 0,
              let window = breakdown.currentWindow, window.total > 0, !window.surfaces.isEmpty
        else { return nil }
        let shares = window.surfaces.map {
            QuotaBucketShare(label: $0.label, usedPercent: $0.fraction * bucket.usedPercent)
        }
        return shares.isEmpty ? nil : shares
    }

    /// Attach the breakdown to its quota: summary on the account, surface
    /// shares on the weekly bucket.
    public static func apply(_ breakdown: QuotaUsageBreakdown, to buckets: [QuotaBucket]) -> [QuotaBucket] {
        buckets.map { bucket in
            guard let shares = shares(for: breakdown, bucket: bucket) else { return bucket }
            var copy = bucket
            copy.shares = shares
            return copy
        }
    }

    /// `resetAt − window` for a running window; nil when the window has not
    /// started, has no length, or has already rolled over.
    static func windowStart(of bucket: QuotaBucket, now: Date) -> Date? {
        guard !bucket.notStarted, let resetAt = bucket.resetAt, let seconds = bucket.rawWindowSeconds,
              seconds > 0, resetAt > now
        else { return nil }
        let start = resetAt.addingTimeInterval(-TimeInterval(seconds))
        return start <= now ? start : nil
    }

    static func period(
        payload: CodexUsageBreakdownPayload,
        kind: QuotaUsageBreakdown.PeriodKind,
        firstDay: String,
        lastDay: String,
        bucketId: String? = nil,
        windowStart: Date? = nil
    ) -> QuotaUsageBreakdown.Period {
        let days = payload.days.filter { $0.date >= firstDay && $0.date <= lastDay }

        var features = Accumulator()
        var surfaces = Accumulator()
        var creditModels = Accumulator()
        var attributedModels = Accumulator()
        var everyUsedDayListsCredits = true
        for day in days {
            for row in day.attribution {
                features.add(CodexUsageGrouping.feature(threadSource: row.threadSource), row.threadSource, row.value)
                attributedModels.add(UsageModelNaming.canonicalDisplayName(row.model), row.model, row.value)
            }
            // The fallback is per day: a day that carries the service's own
            // surface totals uses them, a day that does not uses its
            // attribution rows — so no day drops out of the split. Both are
            // in the response's one unit (percent of its busiest day), so
            // adding them is sound.
            if day.surfaceValues.values.contains(where: { $0 > 0 }) {
                for (surface, value) in day.surfaceValues {
                    surfaces.add(CodexUsageGrouping.surface(surface), surface, value)
                }
            } else {
                for row in day.attribution {
                    surfaces.add(CodexUsageGrouping.surface(row.surface), row.surface, row.value)
                }
            }
            for model in day.models {
                creditModels.add(CodexUsageGrouping.model(model.model, speed: model.speed),
                                 "\(model.model)/\(model.speed)", model.credits)
            }
            let hasUsage = !day.attribution.isEmpty || !day.models.isEmpty
                || day.surfaceValues.values.contains(where: { $0 > 0 })
            if hasUsage, day.models.isEmpty { everyUsedDayListsCredits = false }
        }
        // Models are not like surfaces: credits and attribution values are
        // different units and are never added together. A period uses credits
        // only when every day with usage lists them; otherwise every day's
        // attribution model values, the one unit all days have.
        let useCredits = everyUsedDayListsCredits && creditModels.total > 0
        let modelRows = useCredits ? creditModels : attributedModels
        return QuotaUsageBreakdown.Period(
            kind: kind,
            bucketId: bucketId,
            windowStart: windowStart,
            firstDay: firstDay,
            lastDay: lastDay,
            dayCount: dayCount(from: firstDay, to: lastDay),
            total: features.total > 0 ? features.total : surfaces.total,
            features: features.rows(),
            surfaces: surfaces.rows(),
            models: modelRows.rows(),
            modelUnits: modelRows.total <= 0 ? nil : (useCredits ? "credits" : payload.units)
        )
    }

    private struct Accumulator {
        var order: [String] = []
        var values: [String: Double] = [:]
        var members: [String: [String]] = [:]
        var total: Double { values.values.reduce(0, +) }

        mutating func add(_ label: String, _ member: String, _ value: Double) {
            guard value > 0, value.isFinite else { return }
            if values[label] == nil { order.append(label) }
            values[label, default: 0] += value
            if !(members[label] ?? []).contains(member) { members[label, default: []].append(member) }
        }

        /// Heaviest first; Other and Unknown after every named row of the
        /// same weight, then first-seen order.
        func rows() -> [QuotaUsageBreakdown.Row] {
            let sum = total
            guard sum > 0 else { return [] }
            func catchAll(_ label: String) -> Bool {
                label == CodexUsageGrouping.other || label == CodexUsageGrouping.unknown
            }
            return order.enumerated().sorted { lhs, rhs in
                let (l, r) = (values[lhs.element] ?? 0, values[rhs.element] ?? 0)
                if l != r { return l > r }
                if catchAll(lhs.element) != catchAll(rhs.element) { return !catchAll(lhs.element) }
                return lhs.offset < rhs.offset
            }.map { entry in
                let value = values[entry.element] ?? 0
                return .init(label: entry.element, value: value, fraction: value / sum,
                             members: (members[entry.element] ?? []).sorted())
            }
        }
    }

    // MARK: Calendar days

    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// `YYYY-MM-DD` of the UTC calendar day `date` falls on.
    public static func utcDay(_ date: Date) -> String {
        let parts = utcCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Noon UTC of a `YYYY-MM-DD` day: the instant that is the same calendar
    /// day in every time zone, so formatting it locally never shifts the day.
    public static func noonUTC(of day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return utcCalendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    /// "Nov 24 – Nov 30" in the app's language, the days as the service
    /// counted them: formatted in UTC, so no local zone moves a bound.
    public static func displayRange(firstDay: String, lastDay: String) -> String {
        let formatter = AppLocale.dateFormatter(template: "MMMd", timeZone: utcCalendar.timeZone)
        guard let first = noonUTC(of: firstDay) else { return firstDay }
        guard firstDay != lastDay, let last = noonUTC(of: lastDay) else { return formatter.string(from: first) }
        return "\(formatter.string(from: first)) – \(formatter.string(from: last))"
    }

    static func dayCount(from first: String, to last: String) -> Int {
        guard let start = noonUTC(of: first), let end = noonUTC(of: last), end >= start else { return 0 }
        return Int((end.timeIntervalSince(start) / 86_400).rounded()) + 1
    }
}
