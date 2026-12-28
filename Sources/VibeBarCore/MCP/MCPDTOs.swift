import Foundation

/// Codable projections of the Core types the MCP tools answer with.
///
/// Most of those types are deliberately not `Codable` (`UsageQueryFilter`,
/// `UsageSummaryMetrics`, `SessionSummaryPage`, the pricing rows), and the
/// ones that are encode a persistence shape rather than a wire shape. Keeping
/// a projection layer here means the on-disk formats stay free to change
/// without breaking an agent's parsing, and it is the one place that decides
/// what an agent is allowed to see.
///
/// **Field style is camelCase, everywhere, and it is pinned by
/// `MCPDTOEncodingTests`.** Money is reported twice — exact `costMicros`
/// (Int64 micro-USD, what the ledger actually stores) and a rounded `costUSD`
/// for display — so an agent never has to guess at the unit.
/// Emails are masked through `EmailMasker`; nothing here can carry a cookie,
/// a token, or an organization id.

// MARK: - Shared

public enum MCPMoney {
    /// Micro-USD → USD, rounded to cents. The micros stay alongside it for
    /// anything that needs to add totals up without drift.
    public static func usd(_ micros: Int64) -> Double {
        (Double(micros) / 1_000_000.0 * 100).rounded() / 100
    }
}

public struct MCPRangeDTO: Codable, Equatable, Sendable {
    public let from: Date
    public let to: Date

    public init(from: Date, to: Date) {
        self.from = from
        self.to = to
    }
}

// MARK: - quota.get

public struct MCPQuotaForecastDTO: Codable, Equatable, Sendable {
    public let verdict: String
    public let confidence: String
    public let currentUsedPercent: Double
    public let projectedUsedPercent: Double
    public let projectedUsedLowerPercent: Double
    public let projectedUsedUpperPercent: Double
    public let runOutAt: Date?

    public init(
        verdict: String,
        confidence: String,
        currentUsedPercent: Double,
        projectedUsedPercent: Double,
        projectedUsedLowerPercent: Double,
        projectedUsedUpperPercent: Double,
        runOutAt: Date?
    ) {
        self.verdict = verdict
        self.confidence = confidence
        self.currentUsedPercent = currentUsedPercent
        self.projectedUsedPercent = projectedUsedPercent
        self.projectedUsedLowerPercent = projectedUsedLowerPercent
        self.projectedUsedUpperPercent = projectedUsedUpperPercent
        self.runOutAt = runOutAt
    }
}

public struct MCPQuotaBucketDTO: Codable, Equatable, Sendable {
    public var resetConfidence: String?
    public var resetObservationGap: Bool?
    public let id: String
    public let title: String
    public let shortLabel: String
    public let groupTitle: String?
    public let usedPercent: Double?
    public let remainingPercent: Double?
    public let resetAt: Date?
    public let windowSeconds: Int?
    public let forecast: MCPQuotaForecastDTO?
    public let quantity: MCPQuotaQuantityDTO?
    /// How the used percent splits by product, when the provider reports
    /// it (Grok's X Subscription pool). Shares sum to `usedPercent`; they
    /// are not allowances and carry no remaining value or forecast.
    public let shares: [MCPQuotaShareDTO]?
    /// `true` when the window has not started: Claude's and Codex's 5-hour
    /// and weekly windows begin at the account's first request. Absent
    /// otherwise. `resetAt` keeps what the provider reported (Codex quotes
    /// "a whole window from now" for a window not started).
    public let notStarted: Bool?
    /// What the whole window is estimated to hold, from this Mac's ledger.
    /// Only with `includeForecast`, and only for buckets the attribution
    /// table covers. A lower bound: other machines and the provider's own
    /// apps draw on the same pool unseen.
    public let capacityEstimate: MCPQuotaCapacityEstimateDTO?

    public init(
        id: String,
        title: String,
        shortLabel: String,
        groupTitle: String?,
        usedPercent: Double?,
        remainingPercent: Double?,
        resetAt: Date?,
        windowSeconds: Int?,
        forecast: MCPQuotaForecastDTO?,
        quantity: MCPQuotaQuantityDTO? = nil,
        shares: [MCPQuotaShareDTO]? = nil,
        notStarted: Bool? = nil,
        capacityEstimate: MCPQuotaCapacityEstimateDTO? = nil
    ) {
        self.id = id
        self.title = title
        self.shortLabel = shortLabel
        self.groupTitle = groupTitle
        self.usedPercent = usedPercent
        self.remainingPercent = remainingPercent
        self.resetAt = resetAt
        self.windowSeconds = windowSeconds
        self.forecast = forecast
        self.quantity = quantity
        self.shares = shares
        self.notStarted = notStarted == true ? true : nil
        self.capacityEstimate = capacityEstimate
    }
}

/// `buckets[].capacityEstimate`: `tokens` and `costUSD` (API list prices)
/// the whole window is estimated to hold, `basis` naming what it counts
/// (`device` or `synced`), and, when no figure is given, why
/// (`unreliableReason`: `lowUsage`, `limitReached`, `windowStartUnknown`,
/// `notStarted`, `attributionUnknown`, `ledgerCoverage`, `noAttributedUsage`,
/// `multipleAccounts`, `refilledMidWindow`, `privacyMode`, `ledgerUnavailable`).
public struct MCPQuotaCapacityEstimateDTO: Codable, Equatable, Sendable {
    public let tokens: Int64?
    public let costUSD: Double?
    public let basis: String
    public let includesUnverifiedWriterUsage: Bool?
    public let windowStart: Date?
    public let unreliableReason: String?

    public init(_ estimate: QuotaCapacityEstimate) {
        tokens = estimate.tokens
        costUSD = estimate.costUSD
        basis = estimate.usageBasis
        includesUnverifiedWriterUsage = estimate.includesUnverifiedWriterUsage ? true : nil
        windowStart = estimate.windowStart
        unreliableReason = estimate.unreliableReason?.rawValue
    }
}

public struct MCPQuotaShareDTO: Codable, Equatable, Sendable {
    public let label: String
    public let usedPercent: Double
    public init(_ share: QuotaBucketShare) {
        label = share.label
        usedPercent = share.usedPercent
    }
}

/// One account's live quota, named on the **quota axis**: L1 `company`,
/// L2 `subProvider`, L3 bucket group / bucket. See `AGENTS.md` § 7.1.
public struct MCPQuotaSourceDTO: Codable, Equatable, Sendable {
    public let device: DeviceSyncOrigin
    public let fetchedAt: Date

