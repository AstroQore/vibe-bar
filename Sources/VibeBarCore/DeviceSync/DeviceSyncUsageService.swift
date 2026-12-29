import Foundation

public struct DeviceSyncCostContribution: Sendable, Equatable {
    public let snapshots: [String: [ToolType: CostSnapshot]]
    public let replacements: [String: Date]

    public var publishedTotal: [ToolType: CostSnapshot]? = nil
    public var publishedTokenDays: [ToolType: [Date: Int64]]? = nil

    // Only scoped readers may use tools from an incomplete device card.
    var recentGroup: [ToolType: CostSnapshot]?
    var recentLedger: [ToolType: [Date: Int64]]?
    var retainedTools: [String: [ToolType: CostSnapshot]] = [:]
    var adopted: AdoptedUsage? = nil
    package var appliedAsOf: Date?
    package var appliedFallback: SharedUsageState.FallbackReason?
    package var appliedBasis: SharedUsageState.Basis {
        adopted?.localProjection == false ? .shared : .local
    }
    package var nextSelectionRefresh: ContinuousClock.Instant? {
        guard let adopted, adopted.refreshing, !adopted.replayRunning else { return nil }
        return adopted.refreshAt ?? .now
    }
    public static let empty = Self(snapshots: [:], replacements: [:])
}

public struct DeviceUsageTotals: Sendable, Equatable {
    public var unavailablePeriods: Set<CostTimeframe> = []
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
    public nonisolated let summary: UsageSummaryService?
    private let ledger: UsageEventLedger
    private let engine: DeviceSyncEngine
    private let viewer: SyncViewer
    private let publisher: SyncUsagePublisher
    let fallbackReplay: UsageFallbackReplay?
    private let clock: @Sendable () -> Date
    private let requiresCostAuthority: Bool
    private var lastLocalRevision: UInt64?
    private var merging = false
    private var published = false
    private var nextResultAt: Date = .distantPast
    private var resultRevision: UInt64?
    private var totals: [String: DeviceUsageTotals] = [:]
    private var forecastActivityKey: (revision: UInt64, day: Date)?
    private var cachedForecastActivity: [ToolType: QuotaActivityContext] = [:]
    private var lastCostKey: CostKey?
    private var appliedAsOf: Date?
    private var appliedFallback: SharedUsageState.FallbackReason?
    private var cachedCost: DeviceSyncCostContribution = .empty

    private struct CostKey: Equatable {
        let revision: UInt64
        let day: Date
        let probes: Set<String>
        let calendar: Calendar
    }

    public init(ledger: UsageEventLedger, engine: DeviceSyncEngine,
                homeDirectory: String = RealHomeDirectory.path, requiresCostAuthority: Bool = false,
                availability: UsageSummaryAvailability = .production,
                syncUsage: @escaping @MainActor @Sendable () -> Bool = { true },
                clock: @escaping @Sendable () -> Date = { Date() }) {
        fallbackReplay = availability.available ? UsageFallbackReplay() : nil
        self.ledger = ledger
        self.engine = engine
        viewer = SyncViewer(engine: engine)
        self.clock = clock
        self.requiresCostAuthority = requiresCostAuthority
        publisher = SyncUsagePublisher(ledger: ledger, engine: engine, homeDirectory: homeDirectory, clock: clock)
        summary = availability.available ? UsageSummaryService(engine: engine, publisher: publisher,
            ledger: ledger, home: homeDirectory, availability: availability, syncUsage: syncUsage, clock: clock) : nil
    }

    public func stopSharing(workspace: UUID, producer: UUID) async -> SharedUsageResult {
        if let summary {
            return await summary.setSharing(workspace: workspace, producer: producer, name: "", timeZone: "", enabled: false)
        }
        return await engine.withdrawHistory(workspace: workspace, producer: producer, now: Int64(clock().timeIntervalSince1970))
    }

    public func hasPendingPublication() async -> Bool { await publisher.hasPendingPublication() }
    public func hasPendingLegacyBackfill() async -> Bool { await publisher.hasPendingLegacyBackfill() }

