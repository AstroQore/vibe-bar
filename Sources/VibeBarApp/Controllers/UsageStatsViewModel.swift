import AppKit
import Combine
import Foundation
import Observation
import UniformTypeIdentifiers
import VibeBarCore

/// Filter state and the current snapshot behind the Workbench Usage page.
///
/// The model holds two things: what the user asked for (range, harnesses,
/// model, project) and the one `UsageDashboardSnapshot` that answers it.
/// Every query, merge and file read runs on `UsageDashboardAggregator`, an
/// actor; a filter change starts a task there and the finished snapshot is
/// assigned here in one write, so no frame waits on SQLite or the disk.
///
/// While the page is on screen a background loop fills the session-level
/// caches (structure sidecar, activity scans) a budget at a time and
/// re-snapshots when something new landed. Leaving the page cancels it.
@MainActor
@Observable
final class UsageStatsViewModel {
    // MARK: Filters

    private(set) var range: UsageDashboardRange = DemoMode.isEnabled ? .month : .week
    /// `nil` is every harness, `[]` none — `HarnessSelection`'s convention.
    private(set) var selectedHarnesses: Set<Harness>?
    private(set) var selectedModel: String?
    private(set) var selectedProject: String?
    /// The days `.custom` covers; kept when another range is picked so
    /// switching back restores them.
    private(set) var customRange = UsageCustomRange.lastDays(7, now: Date())

    // MARK: Results

    private(set) var snapshot: UsageDashboardSnapshot
    private(set) var isLoading = false
    /// The background fill has work left for the current query.
    private(set) var isEnriching = false
    /// The session index has never been built and is being built now.
    private(set) var isBuildingIndex = false
    private(set) var lastUpdatedAt: Date?

    let isLedgerAvailable: Bool

    // MARK: Request log

    /// The request-level rows the previous page's Requests tab listed, newest
    /// first, for the query on screen. Read page by page, and only once the
    /// card asks: a 30-day ledger is a six-figure row count.
    private(set) var requestRows: [UsageRequestRow] = []
    private(set) var requestTotal = 0
    private(set) var isLoadingRequests = false
    var hasMoreRequests: Bool { isSearchingRequests ? searchHasMore : requestCursor != nil }
    @ObservationIgnored private var requestCursor: UsageRequestCursor?
    /// What the loaded pages were read for (`UsageRequestLogKey`).
    @ObservationIgnored private var requestKey: UsageRequestLogKey?
    @ObservationIgnored private var wantsRequests = false
    /// The header's Refresh was clicked: the next snapshot re-reads the
    /// request pages even if nothing in its key moved.
    @ObservationIgnored private var pendingUserRefresh = false
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private static let requestPageSize = 40
    /// A search reads at most this many ledger rows per page it hands back,
    /// so a needle that matches nothing returns promptly.
    @ObservationIgnored private static let searchScanBudget = 20_000
    /// The search the loaded pages answer; empty is no search.
    private(set) var appliedRequestSearch = ""
    /// What the field holds; observed by nothing, so typing re-renders only
    /// the field itself.
    @ObservationIgnored private var pendingRequestSearch = ""
    @ObservationIgnored private var loadedRequestSearch: String?
    @ObservationIgnored private var searchDebounce: Task<Void, Never>?
    @ObservationIgnored private var requestMerger: UsageRequestMerger?
    private var searchHasMore = false
    /// How far back the search has read (`UsageRequestMerger.searchedBackTo`)
    /// and how many rows it has tested, for a search paused on its budget.
    private(set) var searchedBackTo: Date?
    private(set) var searchedRows = 0
    /// Title and folder by session id, for the rows on screen.
    private(set) var requestSessions: [String: UsageRequestSessionInfo] = [:]
    private(set) var isExportingRequests = false
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var exportGeneration = 0
    /// The last export's outcome, shown under the log until the next one.
    private(set) var requestNotice: String?