    public init(device: DeviceSyncOrigin, fetchedAt: Date) {
        self.device = device
        self.fetchedAt = fetchedAt
    }
}

public struct MCPQuotaAccountDTO: Codable, Equatable, Sendable {
    public let accountId: String
    public let tool: String
    public let company: String
    public let subProvider: String
    public let plan: String?
    /// Masked through `EmailMasker` — never the raw mailbox.
    public let email: String?
    public let buckets: [MCPQuotaBucketDTO]
    public let queriedAt: Date?
    public let source: MCPQuotaSourceDTO?
    public let lastUpdated: Date?
    public let lastAttempted: Date?
    public let inFlight: Bool
    public let error: String?
    public let chatAllowance: MCPChatAllowanceDTO?
    public let ollamaCredits: MCPOllamaCreditUsageDTO?
    /// Claude's prepaid wallet. Present for every Claude account this Mac
    /// holds, `unread` included; absent for other providers and for accounts
    /// only another device reads.
    public let prepaidCredits: MCPPrepaidCreditsDTO?
    /// Manual usage-limit resets the account can still spend. Absent when
    /// the provider has no such credits or its source did not report them.
    public let resetCredits: MCPResetCreditsDTO?
    /// ChatGPT Agentic: Codex use by feature, surface and model, from
    /// chatgpt.com's per-calendar-day analytics. Absent when not read.
    public let usageBreakdown: MCPUsageBreakdownDTO?

    public init(
        accountId: String,
        tool: String,
        company: String,
        subProvider: String,
        plan: String?,
        email: String?,
        buckets: [MCPQuotaBucketDTO],
        queriedAt: Date?,
        lastUpdated: Date?,
        lastAttempted: Date?,
        inFlight: Bool,
        error: String?,
        chatAllowance: MCPChatAllowanceDTO? = nil,
        ollamaCredits: MCPOllamaCreditUsageDTO? = nil,
        prepaidCredits: MCPPrepaidCreditsDTO? = nil,
        resetCredits: MCPResetCreditsDTO? = nil,
        usageBreakdown: MCPUsageBreakdownDTO? = nil,
        source: MCPQuotaSourceDTO? = nil
    ) {
        self.accountId = accountId
        self.tool = tool
        self.company = company
        self.subProvider = subProvider
        self.plan = plan
        self.email = email
        self.buckets = buckets
        self.queriedAt = queriedAt
        self.source = source
        self.lastUpdated = lastUpdated
        self.lastAttempted = lastAttempted
        self.inFlight = inFlight
        self.error = error
        self.chatAllowance = chatAllowance
        self.ollamaCredits = ollamaCredits
        self.prepaidCredits = prepaidCredits
        self.resetCredits = resetCredits
        self.usageBreakdown = usageBreakdown
    }
}

/// `accounts[].usageBreakdown`. Values are the service's per-day numbers in
/// `units` (models: `modelUnits`, usually `credits`); `share` is a row's part
/// of its dimension, 0…1. Days are UTC calendar days, so `currentWindow`
/// (the weekly window's days so far) is day-granular: its first day can hold
/// the end of the previous window. `isStale` marks a kept copy after a
/// failed or overdue read.
public struct MCPUsageBreakdownDTO: Codable, Equatable, Sendable {
    public struct Row: Codable, Equatable, Sendable {
        public let label: String
        public let value: Double
        public let share: Double
        /// The service's raw keys folded into the row.
        public let sources: [String]

        init(_ row: QuotaUsageBreakdown.Row) {
            label = row.label
            value = row.value
            share = row.fraction
            sources = row.members
        }
    }

    public struct Period: Codable, Equatable, Sendable {
        /// `currentWindow` or `lastDays`.
        public let kind: String
        public let bucketId: String?
        public let windowStart: Date?
        public let firstDay: String
        public let lastDay: String
        public let days: Int
        public let total: Double
        public let byFeature: [Row]
        public let bySurface: [Row]
        public let byModel: [Row]
        public let modelUnits: String?

        init(_ period: QuotaUsageBreakdown.Period) {
            kind = period.kind.rawValue
            bucketId = period.bucketId
            windowStart = period.windowStart
            firstDay = period.firstDay
            lastDay = period.lastDay
            days = period.dayCount
            total = period.total
            byFeature = period.features.map(Row.init)
            bySurface = period.surfaces.map(Row.init)
            byModel = period.models.map(Row.init)
            modelUnits = period.modelUnits
        }
    }

    public let source: String
    public let units: String?
    public let dayBoundary: String
    public let fetchedAt: Date
    public let isStale: Bool
    public let currentWindow: Period?
    public let last7Days: Period?
    public let last30Days: Period?

    public init(_ breakdown: QuotaUsageBreakdown) {
        source = "chatgpt.com daily-token-usage-breakdown"
        units = breakdown.units
        dayBoundary = "UTC"
        fetchedAt = breakdown.fetchedAt
        isStale = breakdown.isStale
        currentWindow = breakdown.currentWindow.map(Period.init)
        last7Days = breakdown.last7Days.map(Period.init)
        last30Days = breakdown.last30Days.map(Period.init)
    }
}

/// Reset credits (Codex, Claude, Grok): how many are left and, per credit,
/// when it lapses and which of this account's `buckets[].id` it clears.
/// `credits` can be shorter than `availableCount` when a provider reports a
/// count without every expiry; `clears` is empty when it does not say.
/// Provider grant ids are never emitted.
public struct MCPResetCreditsDTO: Codable, Equatable, Sendable {
    public struct Credit: Codable, Equatable, Sendable {
        public let expiresAt: Date
        public let clears: [String]
    }

    public let availableCount: Int
    public let nextExpiresAt: Date?
    public let credits: [Credit]

    init(_ credits: ResetCredits) {
        availableCount = credits.availableCount
        let spendable = credits.availableCount > 0 ? credits.spendable : []
        self.credits = spendable.map { Credit(expiresAt: $0.expiresAt, clears: $0.clears) }
        nextExpiresAt = spendable.map(\.expiresAt).min()
    }
}

/// Dollar-denominated credit figures reported by Ollama's settings page.
public struct MCPOllamaCreditUsageDTO: Codable, Equatable, Sendable {
    public let balanceUSD: Double?
    public let monthlyUsedUSD: Double?
    public let refillText: String?

