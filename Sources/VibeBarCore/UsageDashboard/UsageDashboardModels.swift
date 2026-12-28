import Foundation

// MARK: - Calendar

/// The calendar every Usage page day is cut with: the usage ledger's own —
/// Gregorian, `en_US_POSIX`, the machine's time zone — which is also
/// `CostAggregator`'s, so "today", "7 days" and "30 days" start at the same
/// local midnight here, in the popover's cost cards and in the ledger's
/// `day` column. `Calendar.current` is not used: a Mac set to another
/// calendar would cut a different day and spell a different year.
public enum UsageDashboardCalendar {
    public static var local: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = .current
        return calendar
    }
}

// MARK: - Query

/// The ranges the Usage page offers. Every multi-day preset is aligned to
/// local calendar days, matching `CostSnapshot.last7Days*` everywhere else in
/// Vibe Bar; `last24Hours` is the current local hour and the 23 before it;
/// `all` starts at the first retained fact; `custom` covers the whole local
/// days a `UsageCustomRange` names.
public enum UsageDashboardRange: String, CaseIterable, Sendable, Hashable, Codable {
    case today
    case last24Hours
    case week
    case month
    case quarter
    case all
    case custom

    public var calendarDays: Int? {
        switch self {
        case .today: 1
        case .week: 7
        case .month: 30
        case .quarter: 90
        case .last24Hours, .all, .custom: nil
        }
    }

    /// The presets a range switch can warm ahead of time: everything with a
    /// window that follows the clock alone.
    public static var presets: [UsageDashboardRange] { allCases.filter { $0 != .custom } }

    /// The window this preset covers at `now`. `earliest` is only read by
    /// `all`; without one the window collapses to today. `custom` reads
    /// `custom` and falls back to today without one.
    public func interval(
        now: Date,
        earliest: Date?,
        custom: UsageCustomRange? = nil,
        calendar: Calendar = UsageDashboardCalendar.local
    ) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        let start: Date
        switch self {
        case .last24Hours:
            // Aligned to the hour so the window's start moves once an hour,
            // not every second: the request log and the caches key on it.
            let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            start = calendar.date(byAdding: .hour, value: -23, to: hour) ?? hour.addingTimeInterval(-23 * 3_600)
        case .custom:
            if let custom { return custom.interval(now: now, calendar: calendar) }
            start = today
        case .all:
            start = min(earliest.map { calendar.startOfDay(for: $0) } ?? today, today)
        case .today, .week, .month, .quarter:
            let days = calendarDays ?? 1
            start = calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
        }
        return DateInterval(start: start, end: max(now, start.addingTimeInterval(60)))
    }
}

/// A user-picked span of whole local days, both ends inclusive.
public struct UsageCustomRange: Hashable, Sendable, Codable {
    public var start: Date
    public var end: Date

    public init(start: Date, end: Date) {
        self.start = min(start, end)
        self.end = max(start, end)
    }

    /// The last `days` local days ending today.
    public static func lastDays(_ days: Int, now: Date, calendar: Calendar = UsageDashboardCalendar.local) -> UsageCustomRange {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -(max(1, days) - 1), to: today) ?? today
        return UsageCustomRange(start: start, end: today)
    }

    /// From the first day's local midnight to the end of the last day, or to
    /// `now` when the last day has not ended yet. A span wholly in the future
    /// collapses to today rather than to an empty window.
    public func interval(now: Date, calendar: Calendar = UsageDashboardCalendar.local) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        let first = min(calendar.startOfDay(for: start), today)
        let lastDay = min(calendar.startOfDay(for: end), today)
        let afterLast = calendar.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay.addingTimeInterval(86_400)
        let end = min(afterLast, max(now, first.addingTimeInterval(60)))
        return DateInterval(start: first, end: max(end, first.addingTimeInterval(60)))
    }

    /// Whole local days covered, at least one.
    public func dayCount(calendar: Calendar = UsageDashboardCalendar.local) -> Int {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: end)).day ?? 0
        return max(1, days + 1)
    }
}

/// The three amounts the trend, the rankings and the year heatmap can be
/// read in.
public enum UsageMetric: String, CaseIterable, Sendable, Hashable, Codable {
    case cost
    case tokens
    case requests
}