    var isSearchingRequests: Bool { !appliedRequestSearch.isEmpty }
    /// The request log lists only failed requests. Narrows the listed rows,
    /// the search over them and the export; no total on the page moves.
    private(set) var showsFailedOnly = false
    @ObservationIgnored private var loadedFailedOnly: Bool?

    // MARK: On-demand sections

    private(set) var trendBreakdown: UsageTrendBreakdown?
    /// What the trend on screen was read from, kept with the snapshot so
    /// the chart compares it without deriving it per render.
    private(set) var trendBreakdownValidity: UsageTrendBreakdown.Validity?
    private(set) var isLoadingTrendBreakdown = false
    @ObservationIgnored private var breakdownRequest: (dimension: UsageTrendDimension, metric: UsageMetric)?
    @ObservationIgnored private var breakdownTask: Task<Void, Never>?
    private(set) var yearHeatmap: UsageYearHeatmap?
    @ObservationIgnored private var wantsYearHeatmap = false
    @ObservationIgnored private var yearTask: Task<Void, Never>?

    var harnessOptions: [Harness] { snapshot.options.harnesses.map(\.harness) }

    var hasActiveFilters: Bool {
        selectedHarnesses != nil || selectedModel != nil || selectedProject != nil || selectedDevices != .all
    }

    // MARK: Dependencies

    @ObservationIgnored private let ledger: UsageEventLedger?
    @ObservationIgnored private let sessionIndex: () -> SharedSessionIndex
    @ObservationIgnored private var aggregatorStorage: UsageDashboardAggregator?
    @ObservationIgnored private var indexUpdates: AnyCancellable?
    @ObservationIgnored private var indexUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var observedIndexGeneration: UInt64?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    /// Just launched: what the ledger answers with for the whole group is
    /// still this Mac's share. Stays set until a read made after the group's
    /// totals arrived is on show, not merely until they arrive.
    private(set) var isReadingGroupTotals = false
    @ObservationIgnored private var groupTotalsArrived = false
    /// How long a sweep waits when nothing is left to fill.
    @ObservationIgnored private let idleInterval: Duration = .seconds(45)

    /// `aggregator` is for tests, which must not open the real session index.
    init(ledger: UsageEventLedger?, aggregator: UsageDashboardAggregator? = nil,
         sessionIndex: @escaping () -> SharedSessionIndex) {
        self.ledger = ledger
        self.aggregatorStorage = aggregator
        self.sessionIndex = sessionIndex
        self.isLedgerAvailable = ledger != nil
        let now = Date()
        let initialRange: UsageDashboardRange = DemoMode.isEnabled ? .month : .week
        self.snapshot = .empty(query: UsageDashboardQuery(
            range: initialRange,
            interval: initialRange.interval(now: now, earliest: nil)
        ))
    }

    /// Built on first activation: opening the session index is the Sessions
    /// page's cost too, and a Workbench opened elsewhere should not pay it.
    private var aggregator: UsageDashboardAggregator {
        if let aggregatorStorage { return aggregatorStorage }
        let shared = sessionIndex()
        let aggregator = UsageDashboardAggregator(
            ledger: ledger,
            sessions: shared.service.map { _ in SessionIndexDashboardSource(reader: shared.reviews) },
            structures: SessionStructureDashboardSource.live(),
            activity: SessionActivityStore()
        )
        aggregatorStorage = aggregator
        return aggregator
    }

    // MARK: Lifecycle