    public func publish(preferences: DeviceSyncPreferences = .default, localCost: DeviceSyncLocalCost? = nil) async throws {
        if preferences.syncUsage {
            guard !requiresCostAuthority || localCost != nil else { return }
            try await publisher.publish(excludedDirectories: preferences.excludedDirectories, localCost: localCost)
        } else {
            try await publisher.disable()
        }
    }

    @discardableResult
    public func mergeVisibleUsage(preferences: DeviceSyncPreferences = .default, demand: Bool = true, force: Bool = false,
                                  computing: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
                                  onReplay: @escaping @MainActor @Sendable () -> Void = {},
                                  onApplied: @escaping @MainActor @Sendable () -> Void = {},
                                  onInvalidation: @escaping @Sendable () async -> Void = {}) async throws -> Bool {
        guard !DemoMode.isEnabled, !merging else { return false }
        merging = true
        defer { merging = false }
        let epoch = summary == nil ? nil : await ledger.summaryEpoch
        let state = await engine.snapshot
        let permitted = await engine.readsSharedUsage
        let following = await engine.usageFollower != nil
        let read = permitted ? try await viewer.usageSummary() : nil
        if permitted, read == nil || (read?.status == .updating && read?.authorization == nil),
           let active = await ledger.publishedUsageScope()?.adopted, Self.canKeepAfterRace(active),
           (try? await engine.stillAuthorizes(active, preferences: preferences)) == true {
            try Task.checkCancellation()
            return false
        }
        var enabled = permitted
        var fallback: SharedUsageState.FallbackReason?
        var localProjection = false
        if permitted, following, let summary {
            let decision = try await summary.basisForRead(read, following: true)
            enabled = decision.basis == .shared
            fallback = decision.reason
            let roster = await engine.context?.pin?.latest
            localProjection = decision.reason == .newerUsage &&
                read?.subjects?.selected.values.contains {
                    $0.sharing && $0.legacyProducer != nil && $0.importer.flatMap { roster?.devices[$0]?.active } == true
                } == true
        }
        if enabled, let subjects = read?.subjects, let accepted = read?.accepted,
           let roster = await engine.context?.pin?.latest {
            // Until the publisher replaces its pre-removal manifest, rebuild
            // only from currently authorized inputs on either reading path.
            localProjection = accepted.states.contains { row in
                guard let state = try? SyncUsageSummary.state(row), state.history != "withdrawn",
                      let importer = subjects.selected[state.subject]?.importer else { return false }
                return roster.devices[importer]?.active == false
            }
        }
        if !localProjection { await fallbackReplay?.reset() }
        guard state.details.contains(where: \.isLocal),
              state.details.contains(where: { !$0.isLocal }) || read?.accepted != nil || read?.status == .recoveryRequired else {
            guard try await ledger.attachSyncedUsage(nil, expectedSummaryEpoch: epoch) else { return false }
            lastLocalRevision = nil
            published = false
            return false
        }
        let revision = await ledger.localContentRevision()
        let now = clock()
        var local: [SyncLocalUsageID]?
        var floors: [ToolType: Date] = [:]
        let switchingToLocal = following && !enabled ? await ledger.readsAdoptedUsage(.all) : false
        if ((!published && lastLocalRevision != revision) || switchingToLocal), !(try await engine.hasVisibleUsageCoverage()) {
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
        try Task.checkCancellation()
        let previous = await ledger.publishedUsageScope()?.adopted
        let configured: SyncUsageAttachment?
        let changed: Bool
        do {
            let (attachment, indexed) = try await engine.indexVisibleUsage(identityBatch: local, floors: floors, now: now, prepareAuthority: enabled || localProjection)
            var candidate = attachment
            candidate?.useLegacyTotals = !requiresCostAuthority
            candidate?.excludedLegacyDevices = preferences.excludedLegacyDevices
            candidate?.excludedDevices = preferences.excludedCostDevices
            let beforeAdoption = candidate
            if enabled || localProjection, let adopted = try await engine.readAdoptedUsage(read, now: now, preferences: preferences,
                    reusing: previous, replay: localProjection ? fallbackReplay : nil, onReplay: onReplay, demand: demand, force: force, computing: computing, invalidate: { [ledger] in
                        var pending = beforeAdoption
                        pending?.adopted = AdoptedUsage(digest: "", days: [], states: [], status: .waitingForEvidence)
                        pending?.published = true
                        pending?.authoritative = true
                        guard try await ledger.attachSyncedUsage(pending, expectedSummaryEpoch: epoch) else { return }
                        await onInvalidation()
                    }) {
                guard candidate != nil else { throw UsageAuthoritySnapshotError.changing }
                candidate?.adopted = adopted
                candidate?.published = true
                candidate?.authoritative = true
            }
            configured = candidate
            changed = indexed
        } catch {
            try Task.checkCancellation()
            guard !(error is CancellationError) else { throw error }
            if !localProjection {
                // Indexing itself can fail before the reader gets a chance
                // to invalidate a local view on the way back to shared.
                if let previous, previous.localProjection,
                   (try? await engine.stillAuthorizes(previous, preferences: preferences)) != true {
                    previous.selection?.cache.cancel()
                    if try await ledger.attachSyncedUsage(nil, expectedSummaryEpoch: epoch) {
                        await onInvalidation()
                    }
                }
                throw error
            }
            guard await engine.readsSharedUsage else { throw error }
            if let failure = error as? UsageAuthoritySnapshotError {
                switch failure {
                case .changing, .indexBehind:
                    // Controls can change after the pre-scan invalidation
                    // check. Require fresh proof before keeping old numbers.
                    let active = await ledger.publishedUsageScope()?.adopted
                    if let active, Self.canKeepAfterRace(active),
                       (try? await engine.stillAuthorizes(active, preferences: preferences)) == true {
                        return false
                    }
                    try Task.checkCancellation()
                case .notMember, .closed: throw failure
                default: break
                }
            }
            // Never leave the old shared attachment in place on a failed
            // local replay. Rebuild ordinary bounds without the failed input.
            previous?.selection?.cache.cancel()
            guard try await ledger.attachSyncedUsage(nil, expectedSummaryEpoch: epoch) else { return false }
            await onInvalidation()
            var (ordinary, _) = try await engine.indexVisibleUsage(identityBatch: local, floors: floors, now: now)
            ordinary?.useLegacyTotals = !requiresCostAuthority
            ordinary?.excludedLegacyDevices = preferences.excludedLegacyDevices
            ordinary?.excludedDevices = preferences.excludedCostDevices
            configured = ordinary
            fallback = .missingEvidence
            changed = true
        }
        let refreshed = changed || previous != configured?.adopted
        try Task.checkCancellation()
        if permitted, !(await engine.readsSharedUsage) { return false }
        guard try await ledger.attachSyncedUsage(configured, indexChanged: refreshed, expectedSummaryEpoch: epoch) else { return false }
        if permitted, !(await engine.readsSharedUsage) {
            try await ledger.attachSyncedUsage(nil, expectedSummaryEpoch: epoch)
            return false
        }
        if summary != nil {
            let timestamp: Date?
            if let view = configured?.adopted, view.localProjection {
                timestamp = view.projectedAt
            } else if let view = configured?.adopted {
                fallback = nil
                timestamp = read?.accepted?.manifest.digest == view.digest
                    ? read?.accepted.map { Date(timeIntervalSince1970: Double($0.manifest.generatedAt)) } : appliedAsOf
            } else {
                timestamp = fallback != nil ? await summary?.localAsOf : nil
            }
            if timestamp != appliedAsOf || fallback != appliedFallback { lastCostKey = nil }
            appliedAsOf = timestamp
            appliedFallback = fallback
        }
        lastLocalRevision = configured == nil ? nil : revision
        published = configured?.published == true
        if force && configured?.adopted != nil { await onApplied() }
        return refreshed
    }

    static func canKeepAfterRace(_ view: AdoptedUsage?) -> Bool {
        guard let view else { return false }
        return !view.digest.isEmpty && !view.unavailable && !view.awaitingFirstProjection &&
            view.hidden.isEmpty && view.selection?.cache.retired != true
    }

    public func harnessSourceStates() async -> [Harness: SyncDeviceSourceState] {
        await ledger.syncSourceStates()
    }

    public func deviceTotals() async throws -> [String: DeviceUsageTotals] {
        let now = clock()
        let revision = await ledger.publishedUsageRevision()
        if revision == resultRevision, now < nextResultAt { return totals }
        let calendar = await ledger.usageCalendar()
        let today = calendar.startOfDay(for: now)
        let week = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let month = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        var next: [String: DeviceUsageTotals] = [:]
        let adopted = await ledger.publishedUsageScope()?.adopted
        if adopted?.unavailable == true { return [:] }
        let waiting = (adopted?.waitingForRepublication ?? []).union(adopted?.deferredCards ?? [])
        for device in await engine.devices() where !waiting.contains(adopted?.aliases[device.id] ?? device.id) {
            try Task.checkCancellation()
            let selection: UsageDeviceSelection = device.isLocal && !published && adopted == nil ? .local : .devices([device.id])
            var missing: Set<CostTimeframe> = []
            func period(_ start: Date, _ timeframe: CostTimeframe) async throws -> UsageSummaryMetrics {
                do {
                    return try await ledger.summary(UsageQueryFilter(range: DateInterval(start: start, end: now),
                                                                     devices: selection))
                } catch let error as SyncProtocolError where error.code == "usage_history_unrecoverable"
                    || error.code == "usage_custom_history_expired" {
                    missing.insert(timeframe)
                    return .empty
                }
            }
            var result = try await DeviceUsageTotals(today: period(today, .today), last7Days: period(week, .week),
                                                     last30Days: period(month, .month))
            result.unavailablePeriods = missing
            next[device.id] = result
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
        let calendar = await ledger.usageCalendar()
        let key = await CostKey(revision: ledger.publishedUsageRevision(), day: calendar.startOfDay(for: now), probes: probeIDs,
                                calendar: calendar)
        if lastCostKey == key { return cachedCost }
        let scope = await ledger.publishedUsageScope()
        if let adopted = scope?.adopted {
            cachedCost = adopted.contribution(now: now, calendar: calendar)
            cachedCost.appliedAsOf = appliedAsOf
            cachedCost.appliedFallback = appliedFallback
            lastCostKey = key
            return cachedCost
        }
        if requiresCostAuthority, scope?.authoritative != true { return .empty }
        cachedCost = try await engine.indexedCostContribution(now: now, calendar: calendar,
            scope: scope, excludingMirrorsOf: probeIDs)
        cachedCost.appliedAsOf = appliedAsOf
        cachedCost.appliedFallback = appliedFallback
        lastCostKey = key
        return cachedCost
    }

    /// The same deduplicated detail as the Usage page. Draw both the
    /// weekly profile and the daily trend from absolute slots because
    /// folded days have lost their time zone and cannot be shared faithfully.
    public func quotaForecastActivity() async throws -> [ToolType: QuotaActivityContext] {
        guard await ledger.usageDeviceIDs().count > 1 else { return [:] }
        let day = QuotaActivityContext.synchronizedCalendar.startOfDay(for: clock())
        let revision = await ledger.publishedUsageRevision()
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

    public func detach(usageSyncOff: Bool = false) async {
        await fallbackReplay?.reset()
        await summary?.suspend(usageSyncOff: usageSyncOff)
        await publisher.pause()
        if summary == nil {
            _ = try? await ledger.attachSyncedUsage(nil)
        } else {
            try? await ledger.retireSummary()
        }
        lastLocalRevision = nil
        published = false
        resultRevision = nil
        totals = [:]
        forecastActivityKey = nil
        cachedForecastActivity = [:]
        lastCostKey = nil
        appliedAsOf = nil
        appliedFallback = nil
        cachedCost = .empty
    }
}
