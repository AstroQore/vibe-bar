import Foundation

/// A year of local days as 53 Monday-first weeks: the Usage page's year view.
///
/// A cell is `nil` where this Mac holds no reading for the day — before the
/// first retained usage, before the request-level floor under a project
/// filter (daily rollups carry no project), and after today. A day inside
/// coverage with no usage is a real zero, not a missing cell. Nothing is
/// interpolated or estimated.
public struct UsageYearHeatmap: Sendable, Equatable {
    public static let weekCount = 53

    public struct Day: Sendable, Equatable {
        public var date: Date
        public var tokens: Int64
        public var costMicros: Int64
        public var requests: Int

        public init(date: Date, tokens: Int64 = 0, costMicros: Int64 = 0, requests: Int = 0) {
            self.date = date
            self.tokens = tokens
            self.costMicros = costMicros
            self.requests = requests
        }

        public func amount(_ metric: UsageMetric) -> Double {
            switch metric {
            case .tokens: Double(tokens)
            case .cost: Double(costMicros)
            case .requests: Double(requests)
            }
        }
    }

    /// The Monday of every column, ascending.
    public var weekStarts: [Date]
    /// `weekStarts.count × 7`, column by column: `week * 7 + weekday`, with
    /// weekday 0 Monday.
    public var cells: [Day?]
    /// The first day a cell can hold a reading; `nil` with no usage at all.
    public var coversFrom: Date?

    public init(weekStarts: [Date] = [], cells: [Day?] = [], coversFrom: Date? = nil) {
        self.weekStarts = weekStarts
        self.cells = cells
        self.coversFrom = coversFrom
    }

    public func cell(week: Int, weekday: Int) -> Day? {
        guard (0..<7).contains(weekday) else { return nil }
        let index = week * 7 + weekday
        return cells.indices.contains(index) ? cells[index] : nil
    }

    public func maximum(_ metric: UsageMetric) -> Double {
        cells.reduce(0) { max($0, $1?.amount(metric) ?? 0) }
    }

    public func total(_ metric: UsageMetric) -> Double {
        cells.reduce(0) { $0 + ($1?.amount(metric) ?? 0) }
    }

    /// Days with any request.
    public var activeDays: Int { cells.reduce(0) { $0 + (($1?.requests ?? 0) > 0 ? 1 : 0) } }

    public var isEmpty: Bool { coversFrom == nil || cells.allSatisfy { $0 == nil } }
}

public enum UsageYearHeatmapBuilder {
    /// From the Monday 52 weeks before this week's to `now`: 53 columns,
    /// the last one this week.
    public static func interval(now: Date, calendar: Calendar = UsageDashboardCalendar.local) -> DateInterval {
        let start = firstMonday(now: now, calendar: calendar)
        return DateInterval(start: start, end: max(now, start.addingTimeInterval(60)))
    }

    static func monday(of date: Date, calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: date)
        let weekday = calendar.component(.weekday, from: day)
        let offset = (weekday + 5) % 7
        return calendar.date(byAdding: .day, value: -offset, to: day) ?? day
    }

    static func firstMonday(now: Date, calendar: Calendar) -> Date {
        let thisWeek = monday(of: now, calendar: calendar)
        return calendar.date(byAdding: .day, value: -7 * (UsageYearHeatmap.weekCount - 1), to: thisWeek) ?? thisWeek
    }

    /// - Parameters:
    ///   - days: The ledger's day rows for the year interval (detail and,
    ///     without a project filter, rollups), every harness; `includes`
    ///     applies the harness filter.
    ///   - coverageStart: The first instant with a reading — the earliest
    ///     retained usage, or under a project filter the day after the
    ///     detail floor if that is later. `nil` leaves every cell empty.
    public static func build(
        days: [UsageLedgerDashboardFacts.DayRow],
        includes: (Harness) -> Bool,
        now: Date,
        coverageStart: Date?,
        calendar: Calendar = UsageDashboardCalendar.local
    ) -> UsageYearHeatmap {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"

        var totals: [String: (tokens: Int64, cost: Int64, requests: Int)] = [:]
        for row in days where includes(row.harness) {
            var entry = totals[row.day] ?? (0, 0, 0)
            entry.tokens += row.tokens.total
            entry.cost += row.costMicros
            entry.requests += row.requests
            totals[row.day] = entry
        }

        let first = firstMonday(now: now, calendar: calendar)
        let today = calendar.startOfDay(for: now)
        let coverage = coverageStart.map { calendar.startOfDay(for: $0) }
        var weekStarts: [Date] = []
        var cells: [UsageYearHeatmap.Day?] = []
        cells.reserveCapacity(UsageYearHeatmap.weekCount * 7)
        for week in 0..<UsageYearHeatmap.weekCount {
            guard let weekStart = calendar.date(byAdding: .day, value: week * 7, to: first) else { break }
            weekStarts.append(weekStart)
            for weekday in 0..<7 {
                guard let date = calendar.date(byAdding: .day, value: weekday, to: weekStart),
                      let coverage, date >= coverage, date <= today
                else {
                    cells.append(nil)
                    continue
                }
                let entry = totals[formatter.string(from: date)]
                cells.append(UsageYearHeatmap.Day(
                    date: date,
                    tokens: entry?.tokens ?? 0,
                    costMicros: entry?.cost ?? 0,
                    requests: entry?.requests ?? 0
                ))
            }
        }
        let coversFrom = coverage.map { max($0, first) }.flatMap { $0 <= today ? $0 : nil }
        return UsageYearHeatmap(weekStarts: weekStarts, cells: cells, coversFrom: coversFrom)
    }
}