    init(_ credits: OllamaCreditUsage) {
        balanceUSD = credits.balanceUSD
        monthlyUsedUSD = credits.monthlyUsedUSD
        refillText = credits.refillText
    }
}

/// Claude's prepaid credit wallet. `state` is `available` (with
/// `balanceUSD`), `empty` (read, nothing in it) or `unread`. Unread is not
/// zero: it carries `unreadReason` (`notRequested`, `timedOut`, `network`,
/// `http` with `httpStatus`, `unrecognized`) and, when an earlier refresh did
/// read the wallet, that reading in `lastReading` under its own time.
public struct MCPPrepaidCreditsDTO: Codable, Equatable, Sendable {
    public struct Reading: Codable, Equatable, Sendable {
        public let state: String
        public let balanceUSD: Double?
        public let readAt: Date
    }

    public let state: String
    public let balanceUSD: Double?
    public let readAt: Date?
    public let unreadReason: String?
    public let httpStatus: Int?
    public let lastReading: Reading?

    /// Nil unless `quota` is a Claude account. An account with no recorded
    /// wallet and one whose refresh never asked are both `notRequested`.
    /// `includeAmounts: false` (privacy mode) keeps the states only.
    init?(_ quota: AccountQuota, includeAmounts: Bool) {
        guard quota.tool == .claude else { return nil }
        var credits = PrepaidCredits.unread(.notRequested)
        if case let .claude(prepaid, _) = quota.providerExtras?.subscriptionCredits { credits = prepaid }
        // The extras' own time: a synced overlay moves `queriedAt` to the
        // peer's reading, which never included this wallet.
        let reading = credits.lastReading(readAt: quota.providerExtras?.updatedAt ?? quota.queriedAt).map {
            Reading(state: $0.usd > 0 ? "available" : "empty",
                    balanceUSD: includeAmounts && $0.usd > 0 ? $0.usd : nil, readAt: $0.readAt)
        }
        if case .unread(let reason, _) = credits {
            state = "unread"
            balanceUSD = nil
            readAt = nil
            unreadReason = reason.code
            httpStatus = reason.httpStatus
            lastReading = reading
        } else {
            state = reading?.state ?? "empty"
            balanceUSD = reading?.balanceUSD
            readAt = reading?.readAt
            unreadReason = nil
            httpStatus = nil
            lastReading = nil
        }
    }
}

public struct MCPQuotaSnapshotDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let accounts: [MCPQuotaAccountDTO]

    public init(generatedAt: Date, accounts: [MCPQuotaAccountDTO]) {
        self.generatedAt = generatedAt
        self.accounts = accounts
    }
}

extension MCPQuotaForecastDTO {
    public init(forecast: QuotaPaceForecast) {
        self.init(
            verdict: forecast.verdict.rawValue,
            confidence: forecast.confidence.rawValue,
            currentUsedPercent: forecast.currentUsedPercent,
            projectedUsedPercent: forecast.projectedUsedPercent,
            projectedUsedLowerPercent: forecast.projectedUsedLowerPercent,
            projectedUsedUpperPercent: forecast.projectedUsedUpperPercent,
            runOutAt: forecast.runOutAt
        )
    }
}

extension MCPQuotaBucketDTO {
    public init(bucket: QuotaBucket, forecast: QuotaPaceForecast?, capacity: QuotaCapacityEstimate? = nil) {
        self.init(
            id: bucket.id,
            title: bucket.title,
            shortLabel: bucket.shortLabel,
            groupTitle: bucket.groupTitle,
            usedPercent: bucket.hasPercentage ? bucket.usedPercent : nil,
            remainingPercent: bucket.hasPercentage ? bucket.remainingPercent : nil,
            resetAt: bucket.resetAt,
            windowSeconds: bucket.rawWindowSeconds,
            forecast: bucket.supportsForecast ? forecast.map(MCPQuotaForecastDTO.init(forecast:)) : nil,
            quantity: bucket.quantity.map(MCPQuotaQuantityDTO.init),
            shares: bucket.hasPercentage ? bucket.shares?.map(MCPQuotaShareDTO.init) : nil,
            notStarted: bucket.notStarted ? true : nil,
            capacityEstimate: capacity.map(MCPQuotaCapacityEstimateDTO.init)
        )
    }
}

extension MCPQuotaAccountDTO {
    /// Project one cached account, keyed by bucket id for the optional
    /// forecasts. This is the only place a quota reaches the wire, so it is
    /// also the only place the email has to be masked.
    public init(
        quota: AccountQuota,
        lastUpdated: Date?,
        lastAttempted: Date?,
        inFlight: Bool,
        error: QuotaError?,
        forecastsByBucketID: [String: QuotaPaceForecast] = [:],
        capacityByBucketID: [String: QuotaCapacityEstimate] = [:],
        boundaries: [String: SubscriptionWindowSample] = [:],
        includeCreditAmounts: Bool = true,
        capacityPrivacyMode: Bool = false,
        source: MCPQuotaSourceDTO? = nil
    ) {
        self.init(
            accountId: quota.accountId,
            tool: quota.tool.rawValue,
            company: quota.tool.vendorName,
            subProvider: XSubscriptionPolicy.subProviderName(for: quota),
            plan: quota.plan,
            email: quota.email.map(EmailMasker.mask),
            buckets: quota.buckets.map { bucket in
                let capacity: QuotaCapacityEstimate?
                if capacityPrivacyMode {
                    let attribution = QuotaCapacityAttributionTable.attribution(tool: quota.tool, bucketId: bucket.id)
                    capacity = attribution.map { _ in .unreliable(.privacyMode, usedPercent: bucket.usedPercent) }
                } else {
                    capacity = capacityByBucketID[bucket.id]
                }
                var dto = MCPQuotaBucketDTO(bucket: bucket, forecast: forecastsByBucketID[bucket.id], capacity: capacity)
                if let boundary = boundaries[bucket.id] {
                    dto.resetConfidence = boundary.isStableCycle ? "stable" : "tentative"
                    dto.resetObservationGap = boundary.hasObservationGap
                }
                return dto
            },
            queriedAt: quota.queriedAt,
            lastUpdated: lastUpdated,
            lastAttempted: lastAttempted,
            inFlight: inFlight,
            error: error?.agentFacingMessage,
            chatAllowance: quota.chatGPTChat.map(MCPChatAllowanceDTO.init),
            ollamaCredits: quota.ollamaCredits.map(MCPOllamaCreditUsageDTO.init),
            prepaidCredits: MCPPrepaidCreditsDTO(quota, includeAmounts: includeCreditAmounts),
            resetCredits: quota.resetCredits.map(MCPResetCreditsDTO.init),
            usageBreakdown: quota.usageBreakdown.map(MCPUsageBreakdownDTO.init),
            source: source
        )
    }
}

