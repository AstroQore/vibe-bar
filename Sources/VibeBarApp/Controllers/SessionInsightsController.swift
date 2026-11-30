import AppKit
import Combine
import CryptoKit
import Foundation
import UserNotifications
import VibeBarCore

/// The session intelligence features' one owner on the app side: session
/// status and turn-end notifications, work categories, project suggestions
/// for sessions outside projects, and skill diagnostics.
///
/// Every judgement runs in Core actors (`SessionAttentionEvaluator`,
/// `SessionWorkCategoryEvaluator`, `ProjectAttributionRunner`,
/// `SkillDiagnosticsRunner`) behind `InsightModelClient`; this class feeds
/// them inputs it already has, off the main actor, and publishes finished
/// values once per change. Nothing here runs from a view's `body`.
///
/// Each feature is off until its switch in Settings (`ModelInsightSettings`)
/// is on; with the switch on and the model layer off, every feature still
/// works from its rules and sends nothing.
@MainActor
final class SessionInsightsController: ObservableObject {
    enum StatusFilter: Hashable {
        case needsMe
        case state(SessionAttentionState)
        case uncertain
    }

    struct WaitingItem: Identifiable, Equatable {
        let summary: SessionSummary
        let verdict: SessionAttentionVerdict
        var id: String { summary.id }
    }

    struct SuggestionItem: Identifiable, Equatable {
        let summary: SessionSummary
        let suggestion: ProjectAttributionSuggestion
        var id: String { summary.id }
    }

    enum SkillScan: Equatable {
        case idle
        case running
        /// `coveredSince` is set when the scan stopped short of the window.
        case done(scanned: Int, windowDays: Int, coveredSince: Date?)
    }

    @Published private(set) var settings: ModelInsightSettings
    @Published private(set) var attention: [String: SessionAttentionVerdict] = [:]
    @Published private(set) var waiting: [WaitingItem] = []
    @Published private(set) var statusCounts: [StatusFilter: Int] = [:]
    @Published var statusFilter: StatusFilter? {
        didSet { if statusFilter != oldValue { applyStatusFilter() } }
    }
    @Published private(set) var categoryReport: SessionWorkCategoryReport?
    @Published private(set) var categoryCoverage: (judged: Int, total: Int) = (0, 0)
    @Published private(set) var suggestions: [SuggestionItem] = []
    @Published private(set) var skillFindings: [SkillFinding] = []
    @Published private(set) var skillScan: SkillScan = .idle
    @Published private(set) var todayCounts: [InsightPurpose: Int] = [:]

    let client: InsightModelClient
    private let store: SessionInsightStore
    private let settingsStore: SettingsStore
    private let environmentBox: ModelGatewayEnvironmentBox
    private let notifier: QuotaAlertNotifier
    private let sessionIndex: () -> SharedSessionIndex
    /// Whether the Workbench window is visible, not miniaturized and not
    /// fully covered.
    private let workbenchOnScreen: () -> Bool
    /// The Sessions page is the Workbench page being shown.
    private var sessionsPageShown = false
    private var indexDiscoveryRequested = false
    /// Its own structure reader (no sidecar), so status parses never evict
    /// what the conversation pane keeps.
    private let structure = SessionStructureService(store: nil, configuration: .init(cacheCapacity: 4))
    private let attentionEvaluator: SessionAttentionEvaluator
    private let categoryEvaluator: SessionWorkCategoryEvaluator

    private weak var page: SessionsPageController?
    private var pageRows: [SessionManagerModel.Row] = []
    private var pageVisible = false
    private var trackedFromIndex: [SessionSummary] = []
    private var trackedFetchedAt: Date?
    private var cancellables: Set<AnyCancellable> = []
    private var pageCancellable: AnyCancellable?
    private var statusLoop: Task<Void, Never>?
    private var statusPass: Task<Void, Never>?
    private var categoryPass: Task<Void, Never>?
    private var suggestionPass: Task<Void, Never>?
    private var skillPass: Task<Void, Never>?
    private let evidenceCache = ProjectEvidenceCache()
    private var categoryCoverageState = WorkCategoryCoverage()
    private var categoryRowSignature: [String] = []
    private var categoryRetry: Task<Void, Never>?
    /// Which pass of each kind may still publish (`InsightPassTicket`).
    private var statusTicket = InsightPassTicket()
    private var categoryTicket = InsightPassTicket()
    private var suggestionTicket = InsightPassTicket()

