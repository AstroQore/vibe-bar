import Foundation

/// Query surface for the per-request usage ledger (`UsageEventLedger`).
///
/// Every type here is a plain value: the ledger is an actor, so query
/// results have to cross an isolation boundary and must be `Sendable`.
/// Money is always `Int64` micro-USD (1 USD = 1_000_000 micros) — the
/// ledger never stores or sums a `Double`, so totals over millions of
/// requests stay exact. Formatting back to a `$x.yz` string is
/// `UsageFormatting`'s job.

// MARK: - Filter

/// Range + optional provider / model narrowing applied to every query.
///
/// `range` is half-open: `start` inclusive, `end` exclusive.
/// A `nil` list means "no restriction"; an *empty* list means "nothing
/// matches" and every query returns an empty result for it.
/// Whether a request succeeded, where the harness's log says so. A
/// request the log says nothing about is `nil` (unknown), never guessed.
public enum UsageRequestStatus: String, Codable, Sendable, CaseIterable {
    case succeeded
    case failed
}

/// A request status to filter by. `unknown` is a request whose harness's
/// log does not say how it ended.
public enum UsageRequestStatusFilter: String, Codable, Sendable, CaseIterable {
    case succeeded
    case failed
    case unknown

    /// The `status` column's value; an unknown status is stored as NULL.
    var storedValue: String {
        switch self {
        case .succeeded: UsageRequestStatus.succeeded.rawValue
        case .failed: UsageRequestStatus.failed.rawValue
        case .unknown: ""
        }
    }
}

public enum UsageDeviceSelection: Sendable, Hashable {
    case all
    case local
    case devices(Set<String>)

    /// The portable name of the local ledger for MCP and callers that have
    /// no workspace device ID yet.
    public static let localIdentifier = "local"

    package var usesLocalLedger: Bool {
        self == .local || self == .devices([Self.localIdentifier])
    }
}

public struct UsageQueryFilter: Sendable, Equatable {
    public var range: DateInterval
    public var tools: [ToolType]?
    /// Local harnesses to keep. Orthogonal to `tools`: a company chip narrows
    /// the quota-side tool, this narrows the CLI / app the events came from.
    public var harnesses: [Harness]?
    public var models: [String]?
    /// Request statuses to keep. `nil` — the default every total uses — is
    /// every request that did not fail: a failed request carries no tokens
    /// and no bill, and is counted only in
    /// `UsageSummaryMetrics.failedRequests` or under an explicit filter
    /// (`[.failed]` for "only failed requests"). Individual failed
    /// requests exist only within the ledger's detail window (about 30
    /// days); older days keep how many failed, not which ones.
    public var statuses: [UsageRequestStatusFilter]?
    public var devices: UsageDeviceSelection

    public init(
        range: DateInterval,
        tools: [ToolType]? = nil,
        harnesses: [Harness]? = nil,
        models: [String]? = nil,
        statuses: [UsageRequestStatusFilter]? = nil,
        devices: UsageDeviceSelection = .all
    ) {
        self.range = range
        self.tools = tools
        self.harnesses = harnesses
        self.models = models
        self.statuses = statuses
        self.devices = devices
    }
}

// MARK: - Result reuse

/// Everything a completed Usage Stats query result actually depends on.
///
/// The Workbench's Usage Stats page re-runs `activate()` on every entry, and
/// its view model outlives the window — so "switch to Sessions and back" cost
/// the whole analytic set (up to eleven sequential ledger round trips) to
/// redraw numbers already on screen. Comparing this value against the one the
/// visible results were produced with is what makes a re-entry free.
///
/// The membership rules are the whole point, and both directions matter:
///
/// - **What must be here:** every input the ledger reads. Range anchors,
///   the tool / harness / model narrowing, the trend bucket, and
///   `revision` — `UsageEventLedger.contentRevision()`, which moves on
///   ingest, erase, rollup, and repricing.
/// - **What must not be:** anything the ledger never sees. The wall clock at
///   the end of a rolling preset is excluded because no row can appear
///   inside the moved window without `revision` moving too. Which breakdown
///   tab is open is excluded because opening one runs its own deferred
///   query and changes no number in the shared set — including it meant
///   opening Requests silently invalidated a perfectly good result set, and
///   the next page entry re-ran all eleven queries for nothing.
public struct UsageQuerySignature: Sendable, Equatable {
    /// The chosen range as the user expressed it — preset plus whatever
    /// anchors that preset actually reads. Not the resolved `DateInterval`:
    /// see the clock-drift rule above.
    public var rangeKey: String
    public var tools: [ToolType]?
    public var harnesses: [Harness]?
    public var models: [String]?
    public var granularity: UsageTrendBucket?
    public var revision: UInt64