// MARK: - quota.refresh

public struct MCPRefreshResultDTO: Codable, Equatable, Sendable {
    public let triggered: Bool
    /// `stale-only` or `forced` — which scheduler path ran.
    public let mode: String
    public let message: String

    public init(triggered: Bool, mode: String, message: String) {
        self.triggered = triggered
        self.mode = mode
        self.message = message
    }
}

// MARK: - usage.summary

public struct MCPUsageFiltersDTO: Codable, Equatable, Sendable {
    public let tools: [String]?
    public let harnesses: [String]?
    public let models: [String]?
    public let statuses: [String]?

    public init(tools: [String]?, harnesses: [String]?, models: [String]?, statuses: [String]? = nil) {
        self.tools = tools
        self.harnesses = harnesses
        self.models = models
        self.statuses = statuses
    }
}

/// One `groupBy` row. `key` is the machine value to filter by next
/// (`claudeCode`, `claude`, a raw model id); `label` is what a human reads.
public struct MCPUsageGroupRowDTO: Codable, Equatable, Sendable {
    public let key: String
    public let label: String
    /// L1 company, present for harness and provider rows. Never for models.
    public let company: String?
    public let requests: Int
    public let totalTokens: Int64
    public let costMicros: Int64
    public let costUSD: Double

    public init(key: String, label: String, company: String?, requests: Int, totalTokens: Int64, costMicros: Int64) {
        self.key = key
        self.label = label
        self.company = company
        self.requests = requests
        self.totalTokens = totalTokens
        self.costMicros = costMicros
        self.costUSD = MCPMoney.usd(costMicros)
    }
}

public struct MCPUsageSummaryDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let range: MCPRangeDTO
    public let filters: MCPUsageFiltersDTO
    public let requests: Int
    /// Requests whose model had no usable price. They add `0` to the cost, so
    /// a non-zero count here means the total is a floor, not a total.
    public let unpricedRequests: Int
    /// Requests the harness logged as failed. Never part of `requests` or
    /// of any token or cost figure; filter by `statuses: ['failed']` to list
    /// them.
    public let failedRequests: Int
    public let costMicros: Int64?
    public let costUSD: Double?
    public let freshInputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheCreationTokens: Int64
    public let totalTokens: Int64
    public let unattributedTokens: Int64?
    public let cacheHitRate: Double?
    public let groupBy: String?
    public let rows: [MCPUsageGroupRowDTO]?

    public let devices: [String]?

    public init(
        generatedAt: Date,
        range: MCPRangeDTO,
        filters: MCPUsageFiltersDTO,
        metrics: UsageSummaryMetrics,
        groupBy: String?,
        rows: [MCPUsageGroupRowDTO]?, devices: [String]? = nil
    ) {
        self.devices = devices
        self.generatedAt = generatedAt
        self.range = range
        self.filters = filters
        self.requests = metrics.requests
        self.unpricedRequests = metrics.unpricedRequests
        self.failedRequests = metrics.failedRequests
        self.costMicros = metrics.costMicros
        self.costUSD = metrics.costMicros.map(MCPMoney.usd)
        self.freshInputTokens = metrics.freshInput
        self.outputTokens = metrics.output
        self.cacheReadTokens = metrics.cacheRead
        self.cacheCreationTokens = metrics.cacheCreation
        self.totalTokens = metrics.realTotalTokens
        self.unattributedTokens = metrics.unattributedTokens > 0 ? metrics.unattributedTokens : nil
        self.cacheHitRate = metrics.cacheHitRate
        self.groupBy = groupBy
        self.rows = rows
    }
}

// MARK: - usage.trend

public struct MCPUsageTrendPointDTO: Codable, Equatable, Sendable {
    public let bucketStart: Date
    public let freshInputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheCreationTokens: Int64
    public let totalTokens: Int64
    public let unattributedTokens: Int64?
    public let costMicros: Int64
    public let costUSD: Double

    public init(point: UsageTrendPoint) {
        self.bucketStart = point.bucketStart
        self.freshInputTokens = point.freshInput
        self.outputTokens = point.output
        self.cacheReadTokens = point.cacheRead
        self.cacheCreationTokens = point.cacheCreation
        self.totalTokens = point.totalTokens
        self.unattributedTokens = point.unattributedTokens > 0 ? point.unattributedTokens : nil
        self.costMicros = point.costMicros
        self.costUSD = MCPMoney.usd(point.costMicros)
    }
}

public struct MCPUsageTrendDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let range: MCPRangeDTO
    public let filters: MCPUsageFiltersDTO
    /// The bucket the ledger actually used. An hourly request over a range
    /// older than the detail window resolves down to `day`, so this can
    /// differ from what was asked for.
    public let bucket: String
    public let points: [MCPUsageTrendPointDTO]

    public let devices: [String]?

    public init(
        generatedAt: Date,
        range: MCPRangeDTO,
        filters: MCPUsageFiltersDTO,
        series: UsageTrendSeries, devices: [String]? = nil
    ) {
        self.devices = devices
        self.generatedAt = generatedAt
        self.range = range
        self.filters = filters
        self.bucket = series.bucket.rawValue
        self.points = series.points.map(MCPUsageTrendPointDTO.init(point:))
    }
}

// MARK: - usage.requests

public struct MCPUsageRequestRowDTO: Codable, Equatable, Sendable {
    public let id: Int64
    public let date: Date
    /// Quota-axis tool the request is billed against.
    public let tool: String
    /// Usage-axis producer — the CLI or app that made the request.
    public let harness: String
    public let harnessName: String
    public let model: String
    public let freshInputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheCreationTokens: Int64
    public let totalTokens: Int64
    public let costMicros: Int64?
    public let costUSD: Double?
    public let serviceTier: String?
    public let sessionId: String?
    /// Request sent to last content block written, from the local log's own
    /// timestamps. Absent where the harness's log carries no timing.
    public let durationMs: Int64?
    /// Request sent to first content block written: an upper bound on the
    /// time to first token, since logs write a block once it is complete.
    public let firstTokenMs: Int64?
    /// `outputTokens / durationMs`, absent below 500 ms or without output.
    public let outputTokensPerSecond: Double?
    /// `succeeded` / `failed` when the harness's log says how the request
    /// ended; absent when it does not.
    public let status: String?
    public let deviceId: String?