/// Everything that narrows the page. `harnesses == nil` is every harness and
/// `[]` is none, the same convention as `HarnessSelection`.
public struct UsageDashboardQuery: Hashable, Sendable {
    public var range: UsageDashboardRange
    public var interval: DateInterval
    public var harnesses: [Harness]?
    public var model: String?
    public var project: String?
    public var devices: UsageDeviceSelection

    public init(
        range: UsageDashboardRange,
        interval: DateInterval,
        harnesses: [Harness]? = nil,
        model: String? = nil,
        project: String? = nil,
        devices: UsageDeviceSelection = .all
    ) {
        self.range = range
        self.interval = interval
        self.harnesses = harnesses.map { $0.sorted { $0.rawValue < $1.rawValue } }
        self.model = model
        self.project = project
        self.devices = devices
    }

    public func includes(_ harness: Harness) -> Bool {
        harnesses?.contains(harness) ?? true
    }

    /// Today and the last 24 hours are drawn per hour, from request-level
    /// slots; every other range per local day or week.
    public var usesHourlyTrend: Bool { range == .today || range == .last24Hours }

    /// The ledger filter this query reads with. The project dimension is
    /// applied separately because `UsageQueryFilter` predates it.
    public var ledgerFilter: UsageQueryFilter {
        UsageQueryFilter(range: interval, harnesses: harnesses, models: model.map { [$0] }, devices: devices)
    }

    /// The same filter with every harness: every ledger row is keyed by its
    /// harness, so the chips narrow the reading in memory and toggling one
    /// costs no query.
    public var ledgerFilterAllHarnesses: UsageQueryFilter {
        UsageQueryFilter(range: interval, models: model.map { [$0] }, devices: devices)
    }
}

// MARK: - Request log

/// What the Requests card's loaded pages were read for. While the key is
/// unchanged the pages on screen still answer the query; a new filter, a new
/// window start (a new day) or a new ledger revision (a cost scan ingested
/// rows) makes them stale. The window's moving end is deliberately not part
/// of it: a rolling preset moves every second and that alone changes no row.
public struct UsageRequestLogKey: Hashable, Sendable {
    public var range: UsageDashboardRange
    public var intervalStart: Date
    public var harnesses: [Harness]?
    public var model: String?
    public var project: String?
    public var devices: UsageDeviceSelection
    public var ledgerRevision: UInt64?
    /// A custom range's last local day. Its end is the user's choice, not the
    /// clock's, so moving it changes rows; a custom range that runs through
    /// today still only moves this at midnight.
    public var customLastDay: Date?

    public init(_ snapshot: UsageDashboardSnapshot, calendar: Calendar = UsageDashboardCalendar.local) {
        range = snapshot.query.range
        intervalStart = snapshot.query.interval.start
        customLastDay = snapshot.query.range == .custom
            ? calendar.startOfDay(for: snapshot.query.interval.end.addingTimeInterval(-1))
            : nil
        harnesses = snapshot.query.harnesses
        model = snapshot.query.model
        project = snapshot.query.project
        devices = snapshot.query.devices
        ledgerRevision = snapshot.ledgerRevision
    }

    /// Re-read the first page: nothing loaded yet, the key moved, or the
    /// user asked for a refresh.
    public static func needsReload(loaded: UsageRequestLogKey?, next: UsageRequestLogKey, userRefresh: Bool) -> Bool {
        userRefresh || loaded != next
    }
}

// MARK: - Shared values

/// Four disjoint token buckets, the ledger's own split. `prompt` is
/// everything sent to the model (fresh + cache read + cache write).
public struct UsageTokenSplit: Hashable, Sendable, Codable {
    public var input: Int64
    public var output: Int64
    public var cacheRead: Int64
    public var cacheWrite: Int64
    /// Daily cost snapshots know the total without a request token split.
    public var unattributed: Int64?

    public init(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0,
                unattributed: Int64? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.unattributed = unattributed
    }

    public static let zero = UsageTokenSplit()

    public var total: Int64 { input + output + cacheRead + cacheWrite + (unattributed ?? 0) }
    public var prompt: Int64 { input + cacheRead + cacheWrite }
    public var isZero: Bool { total == 0 }