    public init(
        rangeKey: String,
        tools: [ToolType]? = nil,
        harnesses: [Harness]? = nil,
        models: [String]? = nil,
        granularity: UsageTrendBucket? = nil,
        revision: UInt64
    ) {
        self.rangeKey = rangeKey
        self.tools = tools
        self.harnesses = harnesses
        self.models = models
        self.granularity = granularity
        self.revision = revision
    }

    /// A stable key for "which window the user picked".
    ///
    /// `windowStart` is the historical anchor a back / forward step sets;
    /// the custom bounds are only read when the preset is `custom`, but are
    /// folded in unconditionally so the key stays a pure function of its
    /// arguments.
    public static func rangeKey(
        preset: String,
        windowStart: Date?,
        customStart: Date,
        customEnd: Date
    ) -> String {
        let anchor = windowStart.map { String($0.timeIntervalSince1970) } ?? "-"
        return [
            preset,
            anchor,
            String(customStart.timeIntervalSince1970),
            String(customEnd.timeIntervalSince1970)
        ].joined(separator: "|")
    }
}

// MARK: - Trend bucketing

public enum UsageTrendBucket: String, Sendable, Equatable, CaseIterable, Codable {
    case hour
    /// Four bars a day, aligned to local midnight. Fine enough for a week
    /// or a month to have a shape at a wide window, coarse enough to stay
    /// legible; needs the same hourly detail `hour` does.
    case sixHours
    case day
    case week

    /// The bucket's nominal length. Calendar days and weeks vary; this is
    /// for counting bars, not for placing them.
    public var nominalSeconds: TimeInterval {
        switch self {
        case .hour: 3_600
        case .sixHours: 6 * 3_600
        case .day: 86_400
        case .week: 7 * 86_400
        }
    }

    /// A day of history or less is drawn per hour; anything wider is drawn
    /// per local calendar day. Wider windows collapse to local calendar
    /// weeks, keeping the automatic chart legible without making a UI-only
    /// decision that disagrees with the ledger.
    public static func recommended(for range: DateInterval) -> UsageTrendBucket {
        if range.duration <= 24 * 60 * 60 { return .hour }
        if range.duration <= 45 * 24 * 60 * 60 { return .day }
        return .week
    }

    /// The finest bucket whose bars still fit the chart: a week drawn in
    /// seven bars across a wide window is seven bare posts, while the same
    /// week has a shape at six hours a bar. `pointsPerBar` is the narrowest
    /// a bar and its gap may get before the chart stops reading as one —
    /// 14 keeps a bar near ten points wide, where a stacked column still
    /// shows its segments; at 7 a wide week went hourly and drew 168
    /// six-point slivers. Falls back to the width-blind rule when no width
    /// is known yet.
    public static func recommended(
        for range: DateInterval,
        chartWidth: Double,
        pointsPerBar: Double = 14
    ) -> UsageTrendBucket {
        guard chartWidth > 0 else { return recommended(for: range) }
        let bars = max(24, Int(chartWidth / pointsPerBar))
        for bucket in allCases where Int((range.duration / bucket.nominalSeconds).rounded(.up)) <= bars {
            return bucket
        }
        return .week
    }
}

extension Optional where Wrapped == UsageTrendBucket {
    /// The chart control's intent: an explicit bucket, or `nil` for
    /// "automatic", which resolves through the same Core policy as callers
    /// that do not specify a bucket. Changing it always changes the
    /// underlying query rather than merely relabelling an already-built
    /// series.
    public func resolved(for range: DateInterval) -> UsageTrendBucket {
        self ?? .recommended(for: range)
    }
}

// MARK: - Summary

