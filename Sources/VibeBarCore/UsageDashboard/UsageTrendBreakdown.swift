import Foundation

/// What a trend bar can be split by beyond the input/output flow.
public enum UsageTrendDimension: String, CaseIterable, Sendable, Hashable {
    case harness
    case model
    case project
}

/// The trend's bars split by model or project: one series per heavy key,
/// plus one remainder series for everything else in each bar.
///
/// Read on demand — only when the trend card asks for that split — because it
/// costs one ledger read per key (`UsageDashboardAggregator.trendBreakdown`).
/// The harness split needs no read: every `TrendPoint` already carries it.
public struct UsageTrendBreakdown: Sendable, Equatable {
    public struct Value: Sendable, Equatable {
        public var tokens: Int64
        public var costMicros: Int64
        public var requests: Int

        public init(tokens: Int64 = 0, costMicros: Int64 = 0, requests: Int = 0) {
            self.tokens = tokens
            self.costMicros = costMicros
            self.requests = requests
        }

        public static let zero = Value()

        public func amount(_ metric: UsageMetric) -> Double {
            switch metric {
            case .tokens: Double(tokens)
            case .cost: Double(costMicros)
            case .requests: Double(requests)
            }
        }
    }

    public struct Series: Sendable, Equatable, Identifiable {
        /// The raw model id or the folded project path; `nil` for the
        /// remainder.
        public var key: String?
        /// The model's canonical name or the project's directory name —
        /// identifiers, never translated. Empty for the remainder, whose
        /// label the App derives in the reader's language.
        public var title: String
        /// One value per trend point, in the trend's order.
        public var values: [Value]

        public var id: String { key ?? "\u{0}other" }
        public var isRemainder: Bool { key == nil }

        public init(key: String?, title: String, values: [Value]) {
            self.key = key
            self.title = title
            self.values = values
        }
    }

    /// What a breakdown was read from. A split is drawn over a snapshot's
    /// bars only while this matches the snapshot's own: the same bars, the
    /// same harness / model / project narrowing and the same ledger
    /// revision. Equal bar starts alone are not enough — a changed filter
    /// or new rows in the same window keep the starts and move the totals,
    /// and a stale split stacked over them would not add up to its bar.
    public struct Validity: Hashable, Sendable {
        public var starts: [Date]
        public var harnesses: [Harness]?
        public var model: String?
        public var project: String?
        public var ledgerRevision: UInt64?

        public init(starts: [Date], harnesses: [Harness]?, model: String?, project: String?, ledgerRevision: UInt64?) {
            self.starts = starts
            self.harnesses = harnesses
            self.model = model
            self.project = project
            self.ledgerRevision = ledgerRevision
        }

        public init(_ snapshot: UsageDashboardSnapshot) {
            self.init(
                starts: snapshot.trend.points.map(\.start),
                harnesses: snapshot.query.harnesses,
                model: snapshot.query.model,
                project: snapshot.query.project,
                ledgerRevision: snapshot.ledgerRevision
            )
        }
    }

    public var dimension: UsageTrendDimension
    public var metric: UsageMetric
    /// The trend's bar starts, ascending.
    public var starts: [Date]
    /// Heaviest first by `metric`; the remainder, when there is one, last.
    public var series: [Series]
    /// What this was read from; `nil` until the reader stamps it, and a
    /// breakdown without one is never current.
    public var validity: Validity?

    /// Whether this split was read from exactly what `current` describes:
    /// nothing to re-read.
    public func isCurrent(for current: Validity, dimension: UsageTrendDimension, metric: UsageMetric) -> Bool {
        self.dimension == dimension && self.metric == metric
            && starts == current.starts && validity == current
    }

    /// Whether this split may be drawn over `trend`'s bars: the same split
    /// of the same bars under the same harness / model / project narrowing,
    /// and every stacked bar adding up to its unsplit bar for `metric`.
    ///
    /// The ledger revision is deliberately not required: while a re-read
    /// after new rows is in flight, the previous split stays on screen as
    /// long as it still sums to the bars (rows outside the range moved the
    /// revision and nothing drawn). Once a bar's total moved, it does not
    /// add up and the unsplit bars stand in until the new split lands.
    public func isDrawable(
        over trend: UsageDashboardSnapshot.Trend,
        current: Validity,
        dimension: UsageTrendDimension,
        metric: UsageMetric
    ) -> Bool {
        guard self.dimension == dimension, self.metric == metric,
              starts == current.starts, starts == trend.points.map(\.start),
              let validity,
              validity.harnesses == current.harnesses,
              validity.model == current.model,
              validity.project == current.project
        else { return false }
        for (index, point) in trend.points.enumerated() {
            var stacked: Int64 = 0
            for series in self.series where series.values.indices.contains(index) {
                stacked += Self.amount(series.values[index], metric)
            }
            let bar: Int64
            switch metric {
            case .tokens: bar = point.totalTokens
            case .cost: bar = point.costMicros
            case .requests: bar = Int64(point.requests)
            }
            if stacked != bar { return false }
        }
        return true
    }