    /// Share of the prompt side served from cache; `nil` with no prompt.
    public var cacheHitRate: Double? {
        prompt > 0 ? Double(cacheRead) / Double(prompt) : nil
    }

    public static func + (lhs: UsageTokenSplit, rhs: UsageTokenSplit) -> UsageTokenSplit {
        UsageTokenSplit(
            input: lhs.input + rhs.input,
            output: lhs.output + rhs.output,
            cacheRead: lhs.cacheRead + rhs.cacheRead,
            cacheWrite: lhs.cacheWrite + rhs.cacheWrite,
            unattributed: lhs.unattributed == nil && rhs.unattributed == nil ? nil : (lhs.unattributed ?? 0) + (rhs.unattributed ?? 0)
        )
    }

    public static func += (lhs: inout UsageTokenSplit, rhs: UsageTokenSplit) { lhs = lhs + rhs }

    public init(_ usage: SessionStructure.TokenUsage) {
        self.init(
            input: Int64(max(0, usage.input)),
            output: Int64(max(0, usage.output)),
            cacheRead: Int64(max(0, usage.cacheRead)),
            cacheWrite: Int64(max(0, usage.cacheWrite))
        )
    }
}

// MARK: - Snapshot

/// Every number the Usage page draws, computed once per query off the main
/// thread and handed to the view model as one immutable value.
public struct UsageDashboardSnapshot: Sendable, Equatable {
    public var selectionUpdating = false
    public var readIssue: UsageHistoryIssue? = nil
    public var query: UsageDashboardQuery
    public var generatedAt: Date
    public var hero: Hero
    public var trend: Trend
    /// By tokens — the same value as `projectRankings.tokens`.
    public var projects: Ranking
    /// By tokens — the same value as `modelRankings.tokens`.
    public var models: Ranking
    /// The project ranking re-ordered by each metric.
    public var projectRankings: RankingSet = RankingSet()
    /// The model ranking re-ordered by each metric.
    public var modelRankings: RankingSet = RankingSet()
    public var heatmap: Heatmap
    /// Sessions active in the range, most recent first, capped at
    /// `UsageDashboardBuilder.recentSessionLimit`.
    public var recentSessions: [SessionRow]
    public var topSessions: TopSessions
    public var shape: SessionShape
    public var skills: [SkillRow]
    public var tools: ToolUsage
    public var health: [HarnessHealth]
    public var speed: Speed
    public var mix: Mix
    public var options: FilterOptions
    public var coverage: Coverage
    /// `UsageEventLedger.contentRevision()` when the snapshot was read — what
    /// tells a reader holding request-level pages that new rows landed.
    public var ledgerRevision: UInt64?

    public init(
        query: UsageDashboardQuery,
        generatedAt: Date,
        hero: Hero,
        trend: Trend,
        projects: Ranking,
        models: Ranking,
        heatmap: Heatmap,
        recentSessions: [SessionRow],
        topSessions: TopSessions,
        shape: SessionShape,
        skills: [SkillRow],
        tools: ToolUsage,
        health: [HarnessHealth],
        speed: Speed = Speed(),
        mix: Mix = Mix(),
        options: FilterOptions,
        coverage: Coverage
    ) {
        self.query = query
        self.generatedAt = generatedAt
        self.hero = hero
        self.trend = trend
        self.projects = projects
        self.models = models
        self.heatmap = heatmap
        self.recentSessions = recentSessions
        self.topSessions = topSessions
        self.shape = shape
        self.skills = skills
        self.tools = tools
        self.health = health
        self.speed = speed
        self.mix = mix
        self.options = options
        self.coverage = coverage
    }

    public static func empty(query: UsageDashboardQuery, now: Date = Date()) -> UsageDashboardSnapshot {
        UsageDashboardSnapshot(
            query: query,
            generatedAt: now,
            hero: Hero(),
            trend: Trend(bucket: .day, points: []),
            projects: Ranking(),
            models: Ranking(),
            heatmap: Heatmap(),
            recentSessions: [],
            topSessions: TopSessions(),
            shape: SessionShape(),
            skills: [],
            tools: ToolUsage(),
            health: [],
            options: FilterOptions(),
            coverage: Coverage()
        )
    }