/// Headline metrics over a filter.
///
/// Token columns are already normalized by the ledger: `freshInput` is
/// non-cached prompt tokens, `cacheRead` is cache hits, `cacheCreation` is
/// cache writes. They never overlap, so they can be summed freely.
public struct UsageSummaryMetrics: Sendable, Equatable {
    public let requests: Int
    /// Requests whose provider/model had no usable price. They contribute
    /// `0` to `costMicros`; this counter is how a UI says "3 of 40 requests
    /// are unpriced" instead of silently under-reporting spend.
    public let unpricedRequests: Int
    /// `nil` only when *no* row in range carried a price at all. A mix of
    /// priced and unpriced rows still reports the priced subtotal.
    public let costMicros: Int64?
    public let freshInput: Int64
    public let output: Int64
    public let cacheRead: Int64
    public let cacheCreation: Int64
    /// Requests the harness logged as failed, in range and matching the
    /// filter's other dimensions — counted from detail rows and, for days
    /// already folded into daily rollups, from their failed count. Never
    /// part of `requests` or of any token or cost total.
    public let failedRequests: Int
    public let unattributedTokens: Int64

    public init(
        requests: Int,
        unpricedRequests: Int,
        costMicros: Int64?,
        freshInput: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheCreation: Int64,
        failedRequests: Int = 0,
        unattributedTokens: Int64 = 0
    ) {
        self.failedRequests = failedRequests
        self.unattributedTokens = unattributedTokens
        self.requests = requests
        self.unpricedRequests = unpricedRequests
        self.costMicros = costMicros
        self.freshInput = freshInput
        self.output = output
        self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation
    }

    public static let empty = UsageSummaryMetrics(
        requests: 0,
        unpricedRequests: 0,
        costMicros: nil,
        freshInput: 0,
        output: 0,
        cacheRead: 0,
        cacheCreation: 0
    )

    /// Every token the provider actually moved, cache hits included.
    public var realTotalTokens: Int64 {
        freshInput + output + cacheCreation + cacheRead + unattributedTokens
    }

    /// Share of *input-side* tokens served from cache. Output tokens are
    /// deliberately excluded — they are never cacheable, and folding them in
    /// would make a chatty session look like a cache miss. `nil` when there
    /// was no input-side traffic at all.
    public var cacheHitRate: Double? {
        let denominator = freshInput + cacheCreation + cacheRead
        guard denominator > 0 else { return nil }
        return Double(cacheRead) / Double(denominator)
    }
}

/// Token-only headline windows for the Overview, derived from the canonical
/// request ledger rather than the cost snapshot cache.
public struct UsageTokenHeadlineTotals: Sendable, Equatable {
    public let allTimeTokens: Int64
    public let todayTokens: Int64
    public let yesterdayTokens: Int64
    public let last7DaysTokens: Int64
    public let last30DaysTokens: Int64
    public let peakDayTokens: Int64
    public let peakDay: Date?

    public init(
        allTimeTokens: Int64,
        todayTokens: Int64,
        yesterdayTokens: Int64,
        last7DaysTokens: Int64,
        last30DaysTokens: Int64,
        peakDayTokens: Int64,
        peakDay: Date?
    ) {
        self.allTimeTokens = allTimeTokens
        self.todayTokens = todayTokens
        self.yesterdayTokens = yesterdayTokens
        self.last7DaysTokens = last7DaysTokens
        self.last30DaysTokens = last30DaysTokens
        self.peakDayTokens = peakDayTokens
        self.peakDay = peakDay
    }

    static func daily(_ totals: [Date: Int64], today: Date, calendar: Calendar) -> Self {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let week = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let month = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        let peak = totals.max { ($0.value, $0.key) < ($1.value, $1.key) }
        return .init(allTimeTokens: totals.values.reduce(0, +),
                     todayTokens: totals[today] ?? 0, yesterdayTokens: totals[yesterday] ?? 0,
                     last7DaysTokens: totals.reduce(0) { $0 + (($1.key >= week && $1.key <= today) ? $1.value : 0) },
                     last30DaysTokens: totals.reduce(0) { $0 + (($1.key >= month && $1.key <= today) ? $1.value : 0) },
                     peakDayTokens: peak?.value ?? 0, peakDay: peak?.key)
    }