    public init(row: UsageRequestRow) {
        self.status = row.status?.rawValue
        self.deviceId = row.deviceID
        self.id = row.id
        self.date = row.date
        self.tool = row.tool.rawValue
        self.harness = row.harness.rawValue
        self.harnessName = row.harness.displayName
        self.model = row.model
        self.freshInputTokens = row.freshInput
        self.outputTokens = row.output
        self.cacheReadTokens = row.cacheRead
        self.cacheCreationTokens = row.cacheCreation
        self.totalTokens = row.totalTokens
        self.costMicros = row.costMicros
        self.costUSD = row.costMicros.map(MCPMoney.usd)
        self.serviceTier = row.serviceTier
        self.sessionId = row.sessionId
        self.durationMs = row.durationMs
        self.firstTokenMs = row.firstTokenMs
        self.outputTokensPerSecond = row.outputTokensPerSecond.map { ($0 * 10).rounded() / 10 }
    }
}

public struct MCPUsageRequestsDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let range: MCPRangeDTO
    public let filters: MCPUsageFiltersDTO
    public let rows: [MCPUsageRequestRowDTO]
    public let totalCount: Int?
    public let pageSize: Int
    /// Opaque. Pass it back as `cursor` for the next page; absent means the
    /// sequence ended.
    public let nextCursor: String?

    public let devices: [String]?

    public init(
        generatedAt: Date,
        range: MCPRangeDTO,
        filters: MCPUsageFiltersDTO,
        page: UsageRequestPage, devices: [String]? = nil
    ) {
        self.devices = devices
        self.generatedAt = generatedAt
        self.range = range
        self.filters = filters
        self.rows = page.rows.map(MCPUsageRequestRowDTO.init(row:))
        self.totalCount = page.totalCount
        self.pageSize = page.pageSize
        self.nextCursor = page.nextCursor.map(MCPCursorCoding.encode)
    }
}

/// The ledger's keyset cursor as one opaque string.
///
/// Agents copy this value between calls; making its two integers visible
/// would invite hand-editing, and a hand-edited cursor silently skips or
/// repeats rows rather than failing.
public enum MCPCursorCoding {
    public static func encode(_ cursor: UsageRequestCursor) -> String {
        Data("\(cursor.ts).\(cursor.id)".utf8).base64EncodedString()
    }

    public static func decode(_ raw: String) -> UsageRequestCursor? {
        guard let data = Data(base64Encoded: raw) else { return nil }
        let parts = String(decoding: data, as: UTF8.self).split(separator: ".")
        guard parts.count == 2,
              let ts = Int64(parts[0]),
              let id = Int64(parts[1])
        else { return nil }
        return UsageRequestCursor(ts: ts, id: id)
    }
}

// MARK: - cost.snapshot

public struct MCPCostWindowDTO: Codable, Equatable, Sendable {
    public let costUSD: Double
    public let tokens: Int
    public let requests: Int

    public init(costUSD: Double, tokens: Int, requests: Int) {
        self.costUSD = costUSD
        self.tokens = tokens
        self.requests = requests
    }
}

public struct MCPCostToolSnapshotDTO: Codable, Equatable, Sendable {
    public let tool: String
    public let company: String
    public let subProvider: String
    public let today: MCPCostWindowDTO
    public let last7d: MCPCostWindowDTO
    public let last30d: MCPCostWindowDTO
    public let allTime: MCPCostWindowDTO
    public let jsonlFilesFound: Int
    public let updatedAt: Date

    public init(snapshot: CostSnapshot) {
        self.tool = snapshot.tool.rawValue
        self.company = snapshot.tool.vendorName
        self.subProvider = snapshot.tool.quotaSubProviderName()
        self.today = MCPCostWindowDTO(
            costUSD: snapshot.todayCostUSD,
            tokens: snapshot.todayTokens,
            requests: snapshot.todayRequests
        )
        self.last7d = MCPCostWindowDTO(
            costUSD: snapshot.last7DaysCostUSD,
            tokens: snapshot.last7DaysTokens,
            requests: snapshot.last7DaysRequests
        )
        self.last30d = MCPCostWindowDTO(
            costUSD: snapshot.last30DaysCostUSD,
            tokens: snapshot.last30DaysTokens,
            requests: snapshot.last30DaysRequests
        )
        self.allTime = MCPCostWindowDTO(
            costUSD: snapshot.allTimeCostUSD,
            tokens: snapshot.allTimeTokens,
            requests: snapshot.allTimeRequests
        )
        self.jsonlFilesFound = snapshot.jsonlFilesFound
        self.updatedAt = snapshot.updatedAt
    }
}

public struct MCPCostSnapshotsDTO: Codable, Equatable, Sendable {
    public let issue: UsageHistoryIssue?
    public let updating: Bool?
    public let generatedAt: Date
    /// True when Settings → Cost Data → Privacy mode is on. Every window is
    /// then empty by design, not because nothing was spent.
    public let privacyModeEnabled: Bool
    public let tools: [MCPCostToolSnapshotDTO]

    public let devices: [String]?

    public init(generatedAt: Date, privacyModeEnabled: Bool, tools: [MCPCostToolSnapshotDTO], devices: [String]? = nil,
                issue: UsageHistoryIssue? = nil, updating: Bool? = nil) {
        self.issue = issue
        self.updating = updating
        self.devices = devices
        self.generatedAt = generatedAt
        self.privacyModeEnabled = privacyModeEnabled
        self.tools = tools
    }
}

// MARK: - cost.history

public struct MCPCostHistoryPointDTO: Codable, Equatable, Sendable {
    public let date: Date
    public let costUSD: Double
    public let totalTokens: Int

    public init(point: DailyCostPoint) {
        self.date = point.date
        self.costUSD = point.costUSD
        self.totalTokens = point.totalTokens
    }
}

public struct MCPCostHistoryDTO: Codable, Equatable, Sendable {
    public let updating: Bool?
    public let issue: UsageHistoryIssue?
    public let tool: String
    public let timeframe: String
    public let updatedAt: Date
    public let days: [MCPCostHistoryPointDTO]