    func activate() {
        guard pollTask == nil else { return }
        let shared = sessionIndex()
        let aggregator = self.aggregator
        if let refreshes = shared.refreshes {
            if observedIndexGeneration == nil { observedIndexGeneration = refreshes.state.generation }
            indexUpdates = refreshes.$state.removeDuplicates {
                $0.generation == $1.generation
                    && $0.isDiscovering == $1.isDiscovering
                    && ($0.progress == nil) == ($1.progress == nil)
            }.sink { [weak self] state in
                guard let self else { return }
                self.indexUpdateTask?.cancel()
                self.indexUpdateTask = Task { [weak self] in
                    let scanning = state.isDiscovering || state.progress != nil
                    let page = scanning ? try? await SessionVisibleRows.page(limit: 1) : nil
                    guard let self, !Task.isCancelled else { return }
                    let building = page?.totalCount == 0
                    if self.isBuildingIndex != building { self.isBuildingIndex = building }
                    guard self.observedIndexGeneration != state.generation else { return }
                    await aggregator.invalidateSessions()
                    guard !Task.isCancelled else { return }
                    self.observedIndexGeneration = state.generation
                    self.reload(silently: true)
                }
            }
            refreshes.setVisible(.usage, true)
        }
        reload()
        pollTask = Task { [weak self] in await self?.pollWhileVisible() }
    }

    /// Fill the sidecars while the page is visible. The shared index stays
    /// warm on its own schedule after this task is cancelled.
    private func pollWhileVisible() async {
        while !Task.isCancelled {
            let report = await aggregator.enrich(snapshot.query)
            if Task.isCancelled { return }
            isEnriching = report.hasMore
            if report.changed {
                await aggregator.invalidateSessions()
                guard !Task.isCancelled else { return }
                reload(silently: true)
            }
            do {
                try await Task.sleep(for: report.hasMore ? .milliseconds(400) : idleInterval)
            } catch {
                return
            }
            if !report.hasMore {
                // Pick up new ledger entries and the rolling time window.
                reload(silently: true)
            }
        }
    }

    func setReadingGroupTotals(_ reading: Bool) {
        if reading {
            groupTotalsArrived = false
            if !isReadingGroupTotals { isReadingGroupTotals = true }
        } else if isReadingGroupTotals, !groupTotalsArrived {
            groupTotalsArrived = true
            reload()
        }
    }

    func stop() {
        if indexUpdates != nil { sessionIndex().refreshes?.setVisible(.usage, false) }
        indexUpdates?.cancel()
        indexUpdates = nil
        indexUpdateTask?.cancel()
        indexUpdateTask = nil
        pollTask?.cancel()
        pollTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        // Leaving the page abandons an export rather than leaving it to
        // scan the ledger unseen.
        cancelExport()
        isLoading = false
        isEnriching = false
        isBuildingIndex = false
    }

    func refresh(forceSelection: Bool = false) {
        isLoading = true
        pendingUserRefresh = true
        Task { [weak self] in
            guard let self else { return }
            if forceSelection { await ledger?.forceSelectionRefresh() }
            await self.aggregator.invalidateSessions()
            self.reload()
        }
    }

    // MARK: Filter mutation

    func setRange(_ range: UsageDashboardRange) {
        guard range != self.range else { return }
        self.range = range
        reload()
    }

    /// Pick the days `.custom` covers and switch to it.
    func setCustomRange(_ custom: UsageCustomRange) {
        guard custom != customRange || range != .custom else { return }
        customRange = custom
        range = .custom
        reload()
    }

    func toggleHarness(_ harness: Harness) {
        setSelectedHarnesses(HarnessSelection.toggle([harness], in: selectedHarnesses, options: harnessOptions))
    }

    /// ⌥-click on a harness chip: that harness alone.
    func soloHarness(_ harness: Harness) {
        setSelectedHarnesses(HarnessSelection.solo(harness, options: harnessOptions))
    }

    func toggleAllHarnesses() {
        setSelectedHarnesses(HarnessSelection.toggleAll(selectedHarnesses, options: harnessOptions))
    }

    func setSelectedHarnesses(_ harnesses: Set<Harness>?) {
        guard harnesses != selectedHarnesses else { return }
        selectedHarnesses = harnesses
        reload()
    }

    func setModel(_ model: String?) {
        guard model != selectedModel else { return }
        selectedModel = model
        reload()
    }