    /// Combines the local request ledger with selected Probe snapshots.
    /// `mergedSnapshot` supplies a date-aware peak across both lanes; taking
    /// the max preserves a longer-lived ledger peak when snapshot retention is
    /// shorter than ledger rollups.
    public static func merging(
        localLedger: UsageTokenHeadlineTotals?,
        selectedRemote: CostTotals,
        mergedSnapshot: CostTotals
    ) -> UsageTokenHeadlineTotals {
        guard let localLedger else {
            return UsageTokenHeadlineTotals(
                allTimeTokens: Int64(mergedSnapshot.allTimeTokens),
                todayTokens: Int64(mergedSnapshot.todayTokens),
                yesterdayTokens: Int64(mergedSnapshot.yesterdayTokens),
                last7DaysTokens: Int64(mergedSnapshot.last7DaysTokens),
                last30DaysTokens: Int64(mergedSnapshot.last30DaysTokens),
                peakDayTokens: Int64(mergedSnapshot.peakDayTokens),
                peakDay: nil
            )
        }
        return UsageTokenHeadlineTotals(
            allTimeTokens: localLedger.allTimeTokens + Int64(selectedRemote.allTimeTokens),
            todayTokens: localLedger.todayTokens + Int64(selectedRemote.todayTokens),
            yesterdayTokens: localLedger.yesterdayTokens + Int64(selectedRemote.yesterdayTokens),
            last7DaysTokens: localLedger.last7DaysTokens + Int64(selectedRemote.last7DaysTokens),
            last30DaysTokens: localLedger.last30DaysTokens + Int64(selectedRemote.last30DaysTokens),
            peakDayTokens: max(localLedger.peakDayTokens, Int64(mergedSnapshot.peakDayTokens)),
            peakDay: localLedger.peakDay
        )
    }
}

// MARK: - Trend series

public struct UsageTrendPoint: Sendable, Equatable, Identifiable {
    public let bucketStart: Date
    public let freshInput: Int64
    public let output: Int64
    public let cacheRead: Int64
    public let cacheCreation: Int64
    public let costMicros: Int64
    public let unattributedTokens: Int64

    public var id: Date { bucketStart }

    public init(
        bucketStart: Date,
        freshInput: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheCreation: Int64,
        costMicros: Int64,
        unattributedTokens: Int64 = 0
    ) {
        self.bucketStart = bucketStart
        self.freshInput = freshInput
        self.output = output
        self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation
        self.costMicros = costMicros
        self.unattributedTokens = unattributedTokens
    }

    public var totalTokens: Int64 {
        freshInput + output + cacheRead + cacheCreation + unattributedTokens
    }
}

/// One provider's zero-filled projection of a trend. It deliberately shares
/// the parent series' buckets, which keeps legend, lines, hover selection and
/// totals on one semantic source of truth.
public struct UsageProviderTrendSeries: Sendable, Equatable, Identifiable {
    public let tool: ToolType
    public let points: [UsageTrendPoint]

    public var id: ToolType { tool }

    public init(tool: ToolType, points: [UsageTrendPoint]) {
        self.tool = tool
        self.points = points
    }
}

/// Zero-filled series: every bucket between the filter's `start` and `end`
/// is present, including the empty ones, so a chart never has to invent
/// gaps.
public struct UsageTrendSeries: Sendable, Equatable {
    public let bucket: UsageTrendBucket
    public let points: [UsageTrendPoint]
    public let providerSeries: [UsageProviderTrendSeries]

    public init(
        bucket: UsageTrendBucket,
        points: [UsageTrendPoint],
        providerSeries: [UsageProviderTrendSeries] = []
    ) {
        self.bucket = bucket
        self.points = points
        self.providerSeries = providerSeries
    }
}

// MARK: - Request log