    public let devices: [String]?

    public init(timeframe: String, history: CostHistory, devices: [String]? = nil) {
        self.devices = devices
        self.updating = history.updating
        self.issue = history.issue
        self.tool = history.tool.rawValue
        self.timeframe = timeframe
        self.updatedAt = history.updatedAt
        self.days = history.days.map(MCPCostHistoryPointDTO.init(point:))
    }
}

// MARK: - sessions.*

public struct MCPSessionDeviceDTO: Codable, Equatable, Sendable {
    public let id: String
    public let name: String?
}

public struct MCPSessionSummaryDTO: Codable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    /// The on-disk store the session came from.
    public let provider: String
    /// Usage-axis label — what the Sessions page shows on the row.
    public let harness: String
    public let harnessName: String
    public let title: String?
    public let summary: String?
    public let projectDir: String?
    /// Raw vendor model id as the log spelled it. `nil` when the log never
    /// recorded one — never inferred from the provider's usual model.
    public let model: String?
    public let createdAt: Date?
    public let lastActiveAt: Date?
    public let messageCount: Int?
    public let sizeBytes: Int64
    public let sourcePath: String
    public let device: MCPSessionDeviceDTO?
    public let location: String?
    public let totalTokens: Int64?
    public let hasTranscript: Bool?
    /// Search only: the matched excerpt, with `<b>` markers around the hit.
    public let snippet: String?
    public let matchedSeq: Int?
    /// Search only: set when the text matched inside one of this session's
    /// Auto Reviews rather than in the session itself. The review is its own
    /// log — read the match with `sessions.transcript` on `matchedReview.id`
    /// around `matchedReview.matchedSeq`; this row's `matchedSeq` is absent.
    public let matchedReview: MCPSessionReviewMatchDTO?

    public init(
        summary: SessionSummary,
        snippet: String? = nil,
        matchedSeq: Int? = nil,
        matchedReview: MCPSessionReviewMatchDTO? = nil,
        syncedRow: DeviceSyncSessionRow? = nil
    ) {
        self.id = summary.id
        self.sessionId = summary.sessionID
        self.provider = summary.provider.rawValue
        self.harness = summary.effectiveHarness.rawValue
        self.harnessName = summary.effectiveHarness.displayName
        self.title = summary.title
        self.summary = summary.summary
        self.projectDir = summary.projectDir
        self.model = summary.model
        self.createdAt = summary.createdAt
        self.lastActiveAt = summary.lastActiveAt
        self.messageCount = summary.hasKnownMessageCount ? summary.messageCount : nil
        self.sizeBytes = summary.sizeBytes
        self.sourcePath = syncedRow?.isRemote == true ? "" : summary.sourcePath
        self.device = syncedRow.map { MCPSessionDeviceDTO(id: $0.source.deviceID, name: $0.source.deviceName) }
        self.location = syncedRow.map { $0.isRemote ? "remote" : "local" }
        self.totalTokens = syncedRow?.totalTokens
        self.hasTranscript = syncedRow?.hasTranscript
        self.snippet = snippet
        self.matchedSeq = matchedSeq
        self.matchedReview = matchedReview
    }
}

/// One Codex Auto Review, named well enough to read it with
/// `sessions.transcript`. Reviews are never rows of `sessions.list` or
/// `sessions.search`; they are reached through the session they reviewed.
public struct MCPSessionReviewRefDTO: Codable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let createdAt: Date?
    public let lastActiveAt: Date?
    public let sizeBytes: Int64

    public init(review: SessionSummary) {
        self.id = review.id
        self.sessionId = review.sessionID
        self.createdAt = review.createdAt
        self.lastActiveAt = review.lastActiveAt
        self.sizeBytes = review.sizeBytes
    }
}

/// Where a search hit matched, when that was inside an Auto Review.
public struct MCPSessionReviewMatchDTO: Codable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    /// Message index inside the review — pass it as `around` together with
    /// this `id`.
    public let matchedSeq: Int?

    public init(review: SessionSummary, matchedSeq: Int?) {
        self.id = review.id
        self.sessionId = review.sessionID
        self.matchedSeq = matchedSeq
    }
}

public struct MCPSessionListDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let sessions: [MCPSessionSummaryDTO]
    /// Total matching the filter, for `sessions.list`. Absent for search,
    /// which does not count past its own limit — and absent for a list whose
    /// `to` or `models` filter the index cannot answer in SQL, because then
    /// the store's count describes a wider set than the rows returned.
    /// `hasMore` is the reliable signal in both cases.
    public let totalCount: Int?
    public let offset: Int?
    public let limit: Int
    /// True when another page exists past this one.
    public let hasMore: Bool?
    /// Set when a host-side filter stopped at its scan cap, so the answer is
    /// "the first N matches" rather than "all of them".
    public let notice: String?
    /// Guidance that only applies to this answer — how to read a hit inside
    /// an Auto Review, why a search came back empty, why `totalCount` is
    /// absent. Kept out of the tool description so it costs nothing until it
    /// is relevant. Absent when there is nothing to add.
    public let hint: String?

    public init(
        generatedAt: Date,
        sessions: [MCPSessionSummaryDTO],
        totalCount: Int?,
        offset: Int?,
        limit: Int,
        hasMore: Bool? = nil,
        notice: String? = nil,
        hint: String? = nil
    ) {
        self.generatedAt = generatedAt
        self.sessions = sessions
        self.totalCount = totalCount
        self.offset = offset
        self.limit = limit
        self.hasMore = hasMore
        self.notice = notice
        self.hint = hint
    }
}

// MARK: - sessions.transcript

public struct MCPTranscriptMessageDTO: Codable, Equatable, Sendable {
    /// Index of this message in the session, and the unit every window
    /// argument speaks: `around`, `from`, `nextFrom` and a search hit's
    /// `matchedSeq` are all this number.
    public let seq: Int
    /// `user` / `assistant` / `tool` / `system` / `other`.
    public let role: String
    public let text: String
    public let timestamp: Date?
    /// Present and true only when `text` is a prefix of what the log holds.
    public let textTruncated: Bool?
    /// UTF-8 length of the message's full text, whether or not it was cut.
    public let textBytes: Int