    func setProject(_ project: String?) {
        guard project != selectedProject else { return }
        selectedProject = project
        reload()
    }

    func clearFilters() {
        guard hasActiveFilters else { return }
        selectedHarnesses = nil
        selectedModel = nil
        selectedProject = nil
        selectedDevices = .all
        updateDeviceNames()
        reload()
    }

    func isHarnessSelected(_ harness: Harness) -> Bool {
        selectedHarnesses?.contains(harness) ?? true
    }

    // MARK: Requests

    /// The card appeared: read the first page for the query on screen.
    func loadRequestsIfNeeded() {
        wantsRequests = true
        guard requestKey != UsageRequestLogKey(snapshot)
                || loadedRequestSearch != appliedRequestSearch
                || loadedFailedOnly != showsFailedOnly
        else { return }
        loadRequests(reset: true)
    }

    func setShowsFailedOnly(_ value: Bool) {
        guard value != showsFailedOnly else { return }
        showsFailedOnly = value
        if wantsRequests { loadRequests(reset: true) }
    }

    /// The ledger filter behind the request log.
    nonisolated private static func requestFilter(_ query: UsageDashboardQuery, failedOnly: Bool) -> UsageQueryFilter {
        var filter = query.ledgerFilter
        if failedOnly { filter.statuses = [.failed] }
        return filter
    }

    func loadMoreRequests() {
        guard hasMoreRequests, !isLoadingRequests else { return }
        loadRequests(reset: false)
    }