public struct UsageRequestRow: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let date: Date
    /// Quota-axis tool the request is billed against.
    public let tool: ToolType
    /// Usage-axis producer: the CLI or app the request came from. Request
    /// surfaces name this one, because a request log is usage, not quota.
    public let harness: Harness
    public let model: String
    public let freshInput: Int64
    public let output: Int64
    public let cacheRead: Int64
    public let cacheCreation: Int64
    public let costMicros: Int64?
    public let serviceTier: String?
    public let sessionId: String?
    public let sourceKey: String?
    /// Request sent to last content block written, from the log's own
    /// timestamps (`UsageRequestTiming`). `nil` where the harness's log
    /// carries no per-request timing.
    public let durationMs: Int64?
    /// Request sent to first content block written — an upper bound on the
    /// time to first token.
    public let firstTokenMs: Int64?
    /// How the request ended, when the harness says; `nil` = unknown.
    public let status: UsageRequestStatus?
    public let deviceID: String?
    public let syncedProjectPath: String?

    public init(
        id: Int64,
        date: Date,
        tool: ToolType,
        harness: Harness,
        model: String,
        freshInput: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheCreation: Int64,
        costMicros: Int64?,
        serviceTier: String?,
        sessionId: String?,
        sourceKey: String?,
        durationMs: Int64? = nil,
        firstTokenMs: Int64? = nil,
        status: UsageRequestStatus? = nil,
        deviceID: String? = nil,
        syncedProjectPath: String? = nil
    ) {
        self.status = status
        self.deviceID = deviceID
        self.syncedProjectPath = syncedProjectPath
        self.id = id
        self.date = date
        self.tool = tool
        self.harness = harness
        self.model = model
        self.freshInput = freshInput
        self.output = output
        self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation
        self.costMicros = costMicros
        self.serviceTier = serviceTier
        self.sessionId = sessionId
        self.sourceKey = sourceKey
        self.durationMs = durationMs
        self.firstTokenMs = firstTokenMs
    }

    public var totalTokens: Int64 {
        freshInput + output + cacheRead + cacheCreation
    }

    /// Output tokens per second of request time; `nil` without a duration of
    /// at least `UsageRequestTiming.minimumSpeedDurationMs` or without output.
    public var outputTokensPerSecond: Double? {
        UsageRequestTiming.outputTokensPerSecond(output: output, durationMs: durationMs)
    }
}

// MARK: - Request speed

/// Median and p90 output speed and median time to first token over a group
/// of requests. Only requests whose log carried timing count.
public struct UsageSpeedStat: Sendable, Equatable {
    /// Requests with a measured duration.
    public var requestsWithTiming: Int
    public var medianTokensPerSecond: Double?
    public var p90TokensPerSecond: Double?
    public var medianFirstTokenMs: Int64?

    public init(
        requestsWithTiming: Int = 0,
        medianTokensPerSecond: Double? = nil,
        p90TokensPerSecond: Double? = nil,
        medianFirstTokenMs: Int64? = nil
    ) {
        self.requestsWithTiming = requestsWithTiming
        self.medianTokensPerSecond = medianTokensPerSecond
        self.p90TokensPerSecond = p90TokensPerSecond
        self.medianFirstTokenMs = medianFirstTokenMs
    }
}

/// The raw per-request timing behind a `UsageSpeedStat`, kept unreduced so
/// groups can be merged before a median is taken — a median of medians is not
/// a median. Stored narrow (`Float`, `Int32`): a 30-day ledger holds six
/// figures of timed rows, and a few ranges' worth stay cached at once.
public struct UsageSpeedSamples: Sendable, Equatable {
    public private(set) var requestsWithTiming = 0
    public private(set) var tokensPerSecond: [Float] = []
    public private(set) var firstTokenMs: [Int32] = []

    public init() {}

    /// One request. A request without a duration was not timed and is
    /// ignored; its speed is the same `UsageRequestTiming` figure the request
    /// log shows.
    public mutating func add(output: Int64, durationMs: Int64?, firstTokenMs: Int64?) {
        guard let durationMs else { return }
        requestsWithTiming += 1
        if let speed = UsageRequestTiming.outputTokensPerSecond(output: output, durationMs: durationMs) {
            tokensPerSecond.append(Float(speed))
        }
        if let firstTokenMs, firstTokenMs >= 0 {
            self.firstTokenMs.append(Int32(clamping: firstTokenMs))
        }
    }

    public mutating func merge(_ other: UsageSpeedSamples) {
        requestsWithTiming += other.requestsWithTiming
        tokensPerSecond.append(contentsOf: other.tokensPerSecond)
        firstTokenMs.append(contentsOf: other.firstTokenMs)
    }

    /// Sorts in the stored narrow types rather than widening a copy first.
    /// Off the main thread, on a 30-day ledger of ~10⁵ timed requests, the
    /// speed section adds ~20 ms to a snapshot build.
    public var stat: UsageSpeedStat {
        let speeds = tokensPerSecond.sorted()
        let firsts = firstTokenMs.sorted()
        return UsageSpeedStat(
            requestsWithTiming: requestsWithTiming,
            medianTokensPerSecond: Self.percentile(sorted: speeds, 0.5),
            p90TokensPerSecond: Self.percentile(sorted: speeds, 0.9),
            medianFirstTokenMs: Self.percentile(sorted: firsts, 0.5).map { Int64($0.rounded()) }
        )
    }

