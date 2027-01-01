import Foundation
import Synchronization
import VibeBarLocalKit
import Combine

/// Owns per-tool CostSnapshot + ProviderExtras. Fresh JSONL scans max-merge
/// with persisted history so log rotation cannot erase usage; authoritative
/// Cursor dashboard snapshots replace their retained history so corrections
/// stay consistent with the request ledger.
@MainActor
public final class CostUsageService: ObservableObject {
    @Published public private(set) var snapshots: [ToolType: CostSnapshot] = [:] {
        didSet { aggregations.setSource(snapshots) }
    }
    @Published public private(set) var extrasByTool: [ToolType: ProviderExtras] = [:]
    @Published public private(set) var isRefreshing: Bool = false
    @Published public private(set) var isClearingLocalCostData = false
    @Published package private(set) var privacyRecovery: GrokDesktopHook.PrivacyRecovery = .inactive
    @Published package private(set) var privacyCleanupFailed = false
    private var privacyTransitionInFlight = false
    private var privacyRecheck: Task<Void, Never>?

    private enum ClearScope: Equatable {
        case confirmed
        case privacy(GrokDesktopHook.PrivacyCleanup?)
    }

    private struct ClearRequest {
        let scope: ClearScope
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var clearWaiters: [ClearRequest] = []
    private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var snapshotLoadGeneration: UInt64 = 0
    private var isErasingCostData = false
    var didErasePrivateInbox: (() async throws -> Void)?
    @Published public private(set) var lastRefreshedAt: Date?
    /// Set by callers (e.g. AppEnvironment) to surface Claude extras parsed
    /// from the OAuth response. Updated each time QuotaService refreshes.
    public func setLiveExtras(_ extras: ProviderExtras?, for tool: ToolType) {
        guard !isCostCollectionPaused else {
            extrasByTool.removeValue(forKey: tool)
            return
        }
        if let extras { extrasByTool[tool] = extras }
        else { extrasByTool.removeValue(forKey: tool) }
    }

    /// Hard per-provider scan budget — a backstop against a stalled scan
    /// wedging the whole pass, NOT a performance cap. It must clear the
    /// slowest *legitimate* scan, which is a one-time full re-parse of a
    /// large local history after a scan-cache schema bump: a multi-GB
    /// `~/.codex/sessions` tree can take a few minutes cold (warm scans
    /// are sub-second). 30s clipped that, so codex silently never updated
    /// while every smaller provider did. Genuine subprocess hangs (the
    /// AntiGravity `lsof`/RPC probe) are bounded separately by
    /// `ProcessRunner`, so this can be generous without risking a freeze.
    private static let perToolScanTimeoutSeconds: Double = 300

    private let homeDirectory: String
    private lazy var costHistoryStore = homeDirectory == RealHomeDirectory.path
        ? CostHistoryStore.shared
        : CostHistoryStore(fileURL: VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("cost_history.json"))
    private lazy var costSnapshotCache = homeDirectory == RealHomeDirectory.path
        ? CostSnapshotCache.shared
        : CostSnapshotCache(directory: VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("cost_snapshots", isDirectory: true))
    lazy var loadCachedSnapshots: (Int) async -> [ToolType: CostSnapshot] = {
        let cache = costSnapshotCache
        return { retentionDays in await cache.loadAll(retentionDays: retentionDays) }
    }()
    private let mockProvider: () -> Bool
    private let costDataSettingsProvider: () -> CostDataSettings

    package var isCostCollectionPaused: Bool {
        costDataSettingsProvider().privacyModeEnabled || privacyRecovery != .inactive
    }

    package func setPrivacyTransitionInFlight(_ inFlight: Bool) {
        privacyTransitionInFlight = inFlight
        updatePrivacyRecovery()
    }

    @discardableResult
    package func updatePrivacyRecovery() -> Bool {
        let observed: GrokDesktopHook.PrivacyRecovery = privacyTransitionInFlight
            ? .transitioning : GrokDesktopHook.privacyRecoveryPending(home: homeDirectory)
        let recovery = observed == .pending(nil)
            ? GrokDesktopHook.recoverRevokedPrivacy(home: homeDirectory) : observed
        if recovery != privacyRecovery { privacyRecovery = recovery }
        if recovery == .busy {
            schedulePrivacyRecheck()
            return true
        }
        if isCostCollectionPaused {
            snapshotLoadGeneration &+= 1
            discardPublishedCosts()
        }
        if recovery == .unknown || recovery == .pending(nil) ||
            recovery == .interruptedResume || recovery == .failedTransition {
            privacyCleanupFailed = true
        } else if !isCostCollectionPaused {
            privacyCleanupFailed = false
        }
        return isCostCollectionPaused
    }
    // Typical lock collisions clear quickly. Keep one bounded recheck per
    // service, with a manual retry available if the other owner stays busy.
    private func schedulePrivacyRecheck() {
        guard privacyRecheck == nil else { return }
        privacyRecheck = Task { [weak self] in
            for delay in [50, 150, 500] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, !Task.isCancelled, self.privacyRecovery == .busy else { break }
                self.updatePrivacyRecovery()
                if self.privacyRecovery != .busy {
                    self.privacyRecheck = nil
                    if self.privacyRecovery != .transitioning {
                        await self.hydratePersistedSnapshots()
                    }
                    return
                }
            }
            self?.privacyRecheck = nil
        }
    }

    /// Optional per-request event ledger. When present it receives every
    /// event behind each scan, so a usage UI can query request-level
    /// history without re-walking the JSONL. Nil keeps the scan pipeline
    /// byte-identical to the pre-ledger behaviour.
    private let usageLedger: UsageEventLedger?
    /// Tools whose persisted history has been offered a ledger model-mix
    /// backfill this launch — see the block in `refresh()`.
    private var dayModelBackfillAttempted: Set<ToolType> = []
    /// Keep authoritative local and selected-remote sources separate. Only the
    /// merged dictionary is published, so remote facts are never written into
    /// the local scan cache/history and cannot be counted again after relaunch.
    private var localSnapshots: [ToolType: CostSnapshot] = [:]
    /// Account-wide provider APIs that are authoritative but not local files.
    /// Cursor's last-known dashboard snapshot is persisted for launch
    /// hydration, but remains in this lane so it can never be combined with
    /// itself as if it were a newly scanned local session.
    private var directRemoteSnapshots: [ToolType: CostSnapshot] = [:]
    private var remoteSnapshots: [ToolType: CostSnapshot] = [:]
    private var syncedSnapshots: [String: [ToolType: CostSnapshot]] = [:]
    private var publishedDeviceTotal: [ToolType: CostSnapshot]?
    private var publishedTokenDays: [ToolType: [Date: Int64]]?
    private var tokenHeadlineDay: Date?
    private var tokenHeadlines: [[ToolType]: UsageTokenHeadlineTotals] = [:]

    /// A hidden device picker is not an explicit request to hide account-wide
    /// imports. Keep a user-selected local view local when the picker exists.
    public func overviewUsesLocalOnly(hasPicker: Bool, selectedLocal: Bool, tools: [ToolType]) -> Bool {
        if hasPicker || isReadingGroupTotals { return selectedLocal }
        if adoptedUsage != nil, !mockProvider(), !isCostCollectionPaused { return false }
        return !dashboardDays.contains { tools.contains($0.tool) && $0.tokens > 0 }
    }