    /// The search field changed. Applied after a short pause so a word
    /// typed is one read, not one per keystroke.
    func setRequestSearch(_ text: String) {
        pendingRequestSearch = text
        searchDebounce?.cancel()
        searchDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            let normalized = self.pendingRequestSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized != self.appliedRequestSearch else { return }
            self.appliedRequestSearch = normalized
            if self.wantsRequests { self.loadRequests(reset: true) }
        }
    }

    private func loadRequests(reset: Bool) {
        guard let ledger else { return }
        let query = snapshot.query
        if let harnesses = query.harnesses, harnesses.isEmpty { return }
        if reset {
            // A different search (or the failed-only switch) answers a
            // different question: the rows and the count on screen belong to
            // the last one, so they go now and the card shows the read in
            // progress, not stale matches.
            let searchChanged = loadedRequestSearch != appliedRequestSearch || loadedFailedOnly != showsFailedOnly
            requestKey = UsageRequestLogKey(snapshot)
            loadedRequestSearch = appliedRequestSearch
            loadedFailedOnly = showsFailedOnly
            requestMerger = nil
            if searchChanged {
                requestRows = []
                requestTotal = 0
                requestCursor = nil
                searchHasMore = false
                searchedBackTo = nil
                searchedRows = 0
            }
        }
        if !appliedRequestSearch.isEmpty {
            loadSearchPage(reset: reset, ledger: ledger, query: query)
            return
        }
        let cursor = reset ? nil : requestCursor
        requestTask?.cancel()
        isLoadingRequests = true
        let key = requestKey
        let aggregator = self.aggregator
        let filter = Self.requestFilter(query, failedOnly: showsFailedOnly)
        requestTask = Task { [weak self] in
            let sessions = await aggregator.requestSessionInfo(query)
            let projects = await aggregator.ledgerProjects(for: query)
            let page = try? await ledger.requestPage(
                filter,
                projects: projects,
                after: cursor,
                pageSize: Self.requestPageSize,
                includeTotal: reset
            )
            guard let self, !Task.isCancelled, self.requestKey == key, self.loadedRequestSearch?.isEmpty == true,
                  self.loadedFailedOnly == (filter.statuses != nil)
            else { return }
            self.isLoadingRequests = false
            if self.requestSessions != sessions { self.requestSessions = sessions }
            guard let page else { return }
            if reset {
                self.requestRows = page.rows
                self.requestTotal = page.totalCount ?? page.rows.count
            } else {
                self.requestRows.append(contentsOf: page.rows)
            }
            self.requestCursor = page.nextCursor
        }
    }

    /// One page of a search: the merged reader continues where the last
    /// page stopped, within the scan budget.
    private func loadSearchPage(reset: Bool, ledger: UsageEventLedger, query: UsageDashboardQuery) {
        requestTask?.cancel()
        isLoadingRequests = true
        let key = requestKey
        let search = appliedRequestSearch
        let options = snapshot.options
        let aggregator = self.aggregator
        let existing = reset ? nil : requestMerger
        let failedOnly = showsFailedOnly
        requestTask = Task { [weak self] in
            let sessions = await aggregator.requestSessionInfo(query)
            let merger: UsageRequestMerger
            if let existing {
                merger = existing
            } else {
                let plan = UsageRequestSearchPlan(text: search, models: options.models, projects: options.searchableProjects, sessions: sessions)
                merger = await Self.requestReader(
                    ledger: ledger, aggregator: aggregator, query: query, plan: plan, failedOnly: failedOnly
                )
            }
            let rows = (try? await merger.next(count: Self.requestPageSize, scanBudget: Self.searchScanBudget)) ?? []
            let more = await merger.hasMore
            let backTo = await merger.searchedBackTo
            let scanned = await merger.scannedRows
            guard let self, !Task.isCancelled, self.requestKey == key, self.loadedRequestSearch == search,
                  self.loadedFailedOnly == failedOnly
            else { return }
            self.isLoadingRequests = false
            self.requestMerger = merger
            if self.requestSessions != sessions { self.requestSessions = sessions }
            if reset {
                self.requestRows = rows
            } else {
                self.requestRows.append(contentsOf: rows)
            }
            self.requestTotal = self.requestRows.count
            self.requestCursor = nil
            self.searchHasMore = more
            self.searchedBackTo = backTo
            self.searchedRows = scanned
        }
    }

    /// The request log as one newest-first reader: every row of the query,
    /// or with a search the rows it matches plus — when the text names a
    /// project — that project's rows, read as their own stream because a
    /// request row carries no project of its own.
    nonisolated private static func requestReader(
        ledger: UsageEventLedger,
        aggregator: UsageDashboardAggregator,
        query: UsageDashboardQuery,
        plan: UsageRequestSearchPlan?,
        failedOnly: Bool
    ) async -> UsageRequestMerger {
        let filter = requestFilter(query, failedOnly: failedOnly)
        let base = await aggregator.ledgerProjects(for: query)
        var streams: [UsageRequestMerger.Stream] = []
        var projects: [[String]?] = []
        if let plan {
            let selected = query.project.map(UsageDashboardAggregator.projectKey)
            if let selected, plan.projects.contains(selected) {
                // The project the page is narrowed to matches: every row does.
                streams = [UsageRequestMerger.Stream()]
                projects = [base]
            } else {
                streams.append(UsageRequestMerger.Stream { plan.matches($0) })
                projects.append(base)
                if selected == nil, !plan.projects.isEmpty {
                    streams.append(UsageRequestMerger.Stream())
                    projects.append(await aggregator.ledgerProjects(forKeys: plan.projects, query: query))
                }
            }
        } else {
            streams = [UsageRequestMerger.Stream()]
            projects = [base]
        }
        let byStream = projects
        return UsageRequestMerger(streams: streams, pageSize: 500) { index, cursor in
            try await ledger.requestPage(filter, projects: byStream[index], after: cursor, pageSize: 500, includeTotal: false)
        }
    }

    // MARK: Export

    /// Save every request the filters and the search select as CSV, to the
    /// file the user picks — an explicit user save (`AGENTS.md` § 5).
    func exportRequestsCSV() {
        guard ledger != nil, !isExportingRequests else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = UsageRequestCSV.suggestedFileName(now: Date())
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.runExport(to: url)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    private func runExport(to url: URL) {
        guard let ledger else { return }
        let query = snapshot.query
        if let harnesses = query.harnesses, harnesses.isEmpty { return }
        let search = appliedRequestSearch
        let failedOnly = showsFailedOnly
        let options = snapshot.options
        let aggregator = self.aggregator
        let home = RealHomeDirectory.path
        isExportingRequests = true
        requestNotice = nil
        exportTask?.cancel()
        exportGeneration += 1
        let generation = exportGeneration
        exportTask = Task { [weak self] in
            let notice: String
            do {
                let sessions = await aggregator.requestSessionInfo(query)
                let plan = search.isEmpty
                    ? nil
                    : UsageRequestSearchPlan(text: search, models: options.models, projects: options.searchableProjects, sessions: sessions)
                let reader = await Self.requestReader(
                    ledger: ledger, aggregator: aggregator, query: query, plan: plan, failedOnly: failedOnly
                )
                // No scan budget: an export reads the whole query. It can be
                // long on a big ledger, so it stops at every page when the
                // user cancels or leaves the page (`cancelExport`).
                let rows = try await reader.next(count: UsageRequestCSV.rowLimit + 1)
                try Task.checkCancellation()
                let truncated = rows.count > UsageRequestCSV.rowLimit
                let kept = Array(rows.prefix(UsageRequestCSV.rowLimit))
                let project = query.project
                let text = await Task.detached(priority: .userInitiated) {
                    UsageRequestCSV.document(
                        kept.map { row in
                            let info = row.sessionId.flatMap { sessions[$0] }
                            return UsageRequestExportRow(row: row, sessionTitle: info?.title, projectPath: project ?? info?.projectPath)
                        },
                        homeDirectory: home
                    )
                }.value
                // A cancelled export writes nothing: the document is written
                // beside the chosen file and moved into place only if the
                // export is still wanted once it is complete. The write runs
                // off the main actor, so the cancellation reaches it through
                // a flag set by this task's handler.
                try Task.checkCancellation()
                let cancellation = UsageExportCancellation()
                try await withTaskCancellationHandler {
                    try await Task.detached(priority: .userInitiated) {
                        try UsageRequestCSV.write(text, to: url, isCancelled: { cancellation.isCancelled })
                    }.value
                } onCancel: {
                    cancellation.cancel()
                }
                let count = AppLocale.number(kept.count)
                notice = truncated
                    ? L10n.Workbench.Usage.Export.truncated(count: count, file: url.lastPathComponent)
                    : L10n.Workbench.Usage.Export.saved(count: count, file: url.lastPathComponent)
            } catch is CancellationError {
                notice = L10n.Workbench.Usage.Export.cancelled
            } catch {
                // A failure after a cancel (the read interrupted) is the cancel.
                notice = Task.isCancelled ? L10n.Workbench.Usage.Export.cancelled
                    : L10n.Workbench.Usage.Export.failed(reason: error.localizedDescription)
            }
            // The task reports what happened to the file, cancelled or not: a
            // cancel that came after the file was moved into place says
            // "saved". A newer export owns the card's state.
            guard let self, self.exportGeneration == generation else { return }
            self.isExportingRequests = false
            self.requestNotice = notice
            self.exportTask = nil
        }
    }

    /// Abandon the export in progress: the read stops at its next page and
    /// no file is written. The export's own task reports the outcome once
    /// it stops — "cancelled", or "saved" if the file was already in place.
    func cancelExport() {
        exportTask?.cancel()
    }

    // MARK: Trend split and year view

    /// The trend card switched its split. Model and project splits are read
    /// on demand; any other choice drops the read.
    func requestTrendBreakdown(dimension: UsageTrendDimension?, metric: UsageMetric?) {
        guard let dimension, dimension != .harness, let metric else {
            breakdownRequest = nil
            breakdownTask?.cancel()
            isLoadingTrendBreakdown = false
            return
        }
        // The same split again needs no read only while what is held is
        // current (or its read is already on the way) — not merely because
        // the dimension and metric match: a split read before new ledger
        // rows is not current and must be read again.
        if let requested = breakdownRequest, requested.dimension == dimension, requested.metric == metric {
            if isLoadingTrendBreakdown { return }
            if let held = trendBreakdown, let validity = trendBreakdownValidity,
               held.isCurrent(for: validity, dimension: dimension, metric: metric) {
                return
            }
        }
        breakdownRequest = (dimension, metric)
        loadTrendBreakdown()
    }

    private func loadTrendBreakdown() {
        guard let request = breakdownRequest else { return }
        breakdownTask?.cancel()
        isLoadingTrendBreakdown = true
        let snapshot = self.snapshot
        let aggregator = self.aggregator
        breakdownTask = Task { [weak self] in
            var breakdown = await aggregator.trendBreakdown(
                snapshot.query, trend: snapshot.trend, dimension: request.dimension, metric: request.metric
            )
            // Stamped with the snapshot it was read for, so the chart draws
            // it only over that snapshot's bars.
            breakdown?.validity = UsageTrendBreakdown.Validity(snapshot)
            guard let self, !Task.isCancelled else { return }
            self.isLoadingTrendBreakdown = false
            if self.trendBreakdown != breakdown { self.trendBreakdown = breakdown }
        }
    }

    /// The heatmap card switched to its year view.
    func loadYearHeatmapIfNeeded() {
        wantsYearHeatmap = true
        guard yearHeatmap == nil else { return }
        loadYearHeatmap()
    }

    private func loadYearHeatmap() {
        yearTask?.cancel()
        let query = snapshot.query
        let aggregator = self.aggregator
        yearTask = Task { [weak self] in
            let year = await aggregator.yearHeatmap(query)
            guard let self, !Task.isCancelled else { return }
            if self.yearHeatmap != year { self.yearHeatmap = year }
        }
    }

    // MARK: Queries

    private(set) var selectedDevices: UsageDeviceSelection = .all
    private(set) var deviceFilter = UsageDeviceFilter()
    /// Names for the request log's rows, by device id; empty while one
    /// device is in view.
    private(set) var requestDeviceNames: [String: String] = [:]

    func selectDevices(_ selection: UsageDeviceSelection) {
        guard selectedDevices != selection else { return }
        selectedDevices = selection
        updateDeviceNames()
        reload()
    }

    func setDevices(_ devices: [DeviceSyncDevice]) {
        guard deviceFilter.devices != devices else { return }
        deviceFilter = UsageDeviceFilter(devices: devices)
        updateDeviceNames()
        selectDevices(deviceFilter.valid(selectedDevices))
    }

    private func updateDeviceNames() {
        let names = deviceFilter.rowNames(in: selectedDevices)
        if names != requestDeviceNames { requestDeviceNames = names }
    }

    private func reload(silently: Bool = false) {
        generation &+= 1
        let generation = self.generation
        reloadTask?.cancel()
        if !silently { isLoading = true }
        let aggregator = self.aggregator
        let range = self.range
        let harnesses = selectedHarnesses.map { Array($0) }
        let model = selectedModel
        let project = selectedProject
        let custom = customRange
        let devices = selectedDevices
        let endsReading = groupTotalsArrived
        let started = ContinuousClock.now
        reloadTask = Task { [weak self] in
            let now = Date()
            let interval = await aggregator.interval(for: range, harnesses: nil, custom: custom, devices: devices, now: now)
            let query = UsageDashboardQuery(
                range: range, interval: interval, harnesses: harnesses, model: model, project: project, devices: devices
            )
            let next = await aggregator.snapshot(query, now: now)
            guard let self, !Task.isCancelled, generation == self.generation else { return }
            let applied = ContinuousClock.now
            self.apply(next)
            if endsReading, self.groupTotalsArrived {
                self.groupTotalsArrived = false
                self.isReadingGroupTotals = false
            }
            self.isLoading = false
            if UsageStallProbe.isEnabled {
                // The assignment's main-thread cost: until the run loop is free
                // again, i.e. after SwiftUI's update and the CA commit it drives.
                DispatchQueue.main.async {
                    let milliseconds = (ContinuousClock.now - applied) / .milliseconds(1)
                    FileHandle.standardOutput.write(Data(String(format: "VIBEBAR_USAGE_APPLY silent=%@ ms=%.1f\n", silently ? "true" : "false", milliseconds).utf8))
                }
            }
            if DemoMode.isEnabled {
                // Demo mode is the measuring mode (AGENTS.md § 7): one line
                // per query, filter change to assigned snapshot.
                let milliseconds = Int(((ContinuousClock.now - started) / .milliseconds(1)).rounded())
                FileHandle.standardOutput.write(Data("VIBEBAR_USAGE_TIMING range=\(range.rawValue) harnesses=\(harnesses?.count ?? -1) model=\(model != nil) project=\(project != nil) silent=\(silently) ms=\(milliseconds)\n".utf8))
            }
            await self.warmOtherRanges(model: model, project: project)
        }
    }

    /// Assign only a snapshot that differs from the one on screen: the
    /// background sweep re-reads every few seconds and an identical answer
    /// should not invalidate a single view.
    private func apply(_ next: UsageDashboardSnapshot) {
        var comparable = next
        comparable.generatedAt = snapshot.generatedAt
        if comparable != snapshot || !hasAppliedSnapshot {
            let previous = snapshot
            snapshot = next
            let validity = UsageTrendBreakdown.Validity(next)
            if trendBreakdownValidity != validity { trendBreakdownValidity = validity }
            hasAppliedSnapshot = true
            // The on-demand sections follow what they were read from — not
            // every re-read: a rolling window's end moves each pass while
            // the bars and the days stay the same.
            let narrowingMoved = previous.query.harnesses != next.query.harnesses
                || previous.query.model != next.query.model
                || previous.query.project != next.query.project
            // Like the year view, a new ledger revision re-reads the split.
            if breakdownRequest != nil, UsageTrendBreakdown.needsReload(previous: previous, next: next) {
                loadTrendBreakdown()
            }
            if wantsYearHeatmap, narrowingMoved || previous.ledgerRevision != next.ledgerRevision
                || !UsageDashboardCalendar.local.isDate(previous.generatedAt, inSameDayAs: next.generatedAt) {
                loadYearHeatmap()
            }
        }
        lastUpdatedAt = next.generatedAt
        // The request log follows the filters, the window's start and the
        // ledger's revision, and a user refresh; a background re-read that
        // moved none of them leaves the pages already loaded alone.
        let userRefresh = pendingUserRefresh
        pendingUserRefresh = false
        if wantsRequests,
           UsageRequestLogKey.needsReload(loaded: requestKey, next: UsageRequestLogKey(snapshot), userRefresh: userRefresh)
            || loadedRequestSearch != appliedRequestSearch {
            loadRequests(reset: true)
        }
    }

    @ObservationIgnored private var hasAppliedSnapshot = false


    /// Read the other ranges' ledger facts after the visible one landed, so
    /// switching range is a cache hit rather than a query.
    private func warmOtherRanges(model: String?, project: String?) async {
        let aggregator = self.aggregator
        let current = range
        let devices = selectedDevices
        let now = Date()
        var queries: [UsageDashboardQuery] = []
        for other in UsageDashboardRange.presets where other != current {
            let interval = await aggregator.interval(for: other, harnesses: nil, devices: devices, now: now)
            queries.append(UsageDashboardQuery(range: other, interval: interval, model: model, project: project, devices: devices))
        }
        await aggregator.warm(queries)
    }
}