    public init(message: SessionMessage, textTruncated: Bool, textBytes: Int) {
        self.seq = message.seq
        self.role = message.role.rawValue
        self.text = message.text
        self.timestamp = message.timestamp
        self.textTruncated = textTruncated ? true : nil
        self.textBytes = textBytes
    }
}

public struct MCPTranscriptDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    /// Who this transcript belongs to, so a caller that started from a
    /// `sessionId` does not need a second round trip to label the answer.
    public let session: MCPSessionSummaryDTO
    public let remoteStatus: MCPRemoteTranscriptStatusDTO?
    public let remoteExcerpt: Bool?
    public let remoteCoverage: DeviceSyncTranscriptCoverage?
    public let messages: [MCPTranscriptMessageDTO]
    public let firstSeq: Int?
    public let lastSeq: Int?
    /// Messages in the whole session. Absent whenever the read stopped
    /// before the end of the log — which a bounded read usually does, since
    /// it stops as soon as it has the requested window. The count of a prefix
    /// is not the count of the log.
    public let totalMessageCount: Int?
    public let hasMore: Bool
    /// Pass back as `from` to continue. Absent when there is nothing more to
    /// read, and also when the request pointed past the readable window, so
    /// retrying the same call cannot loop.
    public let nextFrom: Int?
    public let truncated: Bool
    /// Machine-readable: `messageLimit`, `byteBudget`, `messageText`,
    /// `readCeiling`.
    public let truncationReasons: [String]
    /// One sentence to relay when something was cut.
    public let notice: String?
    /// Bytes of the log parsed to answer this, and its size on disk.
    public let bytesRead: Int64
    public let fileBytes: Int64
    /// Codex only: how many Auto Reviews this session has. The Sessions page
    /// shows them inside this transcript; here each stays its own log, read
    /// with `sessions.transcript` on its `id`, so every `seq` keeps meaning
    /// one file. Absent when there are none.
    public let autoReviewCount: Int?
    /// The oldest of those reviews, up to
    /// `SessionTranscriptResult.autoReviewListLimit`.
    public let autoReviews: [MCPSessionReviewRefDTO]?
    /// Only when the request carried `find`: whether any message matched.
    /// `false` comes with an empty window and a `notice` saying how much of
    /// the log was searched.
    public let findMatched: Bool?
    /// Only when `find` matched: the message the window is centred on. Pass it
    /// back as `findAfter` to reach the next match.
    public let matchedSeq: Int?

    public init(generatedAt: Date, result: SessionTranscriptResult) {
        let window = result.window
        self.generatedAt = generatedAt
        self.session = MCPSessionSummaryDTO(summary: result.summary, syncedRow: result.syncedRow)
        self.remoteStatus = result.remoteStatus
        self.remoteExcerpt = result.remoteExcerpt
        self.remoteCoverage = result.remoteCoverage
        self.messages = zip(
            window.messages,
            zip(window.textTruncated, window.textBytes)
        ).map { message, meta in
            MCPTranscriptMessageDTO(message: message, textTruncated: meta.0, textBytes: meta.1)
        }
        self.firstSeq = window.messages.first?.seq
        self.lastSeq = window.messages.last?.seq
        self.totalMessageCount = window.totalMessageCount
        self.hasMore = window.hasMore
        self.nextFrom = window.nextFrom
        self.truncated = window.isTruncated
        self.truncationReasons = window.reasons.map(\.rawValue)
        let coverageNotice = result.remoteCoverage.map { coverage in
            if let omitted = coverage.omittedCount {
                return "Long transcript: first \(coverage.headCount) and last \(coverage.tailCount) messages are available. \(omitted) messages in the middle are omitted."
            }
            return "The source read was bounded. Only the first \(coverage.headCount) messages are available."
        }
        let notices = [result.remoteStatus?.message, coverageNotice, window.notice { Self.megabytes($0) }].compactMap { $0 }
        self.notice = notices.isEmpty ? nil : notices.joined(separator: " ")
        self.bytesRead = window.bytesRead
        self.fileBytes = window.fileBytes
        self.autoReviewCount = result.autoReviewCount > 0 ? result.autoReviewCount : nil
        self.autoReviews = result.autoReviews.isEmpty
            ? nil
            : result.autoReviews.map(MCPSessionReviewRefDTO.init(review:))
        self.findMatched = window.find?.matched
        self.matchedSeq = window.find?.matchedSeq
    }

    /// Deliberately not `ByteCountFormatter`: this string goes into a JSON
    /// payload a model will quote, and a locale-dependent separator there is
    /// a reproducibility problem, not a nicety.
    static func megabytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        return mb >= 10
            ? "\(Int(mb.rounded())) MB"
            : String(format: "%.1f MB", mb)
    }
}

// MARK: - status.get

public struct MCPServiceStatusRowDTO: Codable, Equatable, Sendable {
    public let tool: String
    public let company: String
    /// `none` / `minor` / `major` / `critical` / `maintenance`.
    public let indicator: String
    public let description: String
    public let updatedAt: Date?
    public let isRefreshing: Bool
    public let error: String?

    public init(
        tool: String,
        company: String,
        indicator: String,
        description: String,
        updatedAt: Date?,
        isRefreshing: Bool,
        error: String?
    ) {
        self.tool = tool
        self.company = company
        self.indicator = indicator
        self.description = description
        self.updatedAt = updatedAt
        self.isRefreshing = isRefreshing
        self.error = error
    }
}

public struct MCPServiceStatusDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let lastFetched: Date?
    public let companies: [MCPServiceStatusRowDTO]
    public var cursorAccountEvents: CursorAccountEventsDiagnostic?

    public init(generatedAt: Date, lastFetched: Date?, companies: [MCPServiceStatusRowDTO]) {
        self.generatedAt = generatedAt
        self.lastFetched = lastFetched
        self.companies = companies
    }
}

// MARK: - pricing.effective

public struct MCPPricingRowDTO: Codable, Equatable, Sendable {
    public let provider: String
    public let company: String
    public let subProvider: String
    public let model: String
    public let displayLabel: String?
    public let inputPerMillion: Double
    public let outputPerMillion: Double
    public let cacheReadPerMillion: Double?
    public let cacheWritePerMillion: Double?
    public let thresholdTokens: Int?
    public let inputAboveThresholdPerMillion: Double?
    public let outputAboveThresholdPerMillion: Double?
    public let cacheReadAboveThresholdPerMillion: Double?
    public let cacheWriteAboveThresholdPerMillion: Double?
    public let fastMultiplier: Double?
    public let ultrafast: MCPPricingTierDTO?