    public func overviewTokenHeadline(tools: [ToolType], localLedger: UsageTokenHeadlineTotals?,
                                      displayedTotals: CostTotals, selectedRemote: CostTotals,
                                      thisMacOnly: Bool, now: Date = Date()) -> UsageTokenHeadlineTotals {
        if !thisMacOnly && !hasPublishedDeviceUsage && !dashboardDays.isEmpty &&
            tools.contains(where: { $0 == .grok || $0 == .cursor }) {
            guard let localLedger, dashboardLedgerDays != nil else {
                return .merging(localLedger: nil, selectedRemote: .empty, mergedSnapshot: displayedTotals)
            }
            let base = UsageTokenHeadlineTotals.merging(localLedger: localLedger, selectedRemote: selectedRemote,
                                                        mergedSnapshot: displayedTotals)
            return .merging(localLedger: base, selectedRemote: dashboardExtras.totals(of: tools, now: now),
                            mergedSnapshot: displayedTotals)
        }
        if thisMacOnly || !hasPublishedDeviceUsage {
            return .merging(localLedger: localLedger, selectedRemote: selectedRemote, mergedSnapshot: displayedTotals)
        }
        guard let publishedTokenDays else {
            return .merging(localLedger: nil, selectedRemote: .empty, mergedSnapshot: displayedTotals)
        }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        if tokenHeadlineDay != today {
            tokenHeadlineDay = today
            tokenHeadlines.removeAll(keepingCapacity: true)
        }
        if let cached = tokenHeadlines[tools] { return cached }
        var days: [Date: Int64] = [:]
        for tool in tools {
            for (day, tokens) in publishedTokenDays[tool] ?? [:] { days[day, default: 0] += tokens }
        }
        let headline = UsageTokenHeadlineTotals.daily(days, today: today, calendar: calendar)
        tokenHeadlines[tools] = headline
        return headline
    }
    private let dashboardExtras = CostAggregationCache()
    private var dashboardLedgerDays: [ToolType: [String: Int]]?
    private var dashboardDays: [GrokDashboardUsage] = []
    private var dashboardTransfers: [GrokDashboardUsage.Transfer] = []
    private var localCostForSync: DeviceSyncLocalCost?

    public func deviceSyncLocalCost() -> DeviceSyncLocalCost? {
        isCostCollectionPaused ? nil : localCostForSync
    }
    public var hasPublishedDeviceUsage: Bool { publishedDeviceTotal != nil || adoptedUsage != nil }
    private let deviceLocalAggregation = CostAggregationCache()
    private let deviceProbeAggregation = CostAggregationCache()
    private var syncedDeviceAggregations: [String: CostAggregationCache] = [:]
    private var excludedSyncDevices: Set<String> = []
    /// Every value the UI derives from `snapshots` — rebased per-tool
    /// snapshots, combined platform snapshots, the Overview rollups — is a pure
    /// function of the snapshots and the local day, and the popover asks for
    /// them dozens of times per render pass. The cache keeps that work at once
    /// per refresh instead of once per read; it is dropped automatically by the
    /// `snapshots` observer above and on day rollover.
    private let aggregations = CostAggregationCache()
    /// Token headlines add the selected remote lanes to the local ledger
    /// without adding account-wide API snapshots again.
    private let remoteAggregations = CostAggregationCache()
    private let preSyncAggregations = CostAggregationCache()

    public init(
        homeDirectory: String = RealHomeDirectory.path,
        mockProvider: @escaping () -> Bool = { false },
        costDataSettingsProvider: @escaping () -> CostDataSettings = { .default },
        usageLedger: UsageEventLedger? = nil,
        initialSnapshots: [ToolType: CostSnapshot]? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.mockProvider = mockProvider
        self.costDataSettingsProvider = costDataSettingsProvider
        self.usageLedger = usageLedger
        if let initialSnapshots {
            let partition = Self.partitionPersistedSnapshots(initialSnapshots)
            localSnapshots = partition.local
            directRemoteSnapshots = partition.directRemote
            publishMergedSnapshots()
            return
        }
        updatePrivacyRecovery()
        // Surface the most recent persisted snapshot per tool immediately so
        // the popover doesn't render an empty Cost panel while the first
        // background scan is still running. The fresh scan replaces this when
        // it completes (typically within a second on modern hardware).
        Task { await hydratePersistedSnapshots() }
    }

    func hydratePersistedSnapshots() async {
        guard !updatePrivacyRecovery() else {
            await clearCostData(.privacy(privacyRecovery.cleanupOperation))
            return
        }
        let costData = costDataSettingsProvider()
        await restorePersistedSnapshots(
            for: costData, generation: snapshotLoadGeneration, preservingExisting: true
        )
    }

    private func restorePersistedSnapshots(
        for settings: CostDataSettings, generation: UInt64, preservingExisting: Bool
    ) async {
        guard canRestoreSnapshots(for: settings, generation: generation) else { return }
        let cached = await loadCachedSnapshots(settings.retentionDays)
        // Disk can return a pre-clear result even after the clear has finished.
        // Check and publish on the main actor without another suspension.
        guard !updatePrivacyRecovery(), canRestoreSnapshots(for: settings, generation: generation) else { return }

        let restored = Self.partitionPersistedSnapshots(
            cached,
            local: preservingExisting ? localSnapshots : [:],
            directRemote: preservingExisting ? directRemoteSnapshots : [:]
        )
        if !preservingExisting || restored.addedAny {
            localSnapshots = restored.local
            directRemoteSnapshots = restored.directRemote
            publishMergedSnapshots()
        }
        if !preservingExisting || !cached.isEmpty {
            lastRefreshedAt = cached.values.map(\.updatedAt).max()
        }
    }

    private func canRestoreSnapshots(for settings: CostDataSettings, generation: UInt64) -> Bool {
        generation == snapshotLoadGeneration && !isClearingLocalCostData && !isErasingCostData
            && costDataSettingsProvider() == settings
    }

    public func snapshot(for tool: ToolType) -> CostSnapshot? {
        aggregations.snapshot(for: tool)
    }

    public func quotaActivitySnapshot(for tool: ToolType) -> CostSnapshot? {
        guard !isCostCollectionPaused else { return nil }
        return mockProvider() ? snapshot(for: tool) : preSyncAggregations.snapshot(for: tool)
    }

    /// Cost for several tools the product presents as one platform (Gemini Web
    /// + AntiGravity as "Gemini").
    public func combinedSnapshot(of tools: [ToolType], labelledAs label: ToolType) -> CostSnapshot {
        aggregations.combinedSnapshot(of: tools, labelledAs: label)
    }

    /// Cross-provider rollups for the Overview's "all providers" cards.
    public func rollup(
        individualTools: [ToolType],
        groups: [CostSnapshotGroup] = [],
        labelledAs label: ToolType
    ) -> CostRollup {
        aggregations.rollup(individualTools: individualTools, groups: groups, labelledAs: label)
    }

    /// Headline cost and token totals over a set of providers.
    public func totals(of tools: [ToolType]) -> CostTotals {
        aggregations.totals(of: tools)
    }

    private var periodCache: (limit: String, today: Date, calendar: Calendar, periods: Set<CostTimeframe>)?

    private func unavailablePeriods(through limit: String) -> Set<CostTimeframe> {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        if let cached = periodCache, cached.limit == limit, cached.today == today, cached.calendar == calendar {
            return cached.periods
        }
        let periods = DeviceSyncCostOverview.unavailablePeriods(through: limit, today: today, calendar: calendar)
        periodCache = (limit, today, calendar, periods)
        return periods
    }