    // MARK: Hero

    public struct Hero: Sendable, Equatable {
        public var sessions: Int = 0
        public var medianSessionTokens: Int64?
        public var p90SessionTokens: Int64?
        public var tokens: UsageTokenSplit = .zero
        public var requests: Int = 0
        /// Priced spend; `nil` when no request in range had a price.
        public var costMicros: Int64?
        /// Some usage could not be priced, so `costMicros` is a floor.
        public var hasUnpricedUsage: Bool = false
        /// Requests the harness logged as failed. In no other figure here:
        /// they have no tokens and no cost and are not `requests`.
        public var failedRequests: Int = 0
        /// The part of `failedRequests` on days already folded into daily
        /// rollups: counted, but no longer rows the request log can list.
        public var unlistedFailedRequests: Int = 0
        /// Distinct local clock hours with at least one request.
        public var activeHours: Int = 0
        public var activeDays: Int = 0
        public var projectCount: Int = 0
        public var topProjectName: String?
        public var topProjectShare: Double?

        public init() {}
    }

    // MARK: Trend

    public struct Trend: Sendable, Equatable {
        /// `hour` for Today, `week` past `UsageDashboardBuilder.dailyTrendLimit`
        /// days, `day` otherwise — the same buckets `UsageEventLedger.trend`
        /// draws.
        public enum Bucket: String, Sendable, Equatable { case hour, day, week }
        public var bucket: Bucket
        public var points: [TrendPoint]

        public init(bucket: Bucket, points: [TrendPoint]) {
            self.bucket = bucket
            self.points = points
        }
    }

    public struct TrendPoint: Sendable, Equatable, Identifiable {
        public var start: Date
        /// Everything sent in: fresh input + cache read + cache write.
        public var promptTokens: Int64
        public var outputTokens: Int64
        public var requests: Int
        public var sessions: Int
        public var costMicros: Int64
        public var activeHours: Int
        /// Tokens and cost per harness, heaviest first, for the split view.
        public var byHarness: [HarnessValue]

        public var id: Date { start }
        public var unattributedTokens: Int64
        public var totalTokens: Int64 { promptTokens + outputTokens + unattributedTokens }

        public init(
            start: Date,
            promptTokens: Int64 = 0,
            outputTokens: Int64 = 0,
            unattributedTokens: Int64 = 0,
            requests: Int = 0,
            sessions: Int = 0,
            costMicros: Int64 = 0,
            activeHours: Int = 0,
            byHarness: [HarnessValue] = []
        ) {
            self.start = start
            self.promptTokens = promptTokens
            self.outputTokens = outputTokens
            self.unattributedTokens = unattributedTokens
            self.requests = requests
            self.sessions = sessions
            self.costMicros = costMicros
            self.activeHours = activeHours
            self.byHarness = byHarness
        }
    }

    public struct HarnessValue: Sendable, Equatable, Identifiable {
        public var harness: Harness
        public var tokens: Int64
        public var costMicros: Int64
        public var requests: Int
        public var id: Harness { harness }

        public init(harness: Harness, tokens: Int64, costMicros: Int64, requests: Int = 0) {
            self.harness = harness
            self.tokens = tokens
            self.costMicros = costMicros
            self.requests = requests
        }
    }

    // MARK: Mix

    /// One slice of a share donut.
    public struct MixSlice: Sendable, Equatable, Identifiable {
        /// `Harness.rawValue` or the company's `ToolType.rawValue`.
        public var id: String
        public var harness: Harness?
        public var company: ToolType?
        public var tokens: Int64
        public var costMicros: Int64
        public var requests: Int

        public init(id: String, harness: Harness? = nil, company: ToolType? = nil, tokens: Int64, costMicros: Int64, requests: Int) {
            self.id = id
            self.harness = harness
            self.company = company
            self.tokens = tokens
            self.costMicros = costMicros
            self.requests = requests
        }
    }

    /// Token share by harness and by company — the same groupings
    /// `UsageEventLedger.harnessStats` and `UsageProviderStat.mergedByCompany`
    /// give the MCP `usage.summary` tool.
    public struct Mix: Sendable, Equatable {
        public var harnesses: [MixSlice] = []
        public var companies: [MixSlice] = []

