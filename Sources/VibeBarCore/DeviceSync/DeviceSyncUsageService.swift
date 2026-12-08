import Foundation

public struct DeviceSyncCostContribution: Sendable, Equatable {
    public let snapshots: [String: [ToolType: CostSnapshot]]
    public let replacements: [String: Date]

    public static let empty = Self(snapshots: [:], replacements: [:])
}

public struct DeviceUsageTotals: Sendable, Equatable {
    public let today: UsageSummaryMetrics
    public let last7Days: UsageSummaryMetrics
    public let last30Days: UsageSummaryMetrics

    public init(today: UsageSummaryMetrics, last7Days: UsageSummaryMetrics, last30Days: UsageSummaryMetrics) {
        self.today = today
        self.last7Days = last7Days
        self.last30Days = last30Days
    }
}

/// Drives the local publication and the independent read projection.
/// Creating the service performs no I/O. The caller owns start/stop and
/// gates refreshes on membership and the application's privacy setting.
public actor DeviceSyncUsageService {
    private let ledger: UsageEventLedger
    private let engine: DeviceSyncEngine
    private let publisher: SyncUsagePublisher
    private let clock: @Sendable () -> Date
    private var lastLocalRevision: UInt64?
    private var merging = false
    private var lastPricing: PricingDataSet?
    private var nextResultAt: Date = .distantPast
    private var resultRevision: UInt64?
    private var totals: [String: DeviceUsageTotals] = [:]
    private var forecastActivityKey: (revision: UInt64, day: Date)?
    private var cachedForecastActivity: [ToolType: QuotaActivityContext] = [:]
    private var lastCostKey: CostKey?
    private var cachedCost: DeviceSyncCostContribution = .empty

    private struct CostKey: Equatable {
        let revision: UInt64
        let day: Date
        let probes: Set<String>
    }

    public init(ledger: UsageEventLedger, engine: DeviceSyncEngine,
                homeDirectory: String = RealHomeDirectory.path, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.ledger = ledger
        self.engine = engine
        self.clock = clock
        publisher = SyncUsagePublisher(ledger: ledger, engine: engine, homeDirectory: homeDirectory, clock: clock)
    }

    public func hasPendingPublication() async -> Bool { await publisher.hasPendingPublication() }

    public func publish(preferences: DeviceSyncPreferences = .default) async throws {
        if preferences.syncUsage {
            try await publisher.publish(excludedDirectories: preferences.excludedDirectories)
        } else {
            try await publisher.disable()
        }
    }

    @discardableResult
    public func mergeVisibleUsage() async throws -> Bool {
        guard !DemoMode.isEnabled, !merging else { return false }
        merging = true
        defer { merging = false }
        let state = await engine.snapshot
        guard state.details.contains(where: \.isLocal), state.details.contains(where: { !$0.isLocal }) else {
            try await ledger.attachSyncedUsage(nil)
            lastLocalRevision = nil
            return false
        }
        let revision = await ledger.localContentRevision()
        let now = clock()
        var local: [SyncLocalUsageID]?
        var floors: [ToolType: Date] = [:]
        if lastLocalRevision != revision {
            var ids: [SyncLocalUsageID] = []
            var cursor: UsageRequestCursor?
            let start = now.addingTimeInterval(-400 * 86_400)
            repeat {
                let page = try await ledger.usageSyncPage(from: start, to: now.addingTimeInterval(1),
                                                          after: cursor, pageSize: 1000)
                cursor = page.nextCursor
                for event in page.events {
                    if let id = SyncUsage.id(harness: event.harness, native: event.nativeIdentity) {
                        ids.append(SyncLocalUsageID(id: id, tool: event.harness.ledgerTool,
                                                    timestamp: Int64(event.date.timeIntervalSince1970)))
                    }
                }
            } while cursor != nil
            floors = try await ledger.syncDetailFloors()
            guard await ledger.localContentRevision() == revision else { return false }
            local = ids
        }
        let pricing = PricingResolver.active
        let pricingRevision = pricing == lastPricing ? nil : PricingResolver.activeRevision
        try Task.checkCancellation()
        let (attachment, changed) = try await engine.indexVisibleUsage(identityBatch: local, floors: floors,
                                                                       pricingRevision: pricingRevision, now: now)
        try Task.checkCancellation()
        try await ledger.attachSyncedUsage(attachment, indexChanged: changed)
        lastLocalRevision = attachment == nil ? nil : revision
        lastPricing = attachment == nil ? nil : pricing
        return changed
    }

    public func harnessSourceStates() async -> [Harness: SyncDeviceSourceState] {
        await ledger.syncSourceStates()
    }

    public func deviceTotals() async throws -> [String: DeviceUsageTotals] {
        let now = clock()
        let revision = await ledger.contentRevision()
        if revision == resultRevision, now < nextResultAt { return totals }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let week = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let month = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        var next: [String: DeviceUsageTotals] = [:]
        for device in await engine.devices() {
            try Task.checkCancellation()
            let selection: UsageDeviceSelection = device.isLocal ? .local : .devices([device.id])
            next[device.id] = try await DeviceUsageTotals(
                today: ledger.summary(UsageQueryFilter(range: DateInterval(start: today, end: now), devices: selection)),
                last7Days: ledger.summary(UsageQueryFilter(range: DateInterval(start: week, end: now), devices: selection)),
                last30Days: ledger.summary(UsageQueryFilter(range: DateInterval(start: month, end: now), devices: selection))
            )
        }
        totals = next
        resultRevision = revision
        nextResultAt = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        return next
    }

    public func costContribution(excludingMirrorsOf selectedProbes: Set<String> = []) async throws -> DeviceSyncCostContribution {
        guard lastLocalRevision != nil else { return .empty }
        let now = clock()
        let probeIDs = Set(selectedProbes.flatMap { [$0, String($0.split(separator: ":").last ?? "")] })
        let key = await CostKey(revision: ledger.contentRevision(), day: Calendar.current.startOfDay(for: now), probes: probeIDs)
        if lastCostKey == key { return cachedCost }
        cachedCost = try await engine.indexedCostContribution(now: now, excludingMirrorsOf: probeIDs)
        lastCostKey = key
        return cachedCost
    }

    /// The same deduplicated detail as the Usage page. Draw both the
    /// weekly profile and the daily trend from absolute slots because
    /// folded days have lost their time zone and cannot be shared faithfully.
    public func quotaForecastActivity() async throws -> [ToolType: QuotaActivityContext] {
        guard await ledger.usageDeviceIDs().count > 1 else { return [:] }
        let day = QuotaActivityContext.synchronizedCalendar.startOfDay(for: clock())
        let revision = await ledger.contentRevision()
        if let key = forecastActivityKey, key.revision == revision, key.day == day {
            return cachedForecastActivity
        }
        let range = DateInterval(start: day.addingTimeInterval(-29 * 86_400), end: day.addingTimeInterval(86_400))
        let slots = try await ledger.dashboardFacts(.init(range: range, devices: .all)).slots
        try Task.checkCancellation()
        cachedForecastActivity = QuotaActivityContext.synchronizedUsage(slots)
        forecastActivityKey = (revision, day)
        return cachedForecastActivity
    }

    public func detach() async {
        await publisher.pause()
        try? await ledger.attachSyncedUsage(nil)
        lastLocalRevision = nil
        lastPricing = nil
        resultRevision = nil
        totals = [:]
        forecastActivityKey = nil
        cachedForecastActivity = [:]
        lastCostKey = nil
        cachedCost = .empty
    }
}