    public func deviceSyncOverview(tools: [ToolType], localDeviceID: String?) -> DeviceSyncCostOverview {
        guard !isCostCollectionPaused else { return .init(total: .empty, byDevice: [:]) }
        if mockProvider() { return .init(total: totals(of: tools), byDevice: [:]) }
        var devices = syncedDeviceAggregations.mapValues { $0.totals(of: tools) }
        let standalone = preSyncAggregations.totals(of: tools)
        if hasPublishedDeviceUsage {
            var expiredCards: [String: [String]] = [:]
            var linked: [String: [String]] = [:]
            if let adoptedUsage {
                for (id, days) in adoptedUsage.expiredByDevice where !excludedSyncDevices.contains(id) {
                    let lost = AdoptedUsage.affected(days, by: adoptedUsage.expiredCardTools[id] ?? [:], tools: tools)
                    if !lost.isEmpty { expiredCards[id] = lost }
                }
                var groups: [String: [String]] = [:]
                for (writer, subject) in adoptedUsage.aliases { groups[subject, default: []].append(writer) }
                for (subject, writers) in groups {
                    if writers.count == 1, let writer = writers.first {
                        devices[writer] = devices.removeValue(forKey: subject)
                        expiredCards[writer] = expiredCards.removeValue(forKey: subject)
                    } else if devices[subject] != nil || expiredCards[subject] != nil {
                        linked[subject] = writers.sorted()
                    }
                }
            }
            let visible = adoptedUsage?.unrecoverableThrough == nil ? totals(of: tools) : recentAggregation.totals(of: tools)
            var overview = DeviceSyncCostOverview(total: visible, byDevice: devices, local: standalone)
            overview.linkedWriters = linked
            if let limit = adoptedUsage?.unrecoverableThrough {
                overview.unrecoverableThrough = limit
                overview.unavailablePeriods = unavailablePeriods(through: limit)
            }
            if let adoptedUsage, adoptedUsage.unavailable { overview.unavailableStatus = adoptedUsage.status }
            overview.waitingForRepublication = adoptedUsage?.waitingForRepublication ?? []
            if let adoptedUsage {
                overview.expiredDays = AdoptedUsage.affected(adoptedUsage.expired, by: adoptedUsage.expiredTools, tools: tools)
            }
            overview.expiredDeviceDays = expiredCards
            return overview
        }
        devices[localDeviceID ?? UsageDeviceSelection.localIdentifier] = deviceLocalAggregation.totals(of: tools)
        return .init(total: totals(of: tools), byDevice: devices,
                     legacyProbes: deviceProbeAggregation.totals(of: tools), local: standalone)
    }

    public func standaloneProbeTotals(of tools: [ToolType]) -> CostTotals {
        guard !isCostCollectionPaused, !mockProvider() else { return .empty }
        return deviceProbeAggregation.totals(of: tools)
    }

    /// Token and cost contribution from selected Probes and sync devices.
    public func remoteTotals(of tools: [ToolType]) -> CostTotals {
        guard !isCostCollectionPaused, !mockProvider() else { return .empty }
        return remoteAggregations.totals(of: tools)
    }

    /// Whether any of these providers has found session logs. Deliberately
    /// reads the raw file count instead of a rebased or combined snapshot:
    /// `jsonlFilesFound` survives both untouched, and this is asked on every
    /// render pass to decide whether the cost cards exist at all.
    public func hasJSONLFiles(in tools: [ToolType]) -> Bool {
        aggregations.hasJSONLFiles(in: tools)
    }

    public func extras(for tool: ToolType) -> ProviderExtras? {
        extrasByTool[tool]
    }

    /// Replace the selected Probe contribution. The caller supplies snapshots
    /// built from the Core's decrypted ledger; this service keeps them in
    /// memory only and combines them with local CLI snapshots for every
    /// Overview/provider surface through the existing aggregation cache.
    public func setRemoteSnapshots(_ snapshots: [ToolType: CostSnapshot]) {
        remoteSnapshots = snapshots
        publishMergedSnapshots()
    }

    private let recentAggregation = CostAggregationCache()
    private var adoptedUsage: AdoptedUsage?
    private var adoptionGeneration: UInt64 = 0
    private final class SelectionWaiters: Sendable {
        private let active = Mutex<Set<UUID>>([])

        func join(_ id: UUID, task: Task<[ToolType: CostSnapshot]?, Error>) -> Bool {
            active.withLock {
                guard !task.isCancelled else { return false }
                $0.insert(id)
                return true
            }
        }

        func leave(_ id: UUID, cancelling task: Task<[ToolType: CostSnapshot]?, Error>? = nil) {
            active.withLock {
                guard $0.remove(id) != nil else { return }
                if $0.isEmpty { task?.cancel() }
            }
        }
    }

    private struct SelectionCache {
        let waiters = SelectionWaiters()
        let id: UUID
        let subjects: Set<String>
        let day: Date
        let calendar: Calendar
        let task: Task<[ToolType: CostSnapshot]?, Error>
    }
    // Formatting stays off the main actor. UsageSelectionWorker owns all elections.
    private actor SelectionWorker {
        func history(_ adoption: AdoptedUsage, devices: UsageDeviceSelection, local: String,
                     tool: ToolType, start: Date, end: Date, now: Date, calendar: Calendar) throws -> CostSnapshot? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            let first = start == .distantPast ? "0001-01-01" : formatter.string(from: start)
            let last = formatter.string(from: end.addingTimeInterval(-1))
            guard first <= last else { return nil }
            let rows = try adoption.rows(devices, local: local, range: first...last, tools: [tool])
            let group = rows.filter { $0.tool == tool && $0.day >= first && $0.day <= last }.map { row in
                var copy = row
                copy.scope = "group"
                copy.subject = nil
                return copy
            }
            return AdoptedUsage(digest: adoption.digest, days: group, states: [])
                .contribution(now: now, calendar: calendar).publishedTotal?[tool]
        }