    static let statusInterval: Duration = .seconds(15)
    static let indexRefreshInterval: TimeInterval = 120
    static let categoryRowLimit = 2_000
    nonisolated static let suggestionSessionLimit = 20
    static let skillWindowDays = 30
    static let skillPageSize = 1_000
    static let skillScanCeiling = 20_000

    init(
        settingsStore: SettingsStore,
        gateway: ModelGateway,
        environmentBox: ModelGatewayEnvironmentBox,
        notifier: QuotaAlertNotifier,
        sessionIndex: @escaping () -> SharedSessionIndex,
        workbenchOnScreen: @escaping () -> Bool,
        store: SessionInsightStore = SessionInsightStore()
    ) {
        self.workbenchOnScreen = workbenchOnScreen
        self.settingsStore = settingsStore
        self.environmentBox = environmentBox
        self.notifier = notifier
        self.sessionIndex = sessionIndex
        self.store = store
        self.settings = settingsStore.settings.modelEndpoints.insights
        let box = environmentBox
        let client = InsightModelClient(
            gateway: gateway,
            settings: { box.value.settings.insights },
            store: store
        )
        self.client = client
        let structure = self.structure
        self.attentionEvaluator = SessionAttentionEvaluator(client: client) { summary, idle in
            await SessionAttentionSignals.read(summary, secondsSinceWrite: idle, structure: structure)
        }
        self.categoryEvaluator = SessionWorkCategoryEvaluator(client: client, store: store)

        settingsStore.$settings
            .map(\.modelEndpoints.insights)
            .removeDuplicates()
            .sink { [weak self] insights in
                Task { @MainActor in self?.apply(insights) }
            }
            .store(in: &cancellables)
        // The model's availability for categories moved (master switch,
        // data class, route, endpoint, privacy): sessions so far only
        // estimated by rule are worth another pass.
        settingsStore.$settings
            .map { settings -> ModelGatewayEnvironment in
                var endpoints = settings.modelEndpoints
                endpoints.insights = .default
                return ModelGatewayEnvironment(settings: endpoints, privacyModeEnabled: settings.costData.privacyModeEnabled)
            }
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleCategories() }
            .store(in: &cancellables)
        Task { [weak self] in await self?.loadAssignments() }
    }

    /// Stops a pass and makes anything it had not published yet stale.
    private static func clear(_ pass: inout Task<Void, Never>?, _ ticket: inout InsightPassTicket) {
        pass?.cancel()
        pass = nil
        ticket.invalidate()
    }

    // MARK: Settings

    private func apply(_ insights: ModelInsightSettings) {
        let previous = settings
        settings = insights
        if !insights.sessionStatusEnabled {
            attention = [:]
            waiting = []
            statusCounts = [:]
            statusFilter = nil
        }
        if !insights.workCategoriesEnabled { categoryReport = nil }
        if !insights.projectAttributionEnabled { suggestions = [] }
        if !insights.skillDiagnosticsEnabled {
            skillPass?.cancel()
            skillFindings = []
            skillScan = .idle
        }
        if insights.turnEndNotificationsEnabled, !previous.turnEndNotificationsEnabled {
            notifier.requestAuthorizationIfNeeded()
        }
        if !insights.turnEndNotificationsEnabled, previous.turnEndNotificationsEnabled {
            // A pass already parsing or waiting on the model must not
            // announce (or record) anything once the switch is off.
            Self.clear(&statusPass, &statusTicket)
        }
        if !insights.workCategoriesEnabled { Self.clear(&categoryPass, &categoryTicket) }
        if !insights.projectAttributionEnabled { Self.clear(&suggestionPass, &suggestionTicket) }
        updateIndexDiscovery()
        updateStatusLoop()
        if insights.workCategoriesEnabled, !previous.workCategoriesEnabled { scheduleCategories() }
        if insights.projectAttributionEnabled, !previous.projectAttributionEnabled { scheduleSuggestions() }
    }

    /// Whether the decision model could answer for `purpose` right now.
    func modelUsable(_ purpose: InsightPurpose) -> Bool {
        environmentBox.value.allowsDecision(for: purpose)
    }

    func refreshTodayCounts() {
        Task { [weak self] in
            guard let self else { return }
            let counts = await self.client.todayCounts()
            if self.todayCounts != counts { self.todayCounts = counts }
        }
    }

    // MARK: Sessions page

    /// Called once when the Sessions page's models are built.
    func attach(page: SessionsPageController) {
        self.page = page
        pageCancellable = page.manager.$rows
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] rows in
                guard let self else { return }
                self.pageRows = rows
                self.scheduleStatusPass()
                self.scheduleCategories()
                self.scheduleSuggestions()
            }
    }

    /// The Sessions page's insight bar is on screen: keep statuses fresh.
    func pageAppeared() {
        pageVisible = true
        updateStatusLoop()
        scheduleStatusPass()
    }

    func pageDisappeared() {
        pageVisible = false
        updateStatusLoop()
    }

    /// The Sessions page itself (not only the insight strip) appeared or
    /// went away — a page switch inside the Workbench, or the window closing.
    func sessionsPage(shown: Bool) {
        sessionsPageShown = shown
        guard shown else { return }
        // Seen at once, so a turn that ends in the next few seconds was
        // observed running first.
        updateStatusLoop()
        scheduleStatusPass()
    }

    /// With notifications on, the shared index keeps discovering new
    /// sessions even when no page that reads it was opened: the
    /// coordinator's existing budgeted background passes, joined as their
    /// own consumer. Nothing else is scanned.
    private func updateIndexDiscovery() {
        let wanted = settings.turnEndNotificationsEnabled
        guard wanted != indexDiscoveryRequested else { return }
        indexDiscoveryRequested = wanted
        sessionIndex().refreshes?.setVisible(.notifications, wanted)
    }

    func select(_ summary: SessionSummary) {
        page?.manager.select(summary)
    }

    // MARK: Status

    private var statusWanted: Bool {
        (settings.sessionStatusEnabled && pageVisible) || settings.turnEndNotificationsEnabled
    }

    private func updateStatusLoop() {
        guard statusWanted else {
            statusLoop?.cancel()
            statusLoop = nil
            return
        }
        guard statusLoop == nil else { return }
        statusLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.scheduleStatusPass()
                try? await Task.sleep(for: Self.statusInterval)
            }
        }
    }

    private func scheduleStatusPass() {
        guard statusWanted, statusPass == nil else { return }
        let ticket = statusTicket.begin()
        statusPass = Task { [weak self] in
            await self?.runStatusPass(ticket: ticket)
            guard let self, self.statusTicket.isCurrent(ticket) else { return }
            self.statusPass = nil
        }
    }

    private func runStatusPass(ticket: UInt64) async {
        let now = Date()
        let tracked = settings.turnEndNotificationsEnabled ? await recentFromIndex(now: now) : []
        let plan = SessionStatusPassPlan.make(
            pageRows: pageRows.map(\.summary),
            pageVisible: pageVisible,
            statusEnabled: settings.sessionStatusEnabled,
            tracked: tracked,
            notificationsEnabled: settings.turnEndNotificationsEnabled,
            sessionsPageShown: sessionsPageShown,
            now: now
        )
        // An empty page still publishes: an empty board clears what an
        // earlier filter left in the counts and the group.
        let verdicts = plan.evaluate.isEmpty ? [:] : await attentionEvaluator.evaluate(plan.evaluate, now: now)
        guard !Task.isCancelled, statusTicket.isCurrent(ticket) else { return }
        if settings.sessionStatusEnabled, let board = plan.board(from: verdicts) { publish(board) }
        if !plan.notify.isEmpty { await announceTurnEnds(verdicts, summaries: plan.notify, now: now, ticket: ticket) }
    }

    /// Recent Claude Code and Codex sessions from the shared index, for
    /// turn-end notifications while the Sessions page is closed. Re-read
    /// every couple of minutes; a session the index has not seen yet is
    /// tracked from its next index pass.
    private func recentFromIndex(now: Date) async -> [SessionSummary] {
        if let at = trackedFetchedAt, now.timeIntervalSince(at) < Self.indexRefreshInterval { return trackedFromIndex }
        trackedFetchedAt = now
        guard let service = sessionIndex().service else { return trackedFromIndex }
        let since = now.addingTimeInterval(-SessionAttentionRules.endedAfter)
        let page = try? await SessionVisibleRows.page(service, providers: [.claude, .codex], since: since, limit: 40)
        trackedFromIndex = page?.summaries ?? trackedFromIndex
        return trackedFromIndex
    }

    private func publish(_ board: SessionAttentionBoard) {
        if attention != board.verdicts { attention = board.verdicts }
        var counts: [StatusFilter: Int] = [:]
        for (state, count) in board.counts { counts[.state(state)] = count }
        if board.needsUser > 0 { counts[.needsMe] = board.needsUser }
        if board.uncertain > 0 { counts[.uncertain] = board.uncertain }
        let waitingNow = board.waiting.compactMap { summary in
            board.verdicts[summary.id].map { WaitingItem(summary: summary, verdict: $0) }
        }
        if waiting != waitingNow { waiting = waitingNow }
        if statusCounts != counts { statusCounts = counts }
        applyStatusFilter()
    }

    private func applyStatusFilter() {
        guard let list = page?.list else { return }
        guard let filter = statusFilter, settings.sessionStatusEnabled else {
            if list.statusFilterIDs != nil { list.statusFilterIDs = nil }
            return
        }
        let ids = Set(attention.compactMap { id, verdict -> String? in
            switch filter {
            case .needsMe: return !verdict.isUncertain && verdict.state.needsUser ? id : nil
            case let .state(state): return !verdict.isUncertain && verdict.state == state ? id : nil
            case .uncertain: return verdict.isUncertain ? id : nil
            }
        })
        if list.statusFilterIDs != ids { list.statusFilterIDs = ids }
    }

    private func announceTurnEnds(_ verdicts: [String: SessionAttentionVerdict], summaries: [SessionSummary], now: Date, ticket: UInt64) async {
        let displayedID = page?.displayedID
        let appActive = NSApp.isActive
        let onScreen = workbenchOnScreen()
        let shown = sessionsPageShown
        let observations = summaries.compactMap { summary -> (String, SessionSummary, SessionAttentionVerdict)? in
            verdicts[summary.id].map { (SessionInsightKey.of(summary), summary, $0) }
        }
        let inputs = observations.map { key, summary, verdict in
            SessionTurnAnnouncements.Observation(key: key, verdict: verdict, isBeingViewed: SessionViewing.isViewing(
                sessionID: summary.id, displayedID: displayedID,
                appActive: appActive, windowOnScreen: onScreen, sessionsPageShown: shown
            ))
        }
        // Read the switch now, after the awaits: it may have been turned off
        // while the pass parsed or waited on the model.
        let enabled = settings.turnEndNotificationsEnabled && statusTicket.isCurrent(ticket)
        let deliver = store.update { state in
            SessionTurnAnnouncements.commit(inputs, gate: &state.notifications, notificationsEnabled: enabled, now: now)
        }
        for index in deliver {
            guard settings.turnEndNotificationsEnabled, statusTicket.isCurrent(ticket) else { return }
            let (key, summary, verdict) = observations[index]
            await notifier.deliverSessionWaiting(key: key, summary: summary, state: verdict.state)
        }
    }

    // MARK: Work categories

    /// The list's structure stats filled in for more rows (its background
    /// worker parses what the sidecar lacked): re-run the category pass,
    /// debounced; only sessions new or changed since the last pass are
    /// judged (`WorkCategoryCoverage`, plus the evaluator's fingerprint
    /// cache).
    func listingsChanged() {
        scheduleCategories()
    }

    private func scheduleCategories() {
        guard settings.workCategoriesEnabled, let page else { return }
        guard !pageRows.isEmpty else {
            // Nothing listed: an empty card, and no earlier pass may land.
            Self.clear(&categoryPass, &categoryTicket)
            let empty = SessionWorkCategoryReport.build([])
            if categoryReport != empty { categoryReport = empty }
            if categoryCoverage != (0, 0) { categoryCoverage = (0, 0) }
            categoryRowSignature = []
            return
        }
        categoryPass?.cancel()
        let ticket = categoryTicket.begin()
        let summaries = pageRows.prefix(Self.categoryRowLimit).map(\.summary)
        let structure = page.structure
        let evaluator = categoryEvaluator
        let client = self.client
        categoryPass = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard !Task.isCancelled else { return }
            let gathered = await Self.categoryMetadata(summaries: summaries, structure: structure)
            let modelAvailable = await client.skipReason(for: .workCategory) == nil
            guard !Task.isCancelled, let self, self.settings.workCategoriesEnabled, self.categoryTicket.isCurrent(ticket) else { return }
            let signature = summaries.map(\.id)
            if self.categoryCoverageState.pending(gathered.metadata, modelAvailable: modelAvailable).isEmpty,
               signature == self.categoryRowSignature, self.categoryReport != nil {
                return
            }
            let verdicts = await evaluator.categorize(gathered.metadata, now: Date())
            guard !Task.isCancelled, self.settings.workCategoriesEnabled, self.categoryTicket.isCurrent(ticket) else { return }
            let report = SessionWorkCategoryReport.build(gathered.metadata.map { item in
                let stat = gathered.stats[item.key]
                return SessionWorkCategoryReport.Entry(
                    verdict: verdicts[item.key],
                    costUSD: stat?.estimatedCostUSD,
                    tokens: stat?.totalTokens ?? 0,
                    hasUnpricedUsage: stat?.hasUnpricedUsage ?? false
                )
            })
            self.categoryCoverageState.record(gathered.metadata, verdicts: verdicts)
            self.categoryRowSignature = signature
            if self.categoryReport != report { self.categoryReport = report }
            if self.categoryCoverage != (gathered.metadata.count, summaries.count) {
                self.categoryCoverage = (gathered.metadata.count, summaries.count)
            }
            await self.scheduleCategoryRetryAfterCooldown()
        }
    }

    /// A cool-down left rule-only estimates behind: look again once it
    /// ends (still within the day's cap, which `InsightModelClient` keeps).
    private func scheduleCategoryRetryAfterCooldown() async {
        guard case let .coolingDown(until) = await client.skipReason(for: .workCategory) else { return }
        categoryRetry?.cancel()
        let wait = max(1, until.timeIntervalSinceNow + 1)
        categoryRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.scheduleCategories()
        }
    }

    /// Stats from the structure sidecar (no parse) and log fingerprints, off
    /// the main actor.
    private nonisolated static func categoryMetadata(
        summaries: [SessionSummary],
        structure: SessionStructureService
    ) async -> (metadata: [SessionWorkMetadata], stats: [String: SessionStats]) {
        let listings = await structure.listings(for: summaries)
        return await Task.detached(priority: .utility) { () -> ([SessionWorkMetadata], [String: SessionStats]) in
            var metadata: [SessionWorkMetadata] = []
            var stats: [String: SessionStats] = [:]
            for summary in summaries {
                guard let listing = listings[summary.sourcePath],
                      let print = SessionFileFingerprint.of(path: summary.sourcePath)
                else { continue }
                let key = SessionInsightKey.of(summary)
                stats[key] = listing.stats
                metadata.append(SessionWorkMetadata(
                    key: key,
                    fingerprint: "\(print.mtimeNs):\(print.size)",
                    title: SessionDisplayTitle.resolve(summary: summary, listingTitle: listing.stats.title),
                    projectDir: summary.projectDir,
                    stats: listing.stats
                ))
            }
            return (metadata, stats)
        }.value
    }

    // MARK: Project suggestions

    private func scheduleSuggestions() {
        guard settings.projectAttributionEnabled, let page else { return }
        guard !pageRows.isEmpty else {
            Self.clear(&suggestionPass, &suggestionTicket)
            if !suggestions.isEmpty { suggestions = [] }
            return
        }
        suggestionPass?.cancel()
        let ticket = suggestionTicket.begin()
        let rows = pageRows
        let structure = self.structure
        let client = self.client
        let store = self.store
        let evidenceCache = self.evidenceCache
        var previews: [String: String] = [:]
        for row in rows where row.project == .projectless {
            if let preview = page.list.listing(for: row.summary)?.firstPromptPreview { previews[row.summary.id] = preview }
        }
        suggestionPass = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            let decided = store.snapshot().attributions
            let input = Self.SuggestionInput(rows: rows, previews: previews, decided: decided)
            let (evidence, candidates, byKey) = await Self.suggestionEvidence(input, structure: structure, cache: evidenceCache)
            guard !Task.isCancelled else { return }
            let found = await ProjectAttributionRunner.suggest(evidence, candidates: candidates, client: client, homeDirectory: RealHomeDirectory.path)
            guard !Task.isCancelled, let self, self.settings.projectAttributionEnabled, self.suggestionTicket.isCurrent(ticket) else { return }
            // Answers given while this pass ran are read again here.
            let open = ProjectAttributionSuggestion.undecided(found, decided: store.snapshot().attributions)
            let items = open.compactMap { suggestion in byKey[suggestion.key].map { SuggestionItem(summary: $0, suggestion: suggestion) } }
            if self.suggestions != items { self.suggestions = items }
        }
    }

    private struct SuggestionInput: Sendable {
        let rows: [SessionManagerModel.Row]
        let previews: [String: String]
        let decided: [String: ProjectAttributionDecision]
    }

    /// Candidates (folders other listed sessions ran in, most recent first)
    /// and evidence for the most recent undecided sessions outside projects:
    /// their titles, first prompts, and the paths their prompts and tool
    /// calls used. Off the main actor, and cached per log fingerprint.
    private nonisolated static func suggestionEvidence(
        _ input: SuggestionInput,
        structure: SessionStructureService,
        cache: ProjectEvidenceCache
    ) async -> ([ProjectAttributionEvidence], [ProjectCandidate], [String: SessionSummary]) {
        let home = RealHomeDirectory.path
        let signals = SessionProjectlessSignalsCache.shared.current
        var candidates: [ProjectCandidate] = []
        var seenPaths = Set<String>()
        for row in input.rows {
            guard case .named = row.project, let dir = row.summary.projectDir,
                  SessionProjectScope.normalized(dir) != SessionProjectScope.normalized(home)
            else { continue }
            let candidate = ProjectCandidate(path: dir)
            if seenPaths.insert(candidate.path).inserted { candidates.append(candidate) }
        }
        let outside = input.rows
            .filter { $0.project == .projectless && input.decided[SessionInsightKey.of($0.summary)] == nil }
            .prefix(suggestionSessionLimit)
        var evidence: [ProjectAttributionEvidence] = []
        var byKey: [String: SessionSummary] = [:]
        for row in outside {
            if Task.isCancelled { break }
            let summary = row.summary
            let key = SessionInsightKey.of(summary)
            byKey[key] = summary
            let token = SessionFileFingerprint.of(path: summary.sourcePath).map { "\($0.mtimeNs):\($0.size)" } ?? "-"
            if let cached = await cache.evidence(for: key, token: token) {
                evidence.append(cached)
                continue
            }
            var texts = [input.previews[summary.id], summary.title].compactMap { $0 }
            if summary.sizeBytes <= 8 * 1024 * 1024, SessionStructureService.supports(summary.provider),
               let parsed = await structure.structure(for: summary, detail: .full) {
                for turn in parsed.turns.prefix(40) {
                    if let prompt = turn.prompt.text { texts.append(String(prompt.prefix(2_000))) }
                    for step in turn.steps.prefix(80) { if let args = step.argsSummary { texts.append(args) } }
                }
            }
            let paths = texts.flatMap { ProjectAttributionRules.paths(in: $0, homeDirectory: home) }
                .filter { !SessionProjectScope.isProjectlessDirectory($0, signals: signals) }
            let item = ProjectAttributionEvidence(
                key: key, title: summary.title, mentionedPaths: paths,
                texts: Array(texts.prefix(3)).map { String($0.prefix(400)) }
            )
            await cache.store(item, for: key, token: token)
            evidence.append(item)
        }
        return (evidence, candidates, byKey)
    }

    func accept(_ item: SuggestionItem) {
        record(item, ProjectAttributionDecision(choice: .accepted, projectPath: item.suggestion.project.path, decidedAt: Date()))
    }

    func ignore(_ item: SuggestionItem) {
        record(item, ProjectAttributionDecision(choice: .ignored, projectPath: nil, decidedAt: Date()))
    }

    private func record(_ item: SuggestionItem, _ decision: ProjectAttributionDecision) {
        // On disk before anything else happens; a pass already running
        // cannot publish this suggestion again.
        store.recordAttribution(decision, for: item.suggestion.key)
        Self.clear(&suggestionPass, &suggestionTicket)
        suggestions.removeAll { $0.id == item.id }
        Task { [weak self] in await self?.loadAssignments() }
    }

    /// Accepted suggestions become `SessionProjectlessSignals.assignedProjects`,
    /// so the Sessions page groups those sessions under their project.
    private func loadAssignments() async {
        let decided = store.snapshot().attributions
        var assigned: [String: String] = [:]
        for (key, decision) in decided where decision.choice == .accepted {
            if let path = decision.projectPath { assigned[key] = path }
        }
        if SessionProjectlessSignalsCache.shared.setAssignments(assigned) {
            page?.manager.projectAssignmentsChanged()
        }
    }

    // MARK: Skills

    func runSkillDiagnostics(skills: [Skill]) {
        guard settings.skillDiagnosticsEnabled else { return }
        skillPass?.cancel()
        skillScan = .running
        let subjects = skills.map {
            SkillDiagnosticSubject(id: $0.id.rawValue, name: $0.name, description: $0.description, installedAt: $0.installedAt)
        }
        let client = self.client
        let indexService = sessionIndex().service
        let days = Self.skillWindowDays
        skillPass = Task { [weak self] in
            var usage: SkillUsageFacts?
            if let indexService {
                let now = Date()
                let since = now.addingTimeInterval(-Double(days) * 86_400)
                // Page through the whole window, up to a ceiling; a window
                // with more sessions than that is reported as covering only
                // back to the oldest session read.
                var summaries: [SessionSummary] = []
                var truncated = false
                var offset = 0
                while !Task.isCancelled {
                    guard let page = try? await SessionVisibleRows.page(indexService, since: since, offset: offset, limit: Self.skillPageSize) else {
                        truncated = offset > 0
                        break
                    }
                    summaries += page.summaries
                    offset += page.summaries.count
                    if page.summaries.isEmpty || offset >= page.totalCount { break }
                    if offset >= Self.skillScanCeiling {
                        truncated = true
                        break
                    }
                }
                let readable = summaries.filter { SessionActivityScanner.supports($0.provider) }
                if !readable.isEmpty {
                    let covered = SkillUsageFacts.coveredDays(
                        requestedDays: days, truncated: truncated,
                        oldestScanned: summaries.compactMap(\.lastActiveAt).min(), now: now
                    )
                    let tallies = await SessionActivityStore().tallies(for: readable)
                    usage = SkillUsageFacts.from(
                        Array(tallies.values), windowDays: covered,
                        since: now.addingTimeInterval(-Double(covered) * 86_400)
                    )
                }
            }
            guard !Task.isCancelled else { return }
            let findings = await SkillDiagnosticsRunner.run(skills: subjects, usage: usage, client: client, now: Date())
            guard !Task.isCancelled, let self, self.settings.skillDiagnosticsEnabled else { return }
            self.skillFindings = findings.sorted { ($0.skillName.lowercased(), $0.id) < ($1.skillName.lowercased(), $1.id) }
            self.skillScan = .done(
                scanned: usage?.sessionsScanned ?? 0,
                windowDays: usage?.windowDays ?? days,
                coveredSince: usage.flatMap { $0.windowDays < days ? Date().addingTimeInterval(-Double($0.windowDays) * 86_400) : nil }
            )
        }
    }

    // MARK: Lifetime

    func stop() {
        statusLoop?.cancel()
        statusLoop = nil
        statusPass?.cancel()
        categoryPass?.cancel()
        suggestionPass?.cancel()
        skillPass?.cancel()
        categoryRetry?.cancel()
        store.flush()
    }
}