    /// Whether a page holding a split must read it again for `next`: the
    /// bars, the narrowing or the ledger revision moved (the year view's
    /// rule), or the trend's own amounts did.
    public static func needsReload(previous: UsageDashboardSnapshot, next: UsageDashboardSnapshot) -> Bool {
        Validity(previous) != Validity(next) || previous.trend != next.trend
    }

    private static func amount(_ value: Value, _ metric: UsageMetric) -> Int64 {
        switch metric {
        case .tokens: value.tokens
        case .cost: value.costMicros
        case .requests: Int64(value.requests)
        }
    }

    public init(dimension: UsageTrendDimension, metric: UsageMetric, starts: [Date], series: [Series]) {
        self.dimension = dimension
        self.metric = metric
        self.starts = starts
        self.series = series
    }
}

public enum UsageTrendBreakdownBuilder {
    /// Keys a breakdown draws at most; the rest fold into the remainder.
    public static let seriesLimit = 6

    /// One value per bar of `trend` from one key's ledger facts, with the
    /// query's harness filter applied — the same rows and buckets the trend
    /// itself sums: slots per hour for an hourly trend, the ledger's own day
    /// keys otherwise.
    public static func values(
        facts: UsageLedgerDashboardFacts,
        query: UsageDashboardQuery,
        trend: UsageDashboardSnapshot.Trend,
        calendar: Calendar = UsageDashboardCalendar.local
    ) -> [UsageTrendBreakdown.Value] {
        let starts = trend.points.map(\.start)
        var values = Array(repeating: UsageTrendBreakdown.Value.zero, count: starts.count)
        guard !starts.isEmpty else { return values }
        let interval = query.interval
        func add(_ date: Date, tokens: Int64, cost: Int64, requests: Int) {
            guard date >= interval.start, date < interval.end, let index = bucketIndex(date, starts: starts) else { return }
            values[index].tokens += tokens
            values[index].costMicros += cost
            values[index].requests += requests
        }
        switch trend.bucket {
        case .hour:
            for slot in facts.slots where query.includes(slot.harness) {
                add(Date(timeIntervalSince1970: TimeInterval(slot.start)),
                    tokens: slot.tokens.total, cost: slot.costMicros, requests: slot.requests)
            }
        case .day, .week:
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            var dates: [String: Date?] = [:]
            let first = calendar.startOfDay(for: interval.start)
            for row in facts.days where query.includes(row.harness) {
                let date: Date?
                if let cached = dates[row.day] {
                    date = cached
                } else {
                    date = formatter.date(from: row.day).map { calendar.startOfDay(for: $0) }
                    dates[row.day] = date
                }
                // A day is in the range when its midnight is: the interval
                // starts at a local midnight for every day-bucketed range.
                guard let date, date >= first, date < interval.end, let index = bucketIndex(date, starts: starts) else { continue }
                values[index].tokens += row.tokens.total
                values[index].costMicros += row.costMicros
                values[index].requests += row.requests
            }
        }
        return values
    }

    /// The last bar starting at or before `date`.
    static func bucketIndex(_ date: Date, starts: [Date]) -> Int? {
        guard let first = starts.first, date >= first else { return nil }
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= date { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The breakdown from per-key values. The remainder is each bar's own
    /// total less the keys drawn, never below zero, so the stacked bar is
    /// exactly the unsplit one. A remainder of zeros is left out.
    public static func build(
        trend: UsageDashboardSnapshot.Trend,
        dimension: UsageTrendDimension,
        metric: UsageMetric,
        keyed: [(key: String, title: String, values: [UsageTrendBreakdown.Value])]
    ) -> UsageTrendBreakdown {
        let starts = trend.points.map(\.start)
        typealias Ranked = (series: UsageTrendBreakdown.Series, total: Double)
        var ranked: [Ranked] = []
        for entry in keyed {
            var total = 0.0
            for value in entry.values { total += value.amount(metric) }
            guard total > 0 else { continue }
            ranked.append((UsageTrendBreakdown.Series(key: entry.key, title: entry.title, values: entry.values), total))
        }
        ranked.sort { lhs, rhs in
            lhs.total == rhs.total ? (lhs.series.key ?? "") < (rhs.series.key ?? "") : lhs.total > rhs.total
        }
        var series: [UsageTrendBreakdown.Series] = ranked.prefix(seriesLimit).map(\.series)
        var remainder: [UsageTrendBreakdown.Value] = []
        var hasRemainder = false
        for (index, point) in trend.points.enumerated() {
            var value = UsageTrendBreakdown.Value(
                tokens: point.totalTokens, costMicros: point.costMicros, requests: point.requests
            )
            for entry in series where entry.values.indices.contains(index) {
                value.tokens -= entry.values[index].tokens
                value.costMicros -= entry.values[index].costMicros
                value.requests -= entry.values[index].requests
            }
            value.tokens = max(0, value.tokens)
            value.costMicros = max(0, value.costMicros)
            value.requests = max(0, value.requests)
            if value.amount(metric) > 0 { hasRemainder = true }
            remainder.append(value)
        }
        if hasRemainder {
            series.append(UsageTrendBreakdown.Series(key: nil, title: "", values: remainder))
        }
        return UsageTrendBreakdown(dimension: dimension, metric: metric, starts: starts, series: series)
    }
}