        public init(harnesses: [MixSlice] = [], companies: [MixSlice] = []) {
            self.harnesses = harnesses
            self.companies = companies
        }
    }

    // MARK: Rankings

    public struct Ranking: Sendable, Equatable {
        public var rows: [RankingRow] = []
        /// Entries past the shown rows.
        public var remainderCount: Int = 0
        public var remainderTokens: Int64 = 0
        public var totalTokens: Int64 = 0
        public var remainderCostMicros: Int64 = 0
        public var remainderRequests: Int = 0
        public var totalCostMicros: Int64 = 0
        public var totalRequests: Int = 0
        /// What `rows` are ordered by and `share` is a share of.
        public var metric: UsageMetric = .tokens

        /// The total of `metric`, the ranking's own measure: tokens, cost in
        /// micro-dollars, or requests.
        public var metricTotal: Int64 {
            switch metric {
            case .tokens: totalTokens
            case .cost: totalCostMicros
            case .requests: Int64(totalRequests)
            }
        }

        public init(
            rows: [RankingRow] = [],
            remainderCount: Int = 0,
            remainderTokens: Int64 = 0,
            totalTokens: Int64 = 0,
            remainderCostMicros: Int64 = 0,
            remainderRequests: Int = 0,
            totalCostMicros: Int64 = 0,
            totalRequests: Int = 0,
            metric: UsageMetric = .tokens
        ) {
            self.rows = rows
            self.remainderCount = remainderCount
            self.remainderTokens = remainderTokens
            self.totalTokens = totalTokens
            self.remainderCostMicros = remainderCostMicros
            self.remainderRequests = remainderRequests
            self.totalCostMicros = totalCostMicros
            self.totalRequests = totalRequests
            self.metric = metric
        }
    }

    /// One ranking per metric, computed together from the same totals.
    public struct RankingSet: Sendable, Equatable {
        public var tokens = Ranking(metric: .tokens)
        public var cost = Ranking(metric: .cost)
        public var requests = Ranking(metric: .requests)

        public init(tokens: Ranking = Ranking(metric: .tokens), cost: Ranking = Ranking(metric: .cost), requests: Ranking = Ranking(metric: .requests)) {
            self.tokens = tokens
            self.cost = cost
            self.requests = requests
        }

        public subscript(metric: UsageMetric) -> Ranking {
            switch metric {
            case .tokens: tokens
            case .cost: cost
            case .requests: requests
            }
        }
    }

    public struct RankingRow: Sendable, Equatable, Identifiable {
        /// The project path or the raw model id.
        public var id: String
        /// Directory basename, or the canonical model name.
        public var title: String
        public var tokens: Int64
        public var costMicros: Int64?
        public var requests: Int
        public var sessions: Int
        /// The row's share of the ranking's metric total.
        public var share: Double

        public init(id: String, title: String, tokens: Int64, costMicros: Int64?, requests: Int, sessions: Int, share: Double) {
            self.id = id
            self.title = title
            self.tokens = tokens
            self.costMicros = costMicros
            self.requests = requests
            self.sessions = sessions
            self.share = share
        }
    }

    // MARK: Heatmap

    /// Requests by local weekday × hour. Weekday 0 is Monday.
    public struct Heatmap: Sendable, Equatable {
        public var cells: [Int] = Array(repeating: 0, count: 7 * 24)
        public var maximum: Int = 0
        public var totalRequests: Int = 0
        public var busiestWeekday: Int?
        public var busiestHour: Int?
        /// The first instant hourly detail exists for; older days are daily
        /// rollups and cannot be placed on the clock.
        public var coversFrom: Date?

        public init() {}

        public func value(weekday: Int, hour: Int) -> Int {
            guard (0..<7).contains(weekday), (0..<24).contains(hour) else { return 0 }
            return cells[weekday * 24 + hour]
        }
    }

    // MARK: Sessions

    public struct SessionRow: Sendable, Equatable, Identifiable {
        /// Where a session's tokens and cost come from. One source per
        /// harness, never a mix: a session's figure must not change because a
        /// second source caught up.
        public enum TokenSource: String, Sendable, Equatable {
            /// The usage ledger's own rows for this session id — the rows
            /// every total on the page sums.
            case ledger
            /// The parsed session log (`session_structure.sqlite3`): Codex
            /// and ChatGPT Work rows carry no session id in the ledger.
            case sessionLog
            /// Nothing on this Mac records the session's tokens.
            case none
        }