// MARK: - Notifications

extension QuotaAlertNotifier {
    /// Posts "a session is waiting for you", through the permission quota
    /// alerts already hold (asked for when the user turns the switch on).
    /// The body is the session's title, masked like any logged text.
    func deliverSessionWaiting(key: String, summary: SessionSummary, state: SessionAttentionState) async {
        guard Self.isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = SessionInsightStrings.notificationTitle(harness: summary.effectiveHarness.displayName, state: state)
        content.body = InsightText.excerpt(summary.title, limit: 120) ?? ""
        let request = UNNotificationRequest(
            identifier: "session-waiting." + SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined(),
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
        } catch {
            SafeLog.warn("Posting a session notification failed: \(SafeLog.sanitize(error.localizedDescription))")
        }
    }
}

/// Project-suggestion evidence per session, kept while the log is unchanged
/// so a list refresh does not re-read sessions outside projects.
actor ProjectEvidenceCache {
    private var entries: [String: (token: String, evidence: ProjectAttributionEvidence)] = [:]

    func evidence(for key: String, token: String) -> ProjectAttributionEvidence? {
        guard let entry = entries[key], entry.token == token else { return nil }
        return entry.evidence
    }

    func store(_ evidence: ProjectAttributionEvidence, for key: String, token: String) {
        if entries.count > 500 { entries.removeAll() }
        entries[key] = (token, evidence)
    }
}