    /// Linear-interpolated percentile of an ascending sample, the same rule
    /// as `UsageDashboardBuilder.percentile`.
    static func percentile<Value: BinaryFloatingPoint>(sorted values: [Value], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let rank = max(0, min(1, p)) * Double(values.count - 1)
        let lower = Double(values[Int(rank.rounded(.down))])
        let upper = Double(values[Int(rank.rounded(.up))])
        return lower + (upper - lower) * (rank - rank.rounded(.down))
    }

    static func percentile<Value: BinaryInteger>(sorted values: [Value], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let rank = max(0, min(1, p)) * Double(values.count - 1)
        let lower = Double(values[Int(rank.rounded(.down))])
        let upper = Double(values[Int(rank.rounded(.up))])
        return lower + (upper - lower) * (rank - rank.rounded(.down))
    }
}

/// A position in the request log's `ts DESC, id DESC` ordering.
///
/// Paging by `LIMIT`/`OFFSET` makes SQLite re-walk and re-skip everything
/// ahead of the page, and it silently drops or repeats rows when the ledger
/// gains events between two pages. A cursor names the last row of the page
/// the caller already has, so the next page is a range scan that starts
/// exactly where the previous one stopped. `id` breaks the tie between
/// events that share a second.
public struct UsageRequestCursor: Sendable, Equatable, Hashable {
    public let ts: Int64
    public let id: Int64

    public init(ts: Int64, id: Int64) {
        self.ts = ts
        self.id = id
    }
}

/// One page of the request log, newest first. A page past the end is not an
/// error: it comes back with no rows, no `nextCursor`, and the real
/// `totalCount`.
public struct UsageRequestPage: Sendable, Equatable {
    public let rows: [UsageRequestRow]
    /// Detail rows matching the filter, or `nil` when the caller asked not to
    /// recount. The count is a full scan of the matched set and it cannot
    /// change while the filter is pinned, so continuing a run re-uses the
    /// number the first page already reported.
    public let totalCount: Int?
    public let pageSize: Int
    /// The cursor this page continued from — `nil` for the first page. Lets a
    /// caller drop a page that answers a position it has already moved past.
    public let cursor: UsageRequestCursor?
    /// Pass as `after:` to fetch the next page. `nil` ends the sequence.
    public let nextCursor: UsageRequestCursor?

    public init(
        rows: [UsageRequestRow],
        totalCount: Int?,
        pageSize: Int,
        cursor: UsageRequestCursor? = nil,
        nextCursor: UsageRequestCursor? = nil
    ) {
        self.rows = rows
        self.totalCount = totalCount
        self.pageSize = pageSize
        self.cursor = cursor
        self.nextCursor = nextCursor
    }
}

// MARK: - Grouped stats

public struct UsageProviderStat: Sendable, Equatable, Identifiable {
    public let tool: ToolType
    public let requests: Int
    public let totalTokens: Int64
    public let costMicros: Int64

    public var id: ToolType { tool }

    public init(tool: ToolType, requests: Int, totalTokens: Int64, costMicros: Int64) {
        self.tool = tool
        self.requests = requests
        self.totalTokens = totalTokens
        self.costMicros = costMicros
    }

    /// Collapse tool/SubProvider rows into the L1 company/brand totals used by
    /// Provider Mix and the Providers table. Filters and request rows remain
    /// at L2 so users can still narrow individual SubProviders.
    ///
    /// Rows of harnesses that draw on no tracked quota (`.noQuotaHarness`)
    /// have no company on the quota axis and are left out; they are reported
    /// per harness and per model instead.
    public static func mergedByCompany(_ rows: [UsageProviderStat]) -> [UsageProviderStat] {
        var totals: [ToolType: (requests: Int, tokens: Int64, cost: Int64)] = [:]
        for row in rows where row.tool.isQuotaProvider {
            let representative = row.tool.coreProviderRepresentative ?? row.tool
            totals[representative, default: (0, 0, 0)].requests += row.requests
            totals[representative, default: (0, 0, 0)].tokens += row.totalTokens
            totals[representative, default: (0, 0, 0)].cost += row.costMicros
        }
        return totals.map { tool, total in
            UsageProviderStat(
                tool: tool,
                requests: total.requests,
                totalTokens: total.tokens,
                costMicros: total.cost
            )
        }.sorted {
            $0.totalTokens == $1.totalTokens
                ? $0.tool.vendorName < $1.tool.vendorName
                : $0.totalTokens > $1.totalTokens
        }
    }


}