        public var summary: SessionSummary
        public var harness: Harness
        public var title: String?
        public var projectPath: String?
        public var projectName: String?
        public var model: String?
        public var startedAt: Date?
        public var lastActiveAt: Date?
        /// `nil` when nothing on this Mac recorded the session's tokens.
        public var tokens: UsageTokenSplit?
        public var costMicros: Int64?
        public var costIsPartial: Bool
        public var tokenSource: TokenSource
        public var messages: Int?
        public var durationSeconds: Int?
        public var activeSeconds: Int?
        public var toolCalls: Int?
        public var failedToolCalls: Int?

        public var id: String { summary.id }

        public init(
            summary: SessionSummary,
            harness: Harness,
            title: String? = nil,
            projectPath: String? = nil,
            projectName: String? = nil,
            model: String? = nil,
            startedAt: Date? = nil,
            lastActiveAt: Date? = nil,
            tokens: UsageTokenSplit? = nil,
            costMicros: Int64? = nil,
            costIsPartial: Bool = false,
            tokenSource: TokenSource = .none,
            messages: Int? = nil,
            durationSeconds: Int? = nil,
            activeSeconds: Int? = nil,
            toolCalls: Int? = nil,
            failedToolCalls: Int? = nil
        ) {
            self.summary = summary
            self.harness = harness
            self.title = title
            self.projectPath = projectPath
            self.projectName = projectName
            self.model = model
            self.startedAt = startedAt
            self.lastActiveAt = lastActiveAt
            self.tokens = tokens
            self.costMicros = costMicros
            self.costIsPartial = costIsPartial
            self.tokenSource = tokenSource
            self.messages = messages
            self.durationSeconds = durationSeconds
            self.activeSeconds = activeSeconds
            self.toolCalls = toolCalls
            self.failedToolCalls = failedToolCalls
        }
    }

    public struct TopSessions: Sendable, Equatable {
        public var byTokens: [SessionRow] = []
        public var byCost: [SessionRow] = []
        public var byActive: [SessionRow] = []

        public init(byTokens: [SessionRow] = [], byCost: [SessionRow] = [], byActive: [SessionRow] = []) {
            self.byTokens = byTokens
            self.byCost = byCost
            self.byActive = byActive
        }
    }

    public struct Histogram: Sendable, Equatable {
        public struct Bin: Sendable, Equatable, Identifiable {
            public var lower: Int
            /// Inclusive; `nil` for the open last bin.
            public var upper: Int?
            public var count: Int
            public var id: Int { lower }

            public init(lower: Int, upper: Int?, count: Int) {
                self.lower = lower
                self.upper = upper
                self.count = count
            }
        }

        public var bins: [Bin] = []
        public var median: Double?
        /// Sessions the metric was known for.
        public var sampleCount: Int = 0

        public init(bins: [Bin] = [], median: Double? = nil, sampleCount: Int = 0) {
            self.bins = bins
            self.median = median
            self.sampleCount = sampleCount
        }

        public var maximum: Int { bins.map(\.count).max() ?? 0 }
    }

    public struct SessionShape: Sendable, Equatable {
        public var messages = Histogram()
        /// Seconds.
        public var duration = Histogram()
        public var toolCalls = Histogram()

        public init(messages: Histogram = Histogram(), duration: Histogram = Histogram(), toolCalls: Histogram = Histogram()) {
            self.messages = messages
            self.duration = duration
            self.toolCalls = toolCalls
        }
    }

    // MARK: Skills and tools

    public struct HarnessCount: Sendable, Equatable, Identifiable {
        public var harness: Harness
        public var count: Int
        public var id: Harness { harness }

        public init(harness: Harness, count: Int) {
            self.harness = harness
            self.count = count
        }
    }

    public struct SkillRow: Sendable, Equatable, Identifiable {
        public var name: String
        public var invocations: Int
        public var sessions: Int
        public var lastUsedAt: Date?
        public var harnesses: [HarnessCount]
        /// Directory basenames, most used first, at most three.
        public var projects: [String]
        public var projectCount: Int