    public init(row: EffectiveModelPricingRow) {
        self.provider = row.provider.rawValue
        self.company = row.companyName
        self.subProvider = row.subProviderName
        self.model = row.model
        self.displayLabel = row.displayLabel
        self.inputPerMillion = row.inputPerMillion
        self.outputPerMillion = row.outputPerMillion
        self.cacheReadPerMillion = row.cacheReadPerMillion
        self.cacheWritePerMillion = row.cacheWritePerMillion
        self.thresholdTokens = row.thresholdTokens
        self.inputAboveThresholdPerMillion = row.inputAboveThresholdPerMillion
        self.outputAboveThresholdPerMillion = row.outputAboveThresholdPerMillion
        self.cacheReadAboveThresholdPerMillion = row.cacheReadAboveThresholdPerMillion
        self.cacheWriteAboveThresholdPerMillion = row.cacheWriteAboveThresholdPerMillion
        self.fastMultiplier = row.fastMultiplier
        self.ultrafast = row.ultrafast.map(MCPPricingTierDTO.init)
    }
}

public struct MCPPricingTierDTO: Codable, Equatable, Sendable {
    public let inputPerMillion: Double
    public let outputPerMillion: Double
    public let cacheReadPerMillion: Double?
    public let cacheWritePerMillion: Double?
    public let thresholdTokens: Int?
    public let inputAboveThresholdPerMillion: Double?
    public let outputAboveThresholdPerMillion: Double?
    public let cacheReadAboveThresholdPerMillion: Double?
    public let cacheWriteAboveThresholdPerMillion: Double?

    public init(tier: EffectiveModelPricingTier) {
        inputPerMillion = tier.inputPerMillion; outputPerMillion = tier.outputPerMillion
        cacheReadPerMillion = tier.cacheReadPerMillion; cacheWritePerMillion = tier.cacheWritePerMillion
        thresholdTokens = tier.thresholdTokens
        inputAboveThresholdPerMillion = tier.inputAboveThresholdPerMillion
        outputAboveThresholdPerMillion = tier.outputAboveThresholdPerMillion
        cacheReadAboveThresholdPerMillion = tier.cacheReadAboveThresholdPerMillion
        cacheWriteAboveThresholdPerMillion = tier.cacheWriteAboveThresholdPerMillion
    }
}

public struct MCPPricingDTO: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let unit: String
    public let rows: [MCPPricingRowDTO]

    public init(generatedAt: Date, rows: [MCPPricingRowDTO]) {
        self.generatedAt = generatedAt
        self.unit = "USD per 1M tokens"
        self.rows = rows
    }
}

// MARK: - skills.install

public struct MCPInstalledSkillDTO: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    /// SSOT directory name — what every agent CLI sees the skill as.
    public let directory: String
    public let branch: String?
    /// Where the payload lives: `~/.agents/skills/<directory>`.
    public let path: String
    /// App key → the app-specific directory the skill was projected into.
    /// Empty does not imply invisible: some harnesses scan the shared SSOT.
    public let projectedTo: [String: String]

    public init(installed: SkillInstallOutcome.Installed) {
        self.id = installed.skill.id.rawValue
        self.name = installed.skill.name
        self.description = installed.skill.description
        self.directory = installed.skill.directory
        self.branch = installed.skill.repoBranch
        self.path = installed.path
        self.projectedTo = Dictionary(
            uniqueKeysWithValues: installed.projectedTo.map { ($0.key.rawValue, $0.value) }
        )
    }
}

public struct MCPSkippedSkillDTO: Codable, Equatable, Sendable {
    public let name: String
    public let reason: String

    public init(skipped: SkillInstallOutcome.Skipped) {
        self.name = skipped.name
        self.reason = skipped.reason
    }
}

public struct MCPSkillInstallDTO: Codable, Equatable, Sendable {
    public let source: String
    public let installed: [MCPInstalledSkillDTO]
    public let skipped: [MCPSkippedSkillDTO]
    /// A sentence the agent can repeat to the user. Built here rather than in
    /// the caller so every transport says the same thing.
    public let message: String

    public init(outcome: SkillInstallOutcome) {
        self.source = outcome.source
        self.installed = outcome.installed.map(MCPInstalledSkillDTO.init(installed:))
        self.skipped = outcome.skipped.map(MCPSkippedSkillDTO.init(skipped:))
        self.message = Self.message(for: outcome)
    }

    private static func message(for outcome: SkillInstallOutcome) -> String {
        guard let first = outcome.installed.first else {
            return "Nothing was installed from \(outcome.source)."
        }
        let names = outcome.installed.map(\.skill.name).joined(separator: ", ")
        let apps = first.projectedTo.keys.map(\.displayName).sorted()
        if apps.isEmpty {
            return "Installed \(names) into \(first.path) with no app-specific projection. "
                + "Harnesses that scan ~/.agents/skills may still discover it; use the Skills manager "
                + "to inspect effective and native state."
        }
        return "Installed \(names) into \(first.path) and projected it into "
            + "\(apps.joined(separator: ", "))."
    }
}

// MARK: - Server identity

public struct MCPServerInfo: Codable, Equatable, Sendable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

public struct MCPQuotaQuantityDTO: Codable, Equatable, Sendable {
    public let used: Int?
    public let remaining: Int?
    public let limit: Int?
    public let isEstimated: Bool
    public let coverageComplete: Bool
    public init(_ value: QuotaQuantity) {
        used = value.used; remaining = value.remaining; limit = value.limit
        isEstimated = value.isEstimated; coverageComplete = value.coverageComplete
    }
}

public struct MCPChatAllowanceDTO: Codable, Equatable, Sendable {
    public let transport: String
    public let planVerified: Bool?
    /// Present when Pro model messages are counted from the saved history.
    public let historyComplete: Bool?
    public let historyObservedFrom: Date?
    public let excludedWorkConversations: Int?
    public let unclassifiedTurns: Int?
    public let failedConversations: Int?
    public init(_ value: ChatGPTChatSummary) {
        transport = value.transport; planVerified = value.planVerified
        historyComplete = value.history?.complete; historyObservedFrom = value.history?.observedFrom
        excludedWorkConversations = value.history?.excludedWorkConversations
        unclassifiedTurns = value.history?.unclassifiedTurns; failedConversations = value.history?.failedConversations
    }
}