/// Totals for one local harness — the unit every usage / cost surface groups
/// by. Never mixed with `UsageProviderStat` in the same list: that one speaks
/// the quota hierarchy's company level, this one speaks harnesses.
public struct UsageHarnessStat: Sendable, Equatable, Identifiable {
    public let harness: Harness
    public let requests: Int
    public let totalTokens: Int64
    public let costMicros: Int64

    public var id: Harness { harness }

    public init(harness: Harness, requests: Int, totalTokens: Int64, costMicros: Int64) {
        self.harness = harness
        self.requests = requests
        self.totalTokens = totalTokens
        self.costMicros = costMicros
    }

    /// Fold the ledger's raw `(tool, harness)` groups into one row per
    /// harness, heaviest first.
    ///
    /// The merge is real work, not a formality: a ledger migrated from before
    /// the harness dimension existed can hold both a backfilled group and a
    /// freshly stamped one for the same harness, and rows for one harness can
    /// arrive under more than one group key while a re-scan is in flight.
    public static func mergedByHarness(_ rows: [UsageHarnessStat]) -> [UsageHarnessStat] {
        var totals: [Harness: (requests: Int, tokens: Int64, cost: Int64)] = [:]
        for row in rows {
            totals[row.harness, default: (0, 0, 0)].requests += row.requests
            totals[row.harness, default: (0, 0, 0)].tokens += row.totalTokens
            totals[row.harness, default: (0, 0, 0)].cost += row.costMicros
        }
        return totals.map { harness, total in
            UsageHarnessStat(
                harness: harness,
                requests: total.requests,
                totalTokens: total.tokens,
                costMicros: total.cost
            )
        }.sorted {
            $0.totalTokens == $1.totalTokens
                ? $0.harness.displayName < $1.harness.displayName
                : $0.totalTokens > $1.totalTokens
        }
    }
}

public struct UsageModelStat: Sendable, Equatable, Identifiable {
    public let model: String
    public let requests: Int
    public let totalTokens: Int64
    public let costMicros: Int64
    /// Integer micro-USD, half-up rounded. Zero when `requests == 0`.
    public let avgCostMicrosPerRequest: Int64

    public var id: String { model }

    public init(
        model: String,
        requests: Int,
        totalTokens: Int64,
        costMicros: Int64,
        avgCostMicrosPerRequest: Int64
    ) {
        self.model = model
        self.requests = requests
        self.totalTokens = totalTokens
        self.costMicros = costMicros
        self.avgCostMicrosPerRequest = avgCostMicrosPerRequest
    }

    /// Half-up integer average, kept out of `Double` so a long tail of
    /// cheap requests can't drift the reported per-request cost.
    public static func averageMicros(total: Int64, requests: Int) -> Int64 {
        guard requests > 0 else { return 0 }
        let count = Int64(requests)
        if total >= 0 { return (total + count / 2) / count }
        return -((-total + count / 2) / count)
    }
}

/// Request-level usage attributed to one local project directory.
///
/// This dimension is intentionally path-backed: `name` is presentation only,
/// while `id` remains the normalized absolute path so two repositories with
/// the same last component never collapse into one row.
public struct UsageProjectStat: Sendable, Equatable, Identifiable {
    public let path: String
    public let requests: Int
    public let totalTokens: Int64
    public let costMicros: Int64

    public var id: String { path }
    public var name: String { UsageProjectIdentity.displayName(for: path) }

    public init(path: String, requests: Int, totalTokens: Int64, costMicros: Int64) {
        self.path = path
        self.requests = requests
        self.totalTokens = totalTokens
        self.costMicros = costMicros
    }
}

/// How much one (tool, day, model) slice of the usage ledger moved when the
/// ledger repriced itself for a new pricing table. `day` is the ledger's
/// local `yyyy-MM-dd` key, the same one `CostHistoryStore` uses.
public struct PricingRevisionCostChange: Equatable, Sendable {
    public let tool: ToolType
    public let day: String
    public let model: String
    public let deltaUSD: Double

    /// Portion of deltaUSD owned by reversible desktop receipts.
    public let grokDesktopDeltaUSD: Double

    public init(tool: ToolType, day: String, model: String, deltaUSD: Double, grokDesktopDeltaUSD: Double = 0) {
        self.grokDesktopDeltaUSD = grokDesktopDeltaUSD
        self.tool = tool
        self.day = day
        self.model = model
        self.deltaUSD = deltaUSD
    }
}