        public var id: String { name }

        public init(
            name: String,
            invocations: Int,
            sessions: Int,
            lastUsedAt: Date?,
            harnesses: [HarnessCount],
            projects: [String],
            projectCount: Int
        ) {
            self.name = name
            self.invocations = invocations
            self.sessions = sessions
            self.lastUsedAt = lastUsedAt
            self.harnesses = harnesses
            self.projects = projects
            self.projectCount = projectCount
        }
    }

    public struct ToolRow: Sendable, Equatable, Identifiable {
        public var name: String
        public var category: UsageToolCategory
        public var calls: Int
        public var sessions: Int
        public var share: Double

        public var id: String { name }

        public init(name: String, category: UsageToolCategory, calls: Int, sessions: Int, share: Double) {
            self.name = name
            self.category = category
            self.calls = calls
            self.sessions = sessions
            self.share = share
        }
    }

    public struct ToolWeek: Sendable, Equatable, Identifiable {
        public var start: Date
        /// Calls per category, in `UsageToolCategory.allCases` order.
        public var counts: [Int]
        public var id: Date { start }
        public var total: Int { counts.reduce(0, +) }

        public init(start: Date, counts: [Int]) {
            self.start = start
            self.counts = counts
        }

        public func count(_ category: UsageToolCategory) -> Int {
            guard let index = UsageToolCategory.allCases.firstIndex(of: category), index < counts.count else { return 0 }
            return counts[index]
        }
    }

    public struct ToolUsage: Sendable, Equatable {
        public var rows: [ToolRow] = []
        public var remainderCount: Int = 0
        public var totalCalls: Int = 0
        public var weeks: [ToolWeek] = []

        public init(rows: [ToolRow] = [], remainderCount: Int = 0, totalCalls: Int = 0, weeks: [ToolWeek] = []) {
            self.rows = rows
            self.remainderCount = remainderCount
            self.totalCalls = totalCalls
            self.weeks = weeks
        }
    }

    // MARK: Health

    public enum HealthRating: String, Sendable, Equatable {
        case excellent
        case good
        case fair
        case poor
        case unknown

        public init(score: Int?) {
            guard let score else { self = .unknown; return }
            switch score {
            case 90...: self = .excellent
            case 75..<90: self = .good
            case 55..<75: self = .fair
            default: self = .poor
            }
        }
    }

    public struct HarnessHealth: Sendable, Equatable, Identifiable {
        public var harness: Harness
        public var requests: Int
        public var sessions: Int
        public var score: Int?
        public var rating: HealthRating
        public var cacheScore: Int?
        public var leanStartScore: Int?
        public var paceScore: Int?
        public var reliabilityScore: Int?
        /// Median prompt (fresh + cache) per request.
        public var typicalPrompt: Int64?
        public var maxPrompt: Int64?
        /// Median prompt of a session's first request.
        public var startSize: Int64?
        /// Median per-session prompt growth per request.
        public var growthPerRequest: Int64?
        public var cacheHitRate: Double?
        public var contextWindow: Int?
        /// Failed / all tool calls in sessions with a parsed structure.
        public var toolFailureRate: Double?
        public var models: [String]

        public var id: Harness { harness }

        public init(
            harness: Harness,
            requests: Int,
            sessions: Int,
            score: Int?,
            cacheScore: Int?,
            leanStartScore: Int?,
            paceScore: Int?,
            reliabilityScore: Int?,
            typicalPrompt: Int64?,
            maxPrompt: Int64?,
            startSize: Int64?,
            growthPerRequest: Int64?,
            cacheHitRate: Double?,
            contextWindow: Int?,
            toolFailureRate: Double?,
            models: [String]
        ) {
            self.harness = harness
            self.requests = requests
            self.sessions = sessions
            self.score = score
            self.rating = HealthRating(score: score)
            self.cacheScore = cacheScore
            self.leanStartScore = leanStartScore
            self.paceScore = paceScore
            self.reliabilityScore = reliabilityScore
            self.typicalPrompt = typicalPrompt
            self.maxPrompt = maxPrompt
            self.startSize = startSize
            self.growthPerRequest = growthPerRequest
            self.cacheHitRate = cacheHitRate
            self.contextWindow = contextWindow
            self.toolFailureRate = toolFailureRate
            self.models = models
        }
    }