        func project(_ selection: AdoptedUsage.SelectionInput, subjects: Set<String>, digest: String,
                     now: Date, calendar: Calendar) async throws -> [ToolType: CostSnapshot]? {
            let result = try await UsageSelectionWorker.shared.rows(selection, subjects: subjects)
            try Task.checkCancellation()
            let blocked = Set(result.expiredTools.values.flatMap { $0 })
            let available = result.days.filter { !blocked.contains($0.tool) }
            return AdoptedUsage(digest: digest, days: available, states: [])
                .contribution(now: now, calendar: calendar).publishedTotal
        }
    }
    private let selectionWorker = SelectionWorker()
    private var selectionCache: SelectionCache?
    #if DEBUG
    private(set) var selectionProjectionCount = 0
    #endif

    func selectedCosts(_ subjects: Set<String>, adoption: AdoptedUsage, now: Date) async throws -> [ToolType: CostSnapshot]? {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: now)
        guard adoption.hidden.isDisjoint(with: subjects), !isCostCollectionPaused else { return nil }
        if let source = adoption.selection, source.cache.isUpdating(subjects) {
            let generation = adoptionGeneration
            let value = try await selectionWorker.project(source, subjects: subjects, digest: adoption.digest, now: now, calendar: calendar)
            guard generation == adoptionGeneration, !isCostCollectionPaused else { return nil }
            return value
        }
        let generation = adoptionGeneration
        let task: Task<[ToolType: CostSnapshot]?, Error>
        let waiter = UUID()
        guard !Task.isCancelled else { return nil }
        if let cached = selectionCache, cached.subjects == subjects, cached.day == day, cached.calendar == calendar,
           cached.waiters.join(waiter, task: cached.task) {
            task = cached.task
        } else {
            guard let selection = adoption.selection, adoption.hidden.isDisjoint(with: subjects) else { return nil }
            #if DEBUG
            selectionProjectionCount += 1
            #endif
            let worker = selectionWorker
            let digest = adoption.digest
            task = Task.detached(priority: .userInitiated) {
                try await worker.project(selection, subjects: subjects, digest: digest, now: now, calendar: calendar)
            }
            let cache = SelectionCache(id: UUID(), subjects: subjects, day: day, calendar: calendar, task: task)
            guard cache.waiters.join(waiter, task: task) else { return nil }
            selectionCache = cache
        }
        guard let cache = selectionCache else { return nil }
        let id = cache.id
        let result = await withTaskCancellationHandler { await task.result } onCancel: {
            cache.waiters.leave(waiter, cancelling: task)
        }
        cache.waiters.leave(waiter)
        guard !Task.isCancelled else { return nil }
        if case .failure = result, selectionCache?.id == id { selectionCache = nil }
        guard generation == adoptionGeneration else { throw UsageAuthoritySnapshotError.changing }
        guard !mockProvider(), !isCostCollectionPaused else { return nil }
        return try result.get()
    }

    public func setRemoteSnapshots(_ probes: [ToolType: CostSnapshot], contribution: DeviceSyncCostContribution,
                                   excluding: Set<String>) {
        recentAggregation.setSource(contribution.recentGroup ?? [:])
        let scoped = contribution.snapshots.merging(contribution.retainedTools) { complete, _ in complete }
        applyRemoteSnapshots(probes, synced: scoped, excluding: excluding, adopted: contribution.adopted,
                           publishedTotal: contribution.publishedTotal, publishedTokenDays: contribution.publishedTokenDays ?? contribution.recentLedger)
    }

    public func setRemoteSnapshots(_ probes: [ToolType: CostSnapshot],
                                   synced: [String: [ToolType: CostSnapshot]], excluding: Set<String>,
                                   publishedTotal: [ToolType: CostSnapshot]? = nil,
                                   publishedTokenDays: [ToolType: [Date: Int64]]? = nil) {
        applyRemoteSnapshots(probes, synced: synced, excluding: excluding, adopted: nil,
                             publishedTotal: publishedTotal, publishedTokenDays: publishedTokenDays)
    }

    private func applyRemoteSnapshots(_ probes: [ToolType: CostSnapshot],
                                      synced: [String: [ToolType: CostSnapshot]], excluding: Set<String>,
                                      adopted: AdoptedUsage?, publishedTotal: [ToolType: CostSnapshot]?,
                                      publishedTokenDays: [ToolType: [Date: Int64]]?) {
        let normalized = adopted?.normalized(excluding, local: UsageDeviceSelection.localIdentifier) ?? excluding
        let changed = adoptedUsage != adopted
        if changed {
            if adopted?.selection?.cache.continues(adoptedUsage?.selection?.cache) != true {
                adoptedUsage?.selection?.cache.cancel()
                selectionCache?.task.cancel()
            }
            selectionCache = nil
            adoptionGeneration &+= 1
            adoptedUsage = adopted
        }
        guard changed || remoteSnapshots != probes || syncedSnapshots != synced || excludedSyncDevices != normalized
                || publishedDeviceTotal != publishedTotal || self.publishedTokenDays != publishedTokenDays else { return }
        publishedDeviceTotal = publishedTotal
        if self.publishedTokenDays != publishedTokenDays {
            self.publishedTokenDays = publishedTokenDays
            tokenHeadlines.removeAll(keepingCapacity: true)
        }
        remoteSnapshots = probes
        syncedSnapshots = synced
        excludedSyncDevices = normalized
        publishMergedSnapshots()
    }

    public func deviceScopedSnapshot(for tool: ToolType, devices: UsageDeviceSelection,
                                     localID: String?, now: Date = Date()) async -> CostSnapshot? {
        guard !isCostCollectionPaused else { return nil }
        if mockProvider() { return snapshot(for: tool) }
        if devices.usesLocalLedger { return preSyncAggregations.snapshot(for: tool, now: now) }
        if adoptedUsage?.unavailable == true || adoptedUsage?.unrecoverableThrough != nil { return nil }
        if devices == .all, hasPublishedDeviceUsage || !dashboardDays.isEmpty {
            return aggregations.snapshot(for: tool, now: now)
        }
        if hasPublishedDeviceUsage {
            if case let .devices(ids) = devices {
                let deviceIDs = adoptedUsage?.normalized(ids, local: localID ?? UsageDeviceSelection.localIdentifier)
                    ?? Set(ids.map { $0 == UsageDeviceSelection.localIdentifier ? localID ?? $0 : $0 })
                if adoptedUsage != nil, deviceIDs.count > 1 {
                    for delay in [0, 25, 75, 150] {
                        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                        guard let current = adoptedUsage, !Task.isCancelled, !mockProvider(), !isCostCollectionPaused,
                              !current.unavailable, current.unrecoverableThrough == nil else { return nil }
                        let subjects = current.normalized(ids, local: localID ?? UsageDeviceSelection.localIdentifier)
                        do { return try await selectedCosts(subjects, adoption: current, now: now)?[tool] }
                        catch UsageAuthoritySnapshotError.changing { continue }
                        catch UsageAuthoritySnapshotError.indexBehind { continue }
                        catch { return nil }
                    }
                    return nil
                }
                let parts = deviceIDs.sorted().compactMap { syncedSnapshots[$0]?[tool] }
                if parts.isEmpty { return nil }
                return SyncCostAuthority.combine(tool: tool, snapshots: parts, now: now)
            }
        }
        let local: Bool
        let probes: Bool
        let remote: [String: [ToolType: CostSnapshot]]
        switch devices {
        case .all:
            local = true
            probes = true
            remote = syncedSnapshots
        case .local:
            local = true
            probes = false
            remote = [:]
        case let .devices(ids):
            local = ids.contains(UsageDeviceSelection.localIdentifier) || localID.map(ids.contains) == true
            probes = false
            remote = syncedSnapshots.filter { ids.contains($0.key) }
        }
        var parts = (local ? [localSnapshots[tool], directRemoteSnapshots[tool]] : []).compactMap { $0 }
        if probes, let part = remoteSnapshots[tool] { parts.append(part) }
        parts += remote.sorted(by: { $0.key < $1.key }).compactMap { $0.value[tool] }
        if parts.count == 1 { return parts[0].rebasedForCurrentDay(now: now) }
        guard !parts.isEmpty else { return nil }
        return CostSnapshotAggregator.combinedSnapshot(tool: tool, snapshots: parts, now: now)
    }

    public func drainGrokDesktopBeforeDisabling() async -> Bool {
        if updatePrivacyRecovery() {
            guard let operation = privacyRecovery.cleanupOperation else { return false }
            return (try? await Self.retryPrivacyLock {
                try GrokDesktopHook.eraseInbox(home: homeDirectory, privacyOperation: operation)
            }) ?? false
        }
        let settings = costDataSettingsProvider()
        guard !mockProvider(), !DemoMode.isEnabled, let usageLedger,
              GrokDesktopHook.drainPending(home: homeDirectory) else { return false }
        return await CostUsageScanner.drainBeforeDisabling(home: homeDirectory, ledger: usageLedger,
                                                    retentionDays: settings.retentionDays)
    }

    public func refreshAll() async {
        await withCostRefresh { await refreshCostData() }
    }

    /// A confirmed clear takes ownership of the stores at the end of the
    /// active refresh, before another refresh can start writing.
    func withCostRefresh(_ refresh: () async -> Void) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { finishRefresh() }
        await refresh()
        await finishClear()
    }

    private func finishRefresh() {
        isRefreshing = false
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func refreshCostData() async {
        let now = Date()
        guard !updatePrivacyRecovery() else {
            await eraseCostDataStores(.privacy(privacyRecovery.cleanupOperation))
            return
        }
        let costData = costDataSettingsProvider()
        // A demo home carries its cost snapshots and ledger ready-made, and
        // has no session logs worth scanning; a rescan would replace the
        // snapshot it shipped with by an empty one.
        guard !DemoMode.isEnabled else { return }
        let retentionDays = costData.retentionDays
        if mockProvider() {
            var results: [ToolType: CostSnapshot] = [:]
            for tool in ToolType.allCases where tool.supportsTokenCost {
                if let snap = MockDataProvider.sampleCostSnapshot(for: tool, now: now) {
                    results[tool] = snap
                }
            }
            var mockExtras: [ToolType: ProviderExtras] = [:]
            for tool in ToolType.allCases {
                if let e = MockDataProvider.sampleExtras(for: tool, now: now) {
                    mockExtras[tool] = e
                }
            }
            localSnapshots = results
            publishMergedSnapshots()
            extrasByTool = mockExtras
            lastRefreshedAt = now
            return
        }

        // Adopt any pricing table PricingRefresher has written since the
        // last pass. Swapping here — at the pass boundary, before any scan
        // starts — keeps every scan below on one consistent table while
        // letting new model rates land without an app relaunch.
        PricingResolver.reloadIfChanged(homeDirectory: homeDirectory)

        // The Workbench reads persisted request costs from UsageEventLedger,
        // while the outer ranking is rebuilt directly from each fresh scan.
        // Reprice ledger rows whenever the effective catalog (including local
        // overrides) changes so both surfaces can adopt new or corrected rates
        // without losing rotated history. Every detail row is recomputed;
        // the per-day deltas then correct the max-merged cost history, which
        // a re-scan at a lower price could never lower on its own.
        if let changes = try? await usageLedger?.repriceForPricingRevision(
            PricingResolver.activeRevision
        ), !changes.isEmpty {
            await costHistoryStore.applyPricingRevision(changes)
        }

        // Historical days persisted before per-day models existed — or whose
        // source logs had already rotated away when the day was recorded —
        // can still be described by the request ledger. Fill them before the
        // scans so the snapshots merged below already carry the recovered
        // mix. Once per tool per launch: old days only gain new ledger
        // evidence through rare re-ingest migrations, never a routine pass.
        if let ledger = usageLedger {
            for tool in ToolType.allCases
            where tool.supportsTokenCost && !dayModelBackfillAttempted.contains(tool) {
                dayModelBackfillAttempted.insert(tool)
                let missing = await costHistoryStore.daysMissingModels(tool: tool)
                guard !missing.isEmpty,
                      let recovered = try? await ledger.dayModelBreakdowns(
                          tool: tool, days: Set(missing)
                      ),
                      !recovered.isEmpty
                else { continue }
                await costHistoryStore.backfillDayModels(tool: tool, modelsByDay: recovered)
            }
        }

        var results: [ToolType: CostSnapshot] = [:]
        var directRemoteResults = directRemoteSnapshots
        var ledgerDidIngest = false
        let home = homeDirectory
        // Privacy mode is already handled above (it erases and returns), so
        // reaching here means the ledger is allowed to record.
        let sink = usageLedger
        dashboardDays = await Task.detached(priority: .utility) {
            GrokDashboardUsage.load(home: home, retentionDays: retentionDays, now: now)
        }.value
        for tool in ToolType.allCases where tool.supportsTokenCost {
            if tool == .cursor {
                // Refused: keep the last snapshot, as for a failed fetch.
                guard await ExitRegionGuard.shared.evaluate(.tool(.cursor)).allowsRequest else { continue }
                let outcome = await AsyncTimeout.run(seconds: Self.perToolScanTimeoutSeconds) {
                    await CursorCostUsageFetcher.fetch(
                        homeDirectory: home,
                        now: now,
                        retentionDays: retentionDays,
                        eventSink: sink
                    )
                }
                guard !updatePrivacyRecovery() else {
                    await eraseCostDataStores(.privacy(privacyRecovery.cleanupOperation))
                    return
                }
                switch outcome {
                case .completed(.success(let snapshot)):
                    var merged = await costHistoryStore.replaceAndAugment(
                        snapshot,
                        retentionDays: retentionDays
                    )
                    merged.cursorAccountDays = snapshot.cursorAccountDays
                    directRemoteResults[.cursor] = merged
                    await costSnapshotCache.save(
                        merged,
                        retentionDays: retentionDays
                    )
                    // Cursor dashboard events now feed the same request ledger
                    // as local scanners, so Workbench and the outer Grok cost
                    // surface share one set of token/cost facts.
                    ledgerDidIngest = true
                case .completed(.unavailable):
                    directRemoteResults.removeValue(forKey: .cursor)
                    // An explicit import may start at the Cursor/Grok cutover.
                    // Retain earlier days as a separate historical series only
                    // while that archive is present, never as a live session.
                    if let first = dashboardDays.map(\.day).min() {
                        let formatter = DateFormatter()
                        formatter.locale = Locale(identifier: "en_US_POSIX")
                        formatter.dateFormat = "yyyy-MM-dd"
                        let archived = await costHistoryStore.history(
                            for: .cursor, now: now, retentionDays: retentionDays)
                        var builder = RemoteCostSnapshotBuilder(tool: .cursor, now: now)
                        var hasRows = false
                        for point in archived.days where point.totalTokens > 0 && formatter.string(from: point.date) < first {
                            builder.add(occurredAt: point.date, model: nil, tokens: point.totalTokens,
                                        costUSD: point.costUSD, requestCount: 0, dailyOnly: true)
                            hasRows = true
                        }
                        if hasRows { directRemoteResults[.cursor] = builder.snapshot(sourceCount: 1) }
                    }
                    // Match the in-memory decision on the next launch: once
                    // every Cursor session is gone, an old hydrated dashboard
                    // snapshot must not reappear from cursor.json.
                    await costSnapshotCache.remove(tool: .cursor)
                case .completed(.failed), .timedOut:
                    // A transient dashboard failure keeps the last in-memory
                    // success, just as a timed-out local scan keeps its prior
                    // snapshot. Logging happens inside the fetcher.
                    break
                }
                continue
            }
            // Scan on a detached utility task so JSONL parsing doesn't block
            // the main actor. CostUsageService itself is `@MainActor`; without
            // this hop, `nonisolated async` callees still run inline on the
            // calling actor and can stutter the menu bar UI for hundreds of
            // milliseconds when the user has accumulated many session files.
            //
            // Bound each scan: a single stalled provider (historically the
            // AntiGravity language-server probe wedged on `lsof`) must never
            // hang the loop. A wedge there used to leave `isRefreshing` stuck
            // forever, freezing cost/usage for ALL providers. On timeout we
            // keep the tool's last-known snapshot and move on, so the loop
            // always completes and the refresh self-heals next pass.
            // Large compressed Codex histories can take several passes.
            // Checkpoints bound repeat work even when the pass is cancelled.
            let outcome = await AsyncTimeout.run(seconds: tool == .codex ? 1_200 : Self.perToolScanTimeoutSeconds) {
                await CostUsageScanner.scan(
                    tool: tool,
                    homeDirectory: home,
                    now: now,
                    retentionDays: retentionDays,
                    eventSink: sink, historyStore: .shared
                )
            }
            let scanned: CostSnapshot?
            switch outcome {
            case .completed(let snapshot):
                scanned = snapshot
            case .timedOut:
                if let previous = localSnapshots[tool] { results[tool] = previous }
                continue
            }
            if let scanned {
                guard !updatePrivacyRecovery() else {
                    await eraseCostDataStores(.privacy(privacyRecovery.cleanupOperation))
                    return
                }
                // A pending history correction replaces stored days, so it
                // waits for a scan whose `scanCoverage` says it saw every
                // source.
                let merged = await costHistoryStore.mergeAndAugment(
                    scanned, retentionDays: retentionDays
                )
                results[tool] = merged
                // Persist the post-merge snapshot so a future launch can show
                // these numbers without waiting for a fresh scan.
                await costSnapshotCache.save(merged, retentionDays: retentionDays)
                ledgerDidIngest = true
            } else if let previous = localSnapshots[tool] {
                // A failed scan has no publishable snapshot. Keep the last
                // result, including the hydrated one on the first refresh.
                results[tool] = previous
            }
        }
        dashboardTransfers = dashboardDays.isEmpty ? [] : ((try? await sink?.dashboardTransfers()) ?? [])
        dashboardLedgerDays = dashboardDays.isEmpty ? nil : try? await sink?.dashboardTokenDays()
        guard !updatePrivacyRecovery() else {
            await eraseCostDataStores(.privacy(privacyRecovery.cleanupOperation))
            return
        }
        localSnapshots = results
        directRemoteSnapshots = directRemoteResults
        if localCostForSync == nil { localCostForSync = .init(revision: 0, snapshots: [:]) }
        publishMergedSnapshots()
        // Fold everything ingested this pass down to daily rollups past the
        // detail window and apply retention — once, at the end.
        //
        // This used to run inside the loop, per tool. `rollupAndPrune` opens a
        // BEGIN IMMEDIATE transaction and aggregates the whole detail table,
        // and it holds the ledger actor while it does: with ~20 scannable
        // tools, a single refresh took that write lock twenty times, and every
        // Workbench query issued during the pass queued behind whichever one
        // was running. One call folds exactly the same rows.
        if ledgerDidIngest {
            try? await usageLedger?.rollupAndPrune(
                now: now,
                detailDays: UsageEventLedger.defaultDetailDays,
                retentionDays: retentionDays
            )
        }
        // Subscription balances belong to the account's quota refresh and
        // never enter the local cost ledger.
        lastRefreshedAt = now
    }

    public func costHistory(for tool: ToolType, timeframe: CostTimeframe) async -> CostHistory {
        let costData = costDataSettingsProvider()
        guard !isCostCollectionPaused else {
            return CostHistory(tool: tool, days: [], updatedAt: Date())
        }
        if mockProvider() {
            return MockDataProvider.sampleCostHistory(for: tool, timeframe: timeframe)
        }
        let dayCount: Int?
        switch timeframe {
        case .today: dayCount = 1
        case .yesterday: dayCount = 2
        case .week:  dayCount = 7
        case .month: dayCount = 30
        case .all:   dayCount = nil
        }
        let history = await costHistoryStore.history(
            for: tool,
            days: dayCount,
            retentionDays: costData.retentionDays
        )
        guard timeframe == .yesterday else { return history }
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: Date())) ?? Date()
        return CostHistory(
            tool: history.tool,
            days: history.days.filter { calendar.isDate($0.date, inSameDayAs: yesterday) },
            updatedAt: history.updatedAt
        )
    }

    /// Provider and composite cards require a complete lifetime value.
    public func historyIssue(for tools: [ToolType]) -> UsageHistoryIssue? {
        guard !tools.isEmpty, !isCostCollectionPaused, !mockProvider() else { return nil }
        if readingGroupTotals { return .reading }
        guard let adoption = adoptedUsage else { return nil }
        do { _ = try adoption.rows(.all, local: "", tools: tools); return nil }
        catch { return adoption.issue(for: error) }
    }

    package func snapshotIssue(tools: [ToolType], devices: UsageDeviceSelection, local: String?) async -> UsageHistoryIssue? {
        guard !isCostCollectionPaused, !mockProvider(), !devices.usesLocalLedger, !tools.isEmpty else { return nil }
        if readingGroupTotals { return .reading }
        guard let adoption = adoptedUsage else { return nil }
        let generation = adoptionGeneration
        do {
            let prepared = try await adoption.preparing(devices, local: local ?? "")
            guard generation == adoptionGeneration, !isCostCollectionPaused else { return .unavailable }
            _ = try prepared.rows(devices, local: local ?? "", tools: tools)
            return nil
        } catch { return adoption.issue(for: error) }
    }

    package var groupUpdatePending: Bool { adoptedUsage?.refreshing == true && !isCostCollectionPaused }
    /// True from launch until the group's last totals have been read from this
    /// Mac's database. Until then the snapshots hold this Mac's share alone,
    /// which no surface may show as if it were the whole group's.
    @Published package private(set) var readingGroupTotals = false
    package func setReadingGroupTotals(_ active: Bool) {
        if readingGroupTotals != active { readingGroupTotals = active }
    }
    package var isReadingGroupTotals: Bool { readingGroupTotals && !isCostCollectionPaused && !mockProvider() }
    @Published package private(set) var refreshingGroup = false
    package func setGroupComputing(_ active: Bool) {
        refreshingGroup = active && !isCostCollectionPaused
    }
    package var appliedUsageBasis: SharedUsageState.Basis {
        adoptedUsage?.localProjection == false ? .shared : .local
    }
    package var usesUnifiedSelection: Bool { adoptedUsage != nil && !isCostCollectionPaused }
    package func selectionUpdating(_ devices: UsageDeviceSelection, local: String?) -> Bool {
        adoptedUsage?.updating(devices, local: local ?? "") == true && !isCostCollectionPaused
    }

    package func mcpSnapshots(_ providers: [ToolType], devices: UsageDeviceSelection, local: String?, now: Date,
                              resolveDevices: () async -> [String]?) async throws -> MCPCostSnapshotsDTO {
        try Task.checkCancellation()
        for _ in 0..<3 {
            let generation = adoptionGeneration
            let dependsOnAdoption = !devices.usesLocalLedger && !mockProvider()
            let revision = adoptedUsage?.selection?.cache.revision
            let deviceIDs = await resolveDevices()
            let updating = selectionUpdating(devices, local: local)
            let issue = await snapshotIssue(tools: providers, devices: devices, local: local)
            var snapshots: [CostSnapshot] = []
            if issue == nil {
                for tool in providers {
                    if let snapshot = await deviceScopedSnapshot(for: tool, devices: devices, localID: local, now: now) {
                        snapshots.append(snapshot)
                    }
                }
            }
            try Task.checkCancellation()
            if isCostCollectionPaused { break }
            if dependsOnAdoption && (generation != adoptionGeneration || revision != adoptedUsage?.selection?.cache.revision) { continue }
            return MCPCostSnapshotsDTO(generatedAt: now, privacyModeEnabled: false,
                tools: snapshots.map(MCPCostToolSnapshotDTO.init(snapshot:)),
                devices: deviceIDs, issue: issue, updating: updating ? true : nil)
        }
        let paused = isCostCollectionPaused
        return MCPCostSnapshotsDTO(generatedAt: now, privacyModeEnabled: paused, tools: [],
                                   issue: paused ? nil : .unavailable)
    }

    package func invalidateSelection() {
        guard adoptedUsage != nil else { return }
        let pending = AdoptedUsage(digest: "", days: [], states: [], status: .waitingForEvidence)
        setRemoteSnapshots(remoteSnapshots, contribution: pending.contribution(now: Date(), calendar: .current),
                           excluding: excludedSyncDevices)
    }

    public func deviceScopedHistory(for tool: ToolType, timeframe: CostTimeframe,
                                    devices: UsageDeviceSelection, localID: String?, now: Date = Date(),
                                    calendar reader: Calendar = .current) async -> CostHistory {
        let base = CostHistory(tool: tool, days: [], updatedAt: now)
        guard !isCostCollectionPaused else { return base }
        if mockProvider() { return MockDataProvider.sampleCostHistory(for: tool, timeframe: timeframe) }
        if (hasPublishedDeviceUsage && !devices.usesLocalLedger) || (devices == .all && !dashboardDays.isEmpty) {
            let calendar = adoptedUsage == nil ? Calendar.current : UsageAccountingDay.calendar(reader)
            let today = calendar.startOfDay(for: now)
            let offset: Int? = switch timeframe {
            case .today: 0
            case .yesterday: -1
            case .week: -6
            case .month: -29
            case .all: nil
            }
            let start = offset.flatMap { calendar.date(byAdding: .day, value: $0, to: today) } ?? .distantPast
            let end = timeframe == .yesterday ? today : now
            let snapshot: CostSnapshot?
            if adoptedUsage != nil, !devices.usesLocalLedger {
                let unavailable = CostHistory(tool: tool, days: [], updatedAt: now, issue: .unavailable)
                let upper = timeframe == .yesterday ? today :
                    (calendar.date(byAdding: .day, value: 1, to: today) ?? end)
                for delay in [0, 25, 75, 150] {
                    if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                    guard !Task.isCancelled, !mockProvider(), !isCostCollectionPaused,
                          let adoption = adoptedUsage else { return unavailable }
                    let generation = adoptionGeneration
                    do {
                        let prepared = try await adoption.preparing(devices, local: localID ?? "")
                        guard generation == adoptionGeneration else { continue }
                        let value = try await selectionWorker.history(prepared, devices: devices, local: localID ?? "",
                            tool: tool, start: start, end: upper, now: now, calendar: calendar)
                        guard generation == adoptionGeneration else { continue }
                        guard !Task.isCancelled, !mockProvider(), !isCostCollectionPaused else { return unavailable }
                        return CostHistory(tool: tool, days: value?.dailyHistory ?? [], updatedAt: value?.updatedAt ?? now,
                            updating: prepared.selection?.prepared?.stale == true || adoption.refreshing ? true : nil)
                    } catch UsageAuthoritySnapshotError.indexBehind {
                        continue
                    } catch UsageAuthoritySnapshotError.changing {
                        continue
                    } catch {
                        guard generation == adoptionGeneration else { continue }
                        return CostHistory(tool: tool, days: [], updatedAt: now, issue: adoption.issue(for: error))
                    }
                }
                return unavailable
            } else {
                snapshot = await deviceScopedSnapshot(for: tool, devices: devices, localID: localID, now: now)
            }
            return CostHistory(tool: tool, days: (snapshot?.dailyHistory ?? []).filter { $0.date >= start && $0.date < end },
                               updatedAt: snapshot?.updatedAt ?? now)
        }
        let includeLocal: Bool
        let remote: [String: [ToolType: CostSnapshot]]
        switch devices {
        case .all: (includeLocal, remote) = (true, syncedSnapshots)
        case .local: (includeLocal, remote) = (true, [:])
        case let .devices(ids):
            includeLocal = ids.contains(UsageDeviceSelection.localIdentifier) || localID.map(ids.contains) == true
            remote = syncedSnapshots.filter { ids.contains($0.key) }
        }
        let local = includeLocal ? await costHistory(for: tool, timeframe: timeframe) : base
        guard !remote.isEmpty, !mockProvider() else { return local }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let bounds: (Int, Int)? = switch timeframe {
        case .today: (0, 0)
        case .yesterday: (-1, -1)
        case .week: (-6, 0)
        case .month: (-29, 0)
        case .all: nil
        }
        var days = Dictionary(uniqueKeysWithValues: local.days.map { (calendar.startOfDay(for: $0.date), $0) })
        for snapshot in remote.values.compactMap({ $0[tool] }) {
            for point in snapshot.dailyHistory {
                let day = calendar.startOfDay(for: point.date)
                if let bounds, let distance = calendar.dateComponents([.day], from: today, to: day).day,
                   !(bounds.0...bounds.1).contains(distance) { continue }
                let old = days[day]
                days[day] = DailyCostPoint(date: day, costUSD: (old?.costUSD ?? 0) + point.costUSD,
                                           totalTokens: (old?.totalTokens ?? 0) + point.totalTokens)
            }
        }
        return CostHistory(tool: tool, days: days.values.sorted { $0.date < $1.date },
                           updatedAt: remote.values.compactMap { $0[tool]?.updatedAt }.reduce(local.updatedAt, max))
    }

    public func applyCostDataSettings() async {
        // Disabling privacy mode must apply settings and rescan after any
        // active refresh or erase releases the stores.
        while !updatePrivacyRecovery() && isRefreshing {
            await withCheckedContinuation { refreshWaiters.append($0) }
        }
        guard !isCostCollectionPaused else {
            await clearCostData(.privacy(privacyRecovery.cleanupOperation))
            return
        }
        let costData = costDataSettingsProvider()
        let generation = snapshotLoadGeneration
        guard canRestoreSnapshots(for: costData, generation: generation) else { return }
        await costHistoryStore.prune(retentionDays: costData.retentionDays)
        try? await usageLedger?.rollupAndPrune(
            now: Date(),
            detailDays: UsageEventLedger.defaultDetailDays,
            retentionDays: costData.retentionDays
        )
        await restorePersistedSnapshots(for: costData, generation: generation, preservingExisting: false)
    }

    public func scanRecoveryWarnings() async -> Set<CostUsageScanCache.RecoveryWarning> {
        let home = homeDirectory
        return await Task.detached(priority: .utility) {
            CostUsageScanCache.recoveryWarnings(homeDirectory: home)
        }.value
    }

    /// Wait for any refresh already writing to these stores. Bind the privacy
    /// request before it queues so it cannot inherit a later operation.
    package func clearPrivateCostData(operation: GrokDesktopHook.PrivacyCleanup? = nil) async -> Bool {
        updatePrivacyRecovery()
        return await clearCostData(.privacy(operation ?? privacyRecovery.cleanupOperation))
    }

    public func clearLocalCostData() async -> Bool {
        await clearCostData(.confirmed)
    }

    @discardableResult
    private func clearCostData(_ scope: ClearScope) async -> Bool {
        if isRefreshing {
            if case .privacy(let operation?) = scope {
                GrokDesktopHook.erase(home: homeDirectory, privacyOperation: operation)
            }
            return await withCheckedContinuation { continuation in
                clearWaiters.append(.init(scope: scope, continuation: continuation))
                isClearingLocalCostData = true
            }
        }
        isRefreshing = true
        defer { finishRefresh() }
        return await finishClear(startingWith: scope)
    }

    @discardableResult
    private func finishClear(startingWith first: ClearScope? = nil) async -> Bool {
        var firstResult: Bool?
        var next = first ?? clearWaiters.first?.scope
        while let scope = next {
            isClearingLocalCostData = true
            let cleared = await eraseCostDataStores(scope)
            if firstResult == nil { firstResult = cleared }
            let completed = clearWaiters.filter { $0.scope == scope }
            clearWaiters.removeAll { $0.scope == scope }
            for request in completed { request.continuation.resume(returning: cleared) }
            next = clearWaiters.first?.scope
        }
        isClearingLocalCostData = false
        return firstResult ?? false
    }

    @discardableResult
    public func eraseLocalCostData() async -> Bool {
        await clearLocalCostData()
    }

    // Resume and final inbox drain can briefly own LOCK_EX. Wait off the
    // actor for ordinary contention, keeping the same cleanup ticket.
    package static func retryPrivacyLock<T>(_ action: () async throws -> T) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            do { return try await action() }
            catch is GrokDesktopHook.PrivacyLockBusy {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    @discardableResult
    private func eraseCostDataStores(_ scope: ClearScope) async -> Bool {
        let operation: GrokDesktopHook.PrivacyCleanup?
        switch scope {
        case .confirmed:
            operation = nil
        case .privacy(let captured):
            guard let captured else { return false }
            operation = captured
        }

        snapshotLoadGeneration &+= 1
        isErasingCostData = true
        defer { isErasingCostData = false }

        let cleared: Bool
        do {
            let inboxCleared = try await Self.retryPrivacyLock {
                try GrokDesktopHook.eraseInbox(home: homeDirectory, privacyOperation: operation)
            }
            if operation != nil {
                guard inboxCleared else { throw CancellationError() }
                try await didErasePrivateInbox?()
            }
            let historyCleared = try await Self.retryPrivacyLock {
                try await costHistoryStore.eraseAll(privacyOperation: operation)
            }
            let snapshotsCleared = try await Self.retryPrivacyLock {
                try await costSnapshotCache.eraseAll(privacyOperation: operation)
            }
            let ledgerCleared: Bool
            do {
                try await Self.retryPrivacyLock {
                    try await usageLedger?.eraseAll(privacyOperation: operation)
                }
                ledgerCleared = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                ledgerCleared = false
            }
            let accountingCleared = historyCleared && snapshotsCleared && ledgerCleared
            let scanCacheCleared = try await Self.retryPrivacyLock {
                try GrokDesktopHook.withPrivacyCleanup(operation) {
                    CostUsageScanCache.eraseAll(homeDirectory: homeDirectory, includingWitnesses: accountingCleared)
                }
            }
            discardPublishedCosts()
            cleared = inboxCleared && accountingCleared && scanCacheCleared
        } catch {
            cleared = false
        }
        if operation != nil {
            updatePrivacyRecovery()
            if isCostCollectionPaused && privacyRecovery != .busy { privacyCleanupFailed = !cleared }
        }
        return cleared
    }

    private func discardPublishedCosts() {
        if refreshingGroup { refreshingGroup = false }
        if let adoptedUsage {
            adoptedUsage.selection?.cache.cancel()
            selectionCache?.task.cancel()
            selectionCache = nil
            adoptionGeneration &+= 1
            self.adoptedUsage = nil
            publishedDeviceTotal = nil
            publishedTokenDays = nil
            syncedSnapshots = [:]
        }
        localSnapshots = [:]
        directRemoteSnapshots = [:]
        dashboardDays = []
        dashboardTransfers = []
        dashboardExtras.setSource([:])
        dashboardLedgerDays = nil
        localCostForSync = nil
        publishMergedSnapshots()
        extrasByTool = [:]
        lastRefreshedAt = nil
    }

    private func publishMergedSnapshots(now: Date = Date()) {
        guard !isCostCollectionPaused else {
            snapshots = [:]
            return
        }
        // Mock mode is a self-contained preview and must never leak real Probe
        // totals into screenshots or tests.
        guard !mockProvider() else {
            snapshots = localSnapshots
            return
        }
        func merged(_ base: [ToolType: CostSnapshot], with additions: [(ToolType, CostSnapshot)]) -> [ToolType: CostSnapshot] {
            var result = base
            for (tool, snapshot) in additions {
                result[tool] = result[tool].map {
                    CostSnapshotAggregator.combinedSnapshot(tool: tool, snapshots: [$0, snapshot], now: now)
                } ?? snapshot
            }
            return result
        }
        let local = merged(localSnapshots, with: Array(directRemoteSnapshots))
        if (localCostForSync?.snapshots != local || localCostForSync?.dashboard != dashboardDays)
            && (!local.isEmpty || !dashboardDays.isEmpty || localCostForSync != nil) {
            localCostForSync = .init(revision: (localCostForSync?.revision ?? 0) &+ 1, snapshots: local)
            localCostForSync?.dashboard = dashboardDays
        }
        let base = merged(local, with: Array(remoteSnapshots))
        let included = syncedSnapshots.keys.sorted().filter { !excludedSyncDevices.contains($0) }
        deviceLocalAggregation.setSource(local)
        deviceProbeAggregation.setSource(remoteSnapshots)
        syncedDeviceAggregations = Dictionary(uniqueKeysWithValues: included.map { id in
            let cache = syncedDeviceAggregations[id] ?? CostAggregationCache()
            cache.setSource(syncedSnapshots[id] ?? [:])
            return (id, cache)
        })
        let synced = included.flatMap { Array(syncedSnapshots[$0] ?? [:]) }
        preSyncAggregations.setSource(base)
        let remote = hasPublishedDeviceUsage || synced.isEmpty ? remoteSnapshots : merged(remoteSnapshots, with: synced)
        remoteAggregations.setSource(remote)
        // Recompute the net addition whenever probe selection changes.
        dashboardExtras.setSource(GrokDashboardUsage.supplement(
            remote, rows: dashboardDays, now: now, transfers: dashboardTransfers,
            ledgerDays: dashboardLedgerDays ?? [:], extrasOnly: true))
        // An expired custom scope must not fall through to local/probe totals.
        if adoptedUsage != nil && publishedDeviceTotal == nil {
            snapshots = [:]
            return
        }
        snapshots = publishedDeviceTotal ?? GrokDashboardUsage.supplement(
            synced.isEmpty ? base : merged(base, with: synced), rows: dashboardDays, now: now, transfers: dashboardTransfers)
    }

    struct PersistedPartition {
        var local: [ToolType: CostSnapshot]
        var directRemote: [ToolType: CostSnapshot]
        /// At least one cached snapshot filled a lane slot that was empty.
        /// Cheaper for the caller than comparing two dictionaries of
        /// snapshots to find out whether anything moved.
        var addedAny = false
    }

    /// Persisted Cursor data came from an account-wide dashboard rather than
    /// a local session scan. Keep it in the direct-remote lane when hydrating
    /// so a failed first refresh after launch retains the last-known snapshot
    /// and a later successful refresh replaces it instead of adding it twice.
    static func partitionPersistedSnapshots(
        _ cached: [ToolType: CostSnapshot],
        local: [ToolType: CostSnapshot] = [:],
        directRemote: [ToolType: CostSnapshot] = [:]
    ) -> PersistedPartition {
        var partition = PersistedPartition(local: local, directRemote: directRemote)
        for (tool, snapshot) in cached {
            let lane: WritableKeyPath<PersistedPartition, [ToolType: CostSnapshot]> =
                tool == .cursor ? \.directRemote : \.local
            guard partition[keyPath: lane][tool] == nil else { continue }
            partition[keyPath: lane][tool] = snapshot
            partition.addedAny = true
        }
        return partition
    }
}

private extension AdoptedUsage {
    func issue(for error: Error) -> UsageHistoryIssue {
        switch (error as? SyncProtocolError)?.code {
        case "usage_waiting_for_republication": .waitingForRepublication
        case "usage_custom_history_expired": .expired
        case "usage_history_unrecoverable": .unrecoverable
        case "usage_summary_unavailable" where status == .recoveryRequired: .unrecoverable
        case "usage_summary_unavailable" where status == .waitingForEvidence: .waitingForRepublication
        default: .unavailable
        }
    }
}