    // MARK: Speed

    /// One row of the speed card: a harness, or a model across the harnesses
    /// the query includes.
    public struct SpeedRow: Sendable, Equatable, Identifiable {
        /// `Harness.rawValue` or the raw model id.
        public var id: String
        public var harness: Harness?
        public var model: String?
        public var stat: UsageSpeedStat

        public init(id: String, harness: Harness? = nil, model: String? = nil, stat: UsageSpeedStat) {
            self.id = id
            self.harness = harness
            self.model = model
            self.stat = stat
        }
    }

    /// Median output speed and time to first token per harness and per model,
    /// over the timed detail rows in the query — Claude Code and Codex logs
    /// (Claude Cowork and ChatGPT Work included); see `UsageRequestTiming`.
    public struct Speed: Sendable, Equatable {
        /// Most timed requests first.
        public var byHarness: [SpeedRow] = []
        /// Most timed requests first, at most `UsageDashboardBuilder.speedModelLimit`.
        public var byModel: [SpeedRow] = []
        /// Timed requests across every harness in the query.
        public var timedRequests: Int = 0

        public init(byHarness: [SpeedRow] = [], byModel: [SpeedRow] = [], timedRequests: Int = 0) {
            self.byHarness = byHarness
            self.byModel = byModel
            self.timedRequests = timedRequests
        }
    }

    // MARK: Options and coverage

    public struct HarnessOption: Sendable, Equatable, Identifiable {
        public var harness: Harness
        public var tokens: Int64
        public var sessions: Int
        public var id: Harness { harness }

        public init(harness: Harness, tokens: Int64, sessions: Int) {
            self.harness = harness
            self.tokens = tokens
            self.sessions = sessions
        }
    }

    public struct ProjectOption: Sendable, Equatable, Identifiable {
        public var path: String
        public var name: String
        public var tokens: Int64
        public var id: String { path }

        public init(path: String, name: String, tokens: Int64) {
            self.path = path
            self.name = name
            self.tokens = tokens
        }
    }

    public struct FilterOptions: Sendable, Equatable {
        /// Harnesses with tokens or sessions in the range *before* the
        /// harness filter, so narrowing never retires a chip.
        public var harnesses: [HarnessOption] = []
        public var models: [String] = []
        /// The picker's projects: the busiest ones in the range, capped.
        public var projects: [ProjectOption] = []
        /// Every project in the range, uncapped — what a search resolves
        /// project names against, so a project ranked past the picker's cap
        /// is still found.
        public var searchableProjects: [ProjectOption] = []

        public init(
            harnesses: [HarnessOption] = [], models: [String] = [], projects: [ProjectOption] = [],
            searchableProjects: [ProjectOption]? = nil
        ) {
            self.harnesses = harnesses
            self.models = models
            self.projects = projects
            self.searchableProjects = searchableProjects ?? projects
        }
    }

    public struct Coverage: Sendable, Equatable {
        public var sessionsInRange: Int = 0
        /// Codex / Claude sessions whose structure the sidecar can hold…
        public var structureEligible: Int = 0
        /// …and how many of them it holds at their current fingerprint.
        public var structureReady: Int = 0
        public var activityEligible: Int = 0
        public var activityReady: Int = 0
        /// Sessions either reading applies to (Codex, Claude Code, Claude
        /// Cowork)…
        public var analyzable: Int = 0
        /// …and those that have every reading that applies to them.
        public var analyzed: Int = 0
        /// Sessions still missing a reading the background fill will never
        /// produce: past its count cap, or above the size cap of the source
        /// that is missing (structure 512 MiB, activity 1 GiB).
        public var skipped: Int = 0
        /// Earliest instant with request-level detail; days before it are rollups.
        public var hourlyFrom: Date?
        /// A project filter drops daily rollups, which carry no project.
        public var excludesRollups: Bool = false

        public init() {}

        /// Sessions the fill still has to read.
        public var pending: Int { max(0, analyzable - analyzed - skipped) }

        public var isComplete: Bool { pending == 0 }
    }
}
