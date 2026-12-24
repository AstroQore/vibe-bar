import AppKit
import Combine
import Foundation
import Observation
import VibeBarCore

/// The Sessions page, as three narrow models over the one
/// `SessionManagerModel` that owns the index.
///
/// `SessionManagerModel` keeps everything it already did well — paging the
/// index, search, the label scan, deletion, resume — and the page's columns
/// read the parts they draw from models of their own: the harness column
/// from `SessionNavigationModel`, the list from `SessionListModel`, the
/// conversation from `SessionConversationModel` (Core). Each is
/// `@Observable`, so a scan's progress ticking in the toolbar no longer
/// re-evaluates the list, and a stats batch landing in the list no longer
/// re-evaluates the conversation.
@MainActor
@Observable
final class SessionsPageController {
    enum ViewMode: String, Hashable {
        case turns
        case raw
    }

    @ObservationIgnored let manager: SessionManagerModel
    @ObservationIgnored let structure: SessionStructureService
    /// Session status, work categories and project suggestions
    /// (`SessionInsightsController`); set when the page is built.
    @ObservationIgnored var insights: SessionInsightsController?
    let navigation: SessionNavigationModel
    let list: SessionListModel
    let conversation: SessionConversationModel
    let exporter: SessionMarkdownExporter
    /// The session from another device the pane shows instead of a local
    /// conversation; `nil` while a local one is open.
    private(set) var remote: RemoteSessionModel?

    /// Turns or the raw transcript. Sticky across sessions; a provider the
    /// turn view cannot read always shows the transcript.
    var viewMode: ViewMode = .turns {
        didSet {
            guard viewMode != oldValue else { return }
            transcriptFollowsPane()
        }
    }

    /// The reader's own choice for the two side columns; nil follows the
    /// window width.
    var railCollapsedChoice: Bool?
    var outlineVisibleChoice: Bool?
    /// The page's last measured width, for the toolbar's outline button to
    /// decide between the column and a popover. Not observed: nothing draws
    /// from it.
    @ObservationIgnored var pageWidth: CGFloat = 0

    /// Mirrors the manager's `projectScopeGeneration` as observable state so
    /// the masthead's project chip re-renders when the projectless signals
    /// change, as the list rows already do.
    private(set) var projectScopeGeneration: UInt64 = 0
    private(set) var conversationCanDelete = false
    @ObservationIgnored private var mastheadProjectCache: (
        id: String, projectDir: String?, generation: UInt64, bucket: SessionManagerModel.ProjectBucket
    )?

    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored private var paging = SessionListAutoPaging()
    @ObservationIgnored private var needsConversationResume = false

    init(manager: SessionManagerModel, structure: SessionStructureService, detail: SessionDetailStatsService? = nil) {
        self.manager = manager
        self.structure = structure
        self.navigation = SessionNavigationModel(structure: structure) { [weak manager] in
            await manager?.listedSourcePathsByHarness() ?? SessionListedPaths()
        }
        self.list = SessionListModel(structure: structure)
        self.exporter = SessionMarkdownExporter(manager: manager, structure: structure)
        self.conversation = SessionConversationModel(
            source: SessionStructureConversationSource(
                service: structure,
                reviews: { [weak manager] summary in
                    await manager?.reviews(for: summary) ?? .empty
                },
                indexedSummary: { [weak manager] provider, sessionID in
                    await manager?.indexedSummary(provider: provider, sessionID: sessionID)
                },
                detail: detail
            ),
            rendering: SessionConversationTextRendering.pane
        )
        manager.loadsTranscriptOnSelect = { [weak self] summary in
            guard let self else { return true }
            return self.viewMode == .raw || !SessionStructureService.supports(summary.provider)
        }
        conversation.onShow = { [weak self] summary in
            guard let self else { return }
            self.conversationCanDelete = summary.map { row in
                self.manager.selection?.id == row.id ? self.manager.selectionCanDelete : self.manager.isDeletable(row)
            } ?? false
            self.transcriptFollowsPane()
        }
        list.onListingsChanged = { [weak self] in
            self?.navigation.scheduleThreadCountRefresh()
            self?.insights?.listingsChanged()
        }
        list.onRowsChanged = { [weak self] rows in self?.selectFirstRowInDemo(rows) }
        list.onRebuilt = { [weak self] given, shown, firstID in
            self?.continuePaging(given: given, shown: shown, firstID: firstID)
        }
        manager.selectsFirstSummaryInDemo = false
        wire()
    }

    private func wire() {
        manager.$rows
            .sink { [weak self] rows in self?.list.ingest(rows) }
            .store(in: &cancellables)
        manager.$searchText
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .removeDuplicates()
            .sink { [weak self] searching in self?.list.setSearching(searching) }
            .store(in: &cancellables)
        manager.$groupByProject
            .removeDuplicates()
            .sink { [weak self] grouped in self?.list.setGrouped(grouped) }
            .store(in: &cancellables)
        manager.$harnessCounts
            .sink { [weak self] counts in
                self?.navigation.update(counts: counts)
            }
            .store(in: &cancellables)
        // Replacing a source can leave every displayed count unchanged.
        // Path membership follows index contents, not count publications.
        manager.$indexGeneration
            .removeDuplicates()
            .sink { [weak self] _ in self?.navigation.invalidateListedPaths() }
            .store(in: &cancellables)
        manager.$harnessFilter
            .sink { [weak self] filter in self?.navigation.update(selection: filter) }
            .store(in: &cancellables)
        // `@Published` fires in `willSet`, before the manager has set the
        // focus that goes with the selection; one hop to the next turn of
        // the main queue reads both settled.
        manager.$selection
            .removeDuplicates { $0?.id == $1?.id }
            .receive(on: RunLoop.main)
            .sink { [weak self] selection in
                guard let self, selection?.id == self.manager.selection?.id else { return }
                if selection != nil, self.remote != nil {
                    self.remote?.cancel()
                    self.remote = nil
                }
                // A click on a Claude subagent row selects its parent and
                // opens the thread in the same turn; the parent arriving
                // here a turn later must not replace that thread.
                if let selection, self.conversation.trail.last?.id == selection.id { return }
                self.conversation.open(selection)
                // A row picked out of a full-text result opens on the turn
                // that holds the term, with the term tinted there.
                self.conversation.focusSearch(self.manager.focusSeq != nil ? self.manager.searchText : nil)
            }
            .store(in: &cancellables)
        // Clearing the search clears what it marked.
        manager.$searchText
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self] _ in self?.conversation.focusSearch(nil) }
            .store(in: &cancellables)
        // A change of harness settings can move a session in or out of
        // "outside projects"; the rows carry the answer, so rebuild them.
        manager.$projectScopeGeneration
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] generation in
                self?.list.invalidateProjectScope()
                self?.projectScopeGeneration = generation
            }
            .store(in: &cancellables)
    }

    /// A demo launch opens the first listed session once its stats have
    /// folded the list, so a capture shows a conversation.
    private func selectFirstRowInDemo(_ rows: [SessionListModel.DisplayRow]) {
        if DemoMode.isEnabled, remote == nil, manager.selection == nil, let pick = DeviceSyncDemo.remoteSessionPick,
           let row = rows.filter(\.row.isRemote).dropFirst(pick).first {
            select(row)
            return
        }
        guard DemoMode.isEnabled, manager.selection == nil, remote == nil, let first = rows.first(where: { !$0.row.isRemote }),
              first.listing != nil || !SessionStructureService.supports(first.summary.provider)
        else { return }
        manager.select(first.row)
    }

    /// The page left the screen (another Workbench page was chosen): the
    /// manager ends its observations and the list stops its periodic
    /// re-ask. `activate()` starts both again.
    func deactivate() {
        manager.deactivate()
        list.pause()
    }

    func activate() {
        manager.activate()
        list.resume()
        navigation.scheduleThreadCountRefresh()
        if needsConversationResume {
            needsConversationResume = false
            conversation.resumeLoading()
        }
    }

    func stop() {
        remote?.cancel()
        exporter.cancel()
        manager.stop()
        list.stop()
        needsConversationResume = needsConversationResume || conversation.phase == .loading
        conversation.stop()
        navigation.stop()
    }

    /// A page the thread filters hid entirely brings no new last row into
    /// view to ask for the next one; ask for it here.
    private func continuePaging(given: Int, shown: Int, firstID: String?) {
        let searching = !manager.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if paging.shouldLoadMore(sourceCount: given, visibleCount: shown, firstID: firstID, hasMore: manager.hasMoreSummaries && !searching) {
            manager.loadMoreSummaries()
        }
    }

    /// The session the conversation pane shows — the list highlights it.
    var displayedID: String? { remote?.id ?? conversation.summary?.id }

    /// The project the masthead shows for `summary`. Reading the generation
    /// subscribes the caller to signal refreshes; the placement itself is
    /// decided once per session and generation, not on every render.
    func mastheadProject(for summary: SessionSummary) -> SessionManagerModel.ProjectBucket {
        let generation = projectScopeGeneration
        if let cached = mastheadProjectCache, cached.id == summary.id,
           cached.projectDir == summary.projectDir, cached.generation == generation {
            return cached.bucket
        }
        let bucket = SessionManagerModel.projectBucket(for: summary)
        mastheadProjectCache = (summary.id, summary.projectDir, generation, bucket)
        return bucket
    }

    /// The Raw view reads the session the pane shows, which is not the
    /// selection while a thread opened from it is on screen: reading the
    /// selection put the parent's log under the thread's masthead.
    private func transcriptFollowsPane() {
        guard let shown = conversation.summary else { return }
        guard viewMode == .raw || !SessionStructureService.supports(shown.provider) else { return }
        manager.loadTranscript(for: shown)
    }

    func select(_ row: SessionListModel.DisplayRow) {
        if let device = row.row.device, device.isRemote {
            guard remote?.id != row.id else { return }
            // Local actions must never target the conversation behind the remote pane.
            manager.select(nil)
            remote?.cancel()
            remote = RemoteSessionModel(row: DeviceSyncSessionRow(summary: row.summary, source: device, hasTranscript: true),
                                        sync: manager.deviceSync)
            remote?.load()
            return
        }
        if remote != nil {
            remote?.cancel()
            remote = nil
        }
        guard ClaudeSubagentFiles.isSubagentSummary(row.summary) else {
            let sameSession = SessionRowClick.refreshesSearchFocusDirectly(
                rowID: row.id, selectedID: manager.selection?.id
            )
            switch SessionRowClick.route(rowID: row.id, selectedID: manager.selection?.id, shownID: displayedID) {
            case .select:
                manager.select(row.row)
            case .reopen:
                // The pane shows a thread opened from this session; the
                // selection is already this row, so it will not fire again.
                conversation.open(manager.selection ?? row.summary)
            }
            // Reselecting the open session never reaches the selection
            // publisher; apply the focus this row carries here instead (a
            // full-text hit's term, or none for a plain row).
            if sameSession {
                conversation.focusSearch(row.row.matchedSeq != nil ? manager.searchText : nil)
            }
            return
        }
        // Not an indexed session: the pane opens it as a thread of its
        // parent, and the list selection stays where it was.
        guard let parent = list.parent(of: row) else { return }
        if manager.selection?.id != parent.id { manager.select(parent) }
        conversation.openThread(row.summary, from: parent)
    }

    // MARK: Harness column

    /// A plain click shows one harness (or every harness again, when it was
    /// the only one shown); ⌘-click adds or removes it.
    func selectHarness(_ harness: Harness, extending: Bool) {
        if extending {
            manager.toggleHarness(harness)
        } else if manager.harnessFilter == [harness] {
            manager.setHarnessFilter(nil)
        } else {
            manager.setHarnessFilter([harness])
        }
    }

    func selectAllHarnesses() {
        manager.setHarnessFilter(nil)
    }

    // MARK: Conversation actions

    /// A full-text hit opened this session; the hit is a message of the raw
    /// transcript, so that is where it can be shown.
    var hasSearchFocus: Bool { manager.focusSeq != nil }

    func showSearchHit() {
        viewMode = .raw
    }
}

// MARK: - Harness column

@MainActor
@Observable
final class SessionNavigationModel {
    struct Entry: Identifiable, Equatable {
        let harness: Harness
        let count: Int
        /// Subagent, fork and agent threads among `count`, as far as the
        /// structure sidecar has parsed.
        let threads: Int

        var id: String { harness.rawValue }
    }

    private(set) var entries: [Entry] = []
    private(set) var total = 0
    private(set) var threadTotal = 0
    /// Mirrors `SessionManagerModel.harnessFilter`: nil is every harness.
    private(set) var selection: Set<Harness>?

    @ObservationIgnored private let structure: SessionStructureService
    /// The index's listed logs by harness, the set thread counts are taken
    /// within. Read once per index generation.
    @ObservationIgnored private let listedPaths: @Sendable () async -> SessionListedPaths
    @ObservationIgnored private var listedPathsCache: SessionListedPaths?
    @ObservationIgnored private var counts: [Harness: Int] = [:]
    @ObservationIgnored private var threadCounts: [Harness: Int] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    init(structure: SessionStructureService, listedPaths: @escaping @Sendable () async -> SessionListedPaths) {
        self.structure = structure
        self.listedPaths = listedPaths
    }

    func invalidateListedPaths() {
        listedPathsCache = nil
        refreshTask?.cancel()
        refreshTask = nil
        scheduleThreadCountRefresh()
    }

    func update(counts: [Harness: Int]) {
        self.counts = counts
        rebuild()
    }

    func update(selection: Set<Harness>?) {
        guard selection != self.selection else { return }
        self.selection = selection
    }

    func isSelected(_ harness: Harness) -> Bool {
        guard let selection else { return false }
        return selection.contains(harness)
    }

    var isAllSelected: Bool { selection == nil }

    /// Thread counts come from the sidecar, which the list fills as it
    /// reads stats; re-reading it is one grouped query, debounced so a
    /// stream of stats batches costs one.
    func scheduleThreadCountRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self, structure, listedPaths] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            let listed: SessionListedPaths
            if let cached = self.listedPathsCache {
                listed = cached
            } else {
                listed = await listedPaths()
                guard !Task.isCancelled else { return }
                self.listedPathsCache = listed
            }
            let threads = await structure.threadCounts(visiblePaths: listed.paths, kitThreadPaths: listed.kitThreads)
            guard !Task.isCancelled else { return }
            self.refreshTask = nil
            guard threads != self.threadCounts else { return }
            self.threadCounts = threads
            self.rebuild()
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func rebuild() {
        let present = Harness.allCases.filter { (counts[$0] ?? 0) > 0 }
        let next = present.map { harness in
            Entry(
                harness: harness,
                count: counts[harness] ?? 0,
                // Counted within the same listed rows as `count`.
                threads: min(threadCounts[harness] ?? 0, counts[harness] ?? 0)
            )
        }
        if next != entries { entries = next }
        let sum = next.reduce(0) { $0 + $1.count }
        if sum != total { total = sum }
        let threads = next.reduce(0) { $0 + $1.threads }
        if threads != threadTotal { threadTotal = threads }
    }
}

// MARK: - Session list

/// The rows the Sessions list draws: the manager's rows, with each one's
/// stats (tokens, cost, kind, parent) filled in from the structure sidecar
/// in the background, and threads folded under the session that started
/// them (`SessionThreadTree`).
///
/// Stats arrive in two passes per batch of rows — whatever the sidecar
/// already holds (one query, no parse), then a bounded parse of the misses
/// in small chunks — and each landing is coalesced into one rebuild, which
/// runs off the main actor. A row whose stats never arrive (an unsupported
/// provider, a file over the batch limit) simply shows none.
@MainActor
@Observable
final class SessionListModel {
    struct DisplayRow: Identifiable, Equatable {
        let row: SessionManagerModel.Row
        let listing: SessionStructureListing?
        /// 0 for a session of its own, ≥ 1 for a folded thread.
        let depth: Int
        /// Threads folded under this row (0 when none).
        let threadCount: Int
        let isExpanded: Bool
        /// A thread whose parent is not in the list.
        let isOrphanThread: Bool
        let isLoadingThreads: Bool
        /// The row this one is folded under.
        let parentID: String?
        /// Where the session ran, when it was not simply here (cloud-run,
        /// cloud-controlled, delegated). Unset for every row today — the slot
        /// a non-local source fills, with `cloudLink`, so such a row joins
        /// this list instead of needing a list of its own. Such a row still
        /// comes as a `SessionManagerModel.Row`: its summary's `sourcePath`
        /// may be a locator rather than a file, as Devin's already is.
        var origin: SessionRowOrigin? = nil
        /// The session on the service that ran it, for a row with no local
        /// transcript.
        var cloudLink: URL? = nil
        /// Shown under the status filter only as an ancestor of a matching
        /// row (`SessionStatusFilterProjection`); drawn dimmed.
        var isFilterContext = false

        var id: String { row.id }
        var summary: SessionSummary { row.summary }
        var canDelete: Bool { row.canDelete }
        var kind: SessionStructureKind? { listing?.stats.kind }
    }

    struct Group: Identifiable, Equatable {
        let bucket: SessionManagerModel.ProjectBucket
        let rows: [DisplayRow]

        var id: String { bucket.id }
    }

    private(set) var rows: [DisplayRow] = []
    private(set) var groups: [Group] = []
    private(set) var isGrouped = false
    /// Loaded rows the thread filters leave out, by kind.
    private(set) var hiddenCounts: [SessionStructureKind: Int] = [:]
    private(set) var expanded: Set<String> = []
    /// Whether any loaded row has threads to fold.
    private(set) var hasThreads = false

    var showsExec = false {
        didSet { if showsExec != oldValue { rebuild() } }
    }
    var showsAutomation = false {
        didSet { if showsAutomation != oldValue { rebuild() } }
    }
    /// Row ids the session status filter keeps (`SessionInsightsController`);
    /// `nil` shows every row.
    var statusFilterIDs: Set<String>? {
        didSet { if statusFilterIDs != oldValue { rebuild() } }
    }
    /// While a search is on, headless and automated runs are listed with
    /// everything else. The Threads switches tidy the browsing list; a
    /// search is the user asking for something specific, and a hit that is
    /// found and then hidden reads as "No sessions match" — the opposite of
    /// what the index answered (and of what `sessions.search` returns).
    private(set) var isSearching = false

    func setSearching(_ searching: Bool) {
        guard searching != isSearching else { return }
        isSearching = searching
        rebuild()
    }

    @ObservationIgnored var onListingsChanged: (() -> Void)?
    @ObservationIgnored var onRowsChanged: (([DisplayRow]) -> Void)?
    /// After every rebuild, changed or not: the rows given, the rows shown,
    /// and the first given row's id.
    @ObservationIgnored var onRebuilt: ((_ given: Int, _ shown: Int, _ firstID: String?) -> Void)?
    @ObservationIgnored private let structure: SessionStructureService
    @ObservationIgnored private var source: [SessionManagerModel.Row] = []
    @ObservationIgnored private var listings: [String: SessionStructureListing] = [:]
    /// Claude subagent transcripts by parent row id, listed on expansion.
    @ObservationIgnored private var claudeChildren: [String: [SessionSummary]] = [:]
    @ObservationIgnored private var loadingChildren: Set<String> = []
    /// What has been asked of the sidecar and what is waiting.
    @ObservationIgnored private var requests = SessionListingRequests()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var coalesceTask: Task<Void, Never>?
    @ObservationIgnored private var parentByID: [String: SessionSummary] = [:]
    /// Re-asks about rows whose numbers can move while nothing in the list
    /// does — recent Claude sessions whose agents keep writing, partial
    /// folds — every minute while the page is shown.
    @ObservationIgnored private let recheck = SessionListingRecheck()
    /// True while the Sessions page is not the page shown.
    @ObservationIgnored private var isPaused = false
    /// `stop()` was called and `resume()` has not been since.
    @ObservationIgnored private var isStopped = false

    /// Rows looked up in the sidecar per query, and rows parsed per refresh.
    private static let lookupBatch = 200
    private static let parseChunk = 12

    init(structure: SessionStructureService) {
        self.structure = structure
    }

    func ingest(_ rows: [SessionManagerModel.Row]) {
        source = rows
        rebuild()
        // A row from another device has no file here to read stats from.
        enqueue(rows.filter { !$0.isRemote }.map(\.summary), atFront: true)
        startRecheck()
    }

    func setGrouped(_ grouped: Bool) {
        guard grouped != isGrouped else { return }
        isGrouped = grouped
        rebuild()
    }

    /// The projectless signals moved: group headings follow on the next
    /// build (the rows themselves arrive re-derived from the manager).
    func invalidateProjectScope() {
        rebuild()
    }

    func stop() {
        isStopped = true
        recheck.stop()
        worker?.cancel()
        worker = nil
        rebuildTask?.cancel()
        coalesceTask?.cancel()
        coalesceTask = nil
        // What was queued or being read, and not answered, is asked for
        // again next time — the batch in flight included.
        requests.cancel()
    }

    /// The page is hidden but the window stays: no periodic re-ask until
    /// `resume()`. Rows still arriving from the manager are kept, and do
    /// not restart it.
    func pause() {
        isPaused = true
        recheck.stop()
    }

    func resume() {
        isStopped = false
        isPaused = false
        guard !source.isEmpty else { return }
        rebuild()
        enqueue(source.filter { !$0.isRemote }.map(\.summary), atFront: true)
        startRecheck()
    }

    /// The periodic re-ask (`SessionListingRecheck`): a filter over the rows
    /// already held, handed to the request queue; the service judges each
    /// row off the main actor and only changed answers redraw.
    private func startRecheck() {
        guard !isStopped, !isPaused, !recheck.isRunning else { return }
        recheck.start(candidates: { [weak self] in
            guard let self, !self.isStopped else { return [] }
            let local = self.source.lazy.filter { !$0.isRemote }.map(\.summary)
            let children = self.claudeChildren.values.joined()
            return SessionListingRequests.recheckCandidates(Array(local) + children, listings: self.listings)
        }, enqueue: { [weak self] due in
            self?.enqueue(due, atFront: false)
        })
    }

    func listing(for summary: SessionSummary) -> SessionStructureListing? {
        listings[summary.sourcePath]
    }

    func parent(of row: DisplayRow) -> SessionSummary? {
        parentByID[row.id]
    }

    // MARK: Expansion

    func toggleExpanded(_ row: DisplayRow) {
        if expanded.remove(row.id) == nil {
            expanded.insert(row.id)
            if row.summary.provider == .claude, claudeChildren[row.id] == nil {
                loadClaudeChildren(of: row)
            }
        }
        rebuild()
    }

    func setAllExpanded(_ open: Bool) {
        expanded = open ? Set(rows.filter { $0.depth == 0 && $0.threadCount > 0 }.map(\.id)) : []
        for row in rows where open && row.summary.provider == .claude && row.threadCount > 0 && claudeChildren[row.id] == nil {
            loadClaudeChildren(of: row)
        }
        rebuild()
    }

    private func loadClaudeChildren(of row: DisplayRow) {
        let parent = row.summary
        let id = row.id
        loadingChildren.insert(id)
        Task { [weak self] in
            let entries = await Task.detached(priority: .userInitiated) {
                ClaudeSubagentFiles.list(parentLog: parent.sourcePath)
            }.value
            guard let self else { return }
            let children = entries.map { ClaudeSubagentFiles.summary(for: $0, parent: parent) }
            self.claudeChildren[id] = children
            self.loadingChildren.remove(id)
            self.rebuild()
            self.enqueue(children, atFront: true)
        }
    }

    // MARK: Stats

    private func enqueue(_ summaries: [SessionSummary], atFront: Bool) {
        guard requests.enqueue(summaries, atFront: atFront) else { return }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.drain()
            // A stopped worker leaves the slot alone: `stop()` cleared it,
            // and a newer worker may hold it by now.
            guard let self, !Task.isCancelled else { return }
            self.worker = nil
        }
    }

    private func drain() async {
        while !Task.isCancelled, requests.hasQueued {
            let batch = requests.takeBatch(limit: Self.lookupBatch)
            let cached = await structure.listings(for: batch)
            guard !Task.isCancelled else { return }
            merge(cached)
            // A partly folded row, or one its agents moved past, is shown
            // (what was last folded) and refreshed.
            let misses = batch.filter { cached[$0.sourcePath]?.wantsRefresh ?? true }
            var start = 0
            while start < misses.count {
                guard !Task.isCancelled else { return }
                let chunk = Array(misses[start..<min(misses.count, start + Self.parseChunk)])
                start += chunk.count
                _ = await structure.refresh(summaries: chunk)
                guard !Task.isCancelled else { return }
                let answered = await structure.listings(for: chunk)
                merge(answered)
                // Still partial or behind: the next pass asks again and folds
                // in more.
                requests.forget(answered.filter(\.value.wantsRefresh).map(\.key))
                // A fresher page asked for its rows first; serve it.
                if let next = requests.queue.first, !batch.contains(where: { $0.sourcePath == next.sourcePath }) {
                    requests.requeue(Array(misses[start...]))
                    break
                }
            }
            requests.finishBatch()
        }
    }

    private func merge(_ found: [String: SessionStructureListing]) {
        var changed = false
        for (path, answer) in found {
            // Whether to ask again is the worker's business; the row draws
            // the same numbers either way.
            var listing = answer
            listing.needsRefresh = false
            guard listings[path] != listing else { continue }
            listings[path] = listing
            changed = true
        }
        guard changed else { return }
        onListingsChanged?()
        // Batches land in bursts; one rebuild covers a burst.
        guard coalesceTask == nil else { return }
        coalesceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.coalesceTask = nil
            self.rebuild()
        }
    }

    // MARK: Rebuild

    private struct BuildInput: Sendable {
        let rows: [SessionManagerModel.Row]
        let listings: [String: SessionStructureListing]
        let claudeChildren: [String: [SessionSummary]]
        let loadingChildren: Set<String>
        let expanded: Set<String>
        let showing: Set<SessionStructureKind>
        let grouped: Bool
        let allowed: Set<String>?
    }

    private struct BuildOutput: Sendable {
        let rows: [DisplayRow]
        let groups: [Group]
        let hidden: [SessionStructureKind: Int]
        let parents: [String: SessionSummary]
        let hasThreads: Bool
    }

    private func rebuild() {
        var showing: Set<SessionStructureKind> = []
        if showsExec || isSearching { showing.insert(.exec) }
        if showsAutomation || isSearching { showing.insert(.automation) }
        let input = BuildInput(
            rows: source,
            listings: listings,
            claudeChildren: claudeChildren,
            loadingChildren: loadingChildren,
            expanded: expanded,
            showing: showing,
            grouped: isGrouped,
            allowed: statusFilterIDs
        )
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            let output = await Task.detached(priority: .userInitiated) { Self.build(input) }.value
            guard let self, !Task.isCancelled else { return }
            if self.rows != output.rows {
                self.rows = output.rows
                self.onRowsChanged?(output.rows)
            }
            if self.groups != output.groups { self.groups = output.groups }
            if self.hiddenCounts != output.hidden { self.hiddenCounts = output.hidden }
            if self.hasThreads != output.hasThreads { self.hasThreads = output.hasThreads }
            self.parentByID = output.parents
            self.onRebuilt?(input.rows.count, output.rows.count, input.rows.first?.id)
        }
    }

    private nonisolated static func build(_ input: BuildInput) -> BuildOutput {
        let entries = input.rows.map { row -> SessionThreadTree.Entry in
            let stats = input.listings[row.summary.sourcePath]?.stats
            return SessionThreadTree.Entry(
                id: row.id,
                summary: row.summary,
                structureKind: stats?.kind,
                structureParentID: stats?.parentID
            )
        }
        let tree = SessionThreadTree(entries: entries, showing: input.showing)
        var byID: [String: SessionManagerModel.Row] = [:]
        byID.reserveCapacity(input.rows.count)
        for row in input.rows { byID[row.id] = row }

        var out: [DisplayRow] = []
        out.reserveCapacity(tree.roots.count)
        var parents: [String: SessionSummary] = [:]
        var rootsInOrder: [(root: DisplayRow, children: [DisplayRow])] = []
        var hasThreads = false
        for node in tree.roots {
            guard let row = byID[node.id] else { continue }
            if let allowed = input.allowed {
                // Filtered: every row by its own status, ancestors of a
                // match as context, the tree unfolded.
                let projected = SessionStatusFilterProjection.rows(
                    root: node.id,
                    descendants: node.descendants.map { ($0, tree.depth(of: $0)) },
                    allowed: allowed
                )
                guard !projected.isEmpty else { continue }
                var filtered: [DisplayRow] = []
                for entry in projected {
                    guard let source = byID[entry.id] else { continue }
                    var display = DisplayRow(
                        row: source,
                        listing: input.listings[source.summary.sourcePath],
                        depth: entry.depth,
                        threadCount: entry.depth == 0 ? node.descendants.count : 0,
                        isExpanded: entry.depth == 0 && projected.count > 1,
                        isOrphanThread: entry.depth == 0 && node.isOrphanThread,
                        isLoadingThreads: false,
                        parentID: entry.depth == 0 ? nil : node.id
                    )
                    display.isFilterContext = entry.isContext
                    if entry.depth > 0 { parents[entry.id] = row.summary }
                    filtered.append(display)
                }
                if node.descendants.count > 0 { hasThreads = true }
                rootsInOrder.append((filtered[0], Array(filtered.dropFirst())))
                out.append(contentsOf: filtered)
                continue
            }
            let listing = input.listings[row.summary.sourcePath]
            let claudeKids = input.claudeChildren[node.id]
            var threadCount = node.descendants.count
            if row.summary.provider == .claude {
                threadCount += claudeKids?.count ?? (listing?.stats.subagentCount ?? 0)
            }
            if threadCount > 0 { hasThreads = true }
            let isExpanded = input.expanded.contains(node.id) && threadCount > 0
            let root = DisplayRow(
                row: row,
                listing: listing,
                depth: 0,
                threadCount: threadCount,
                isExpanded: isExpanded,
                isOrphanThread: node.isOrphanThread,
                isLoadingThreads: isExpanded && input.loadingChildren.contains(node.id),
                parentID: nil
            )
            var children: [DisplayRow] = []
            if isExpanded {
                for id in node.descendants {
                    guard let child = byID[id] else { continue }
                    children.append(DisplayRow(
                        row: child,
                        listing: input.listings[child.summary.sourcePath],
                        depth: tree.depth(of: id),
                        threadCount: 0,
                        isExpanded: false,
                        isOrphanThread: false,
                        isLoadingThreads: false,
                        parentID: node.id
                    ))
                    parents[id] = row.summary
                }
                for kid in claudeKids ?? [] {
                    let kidRow = SessionManagerModel.Row(
                        summary: kid, snippet: nil, matchedSeq: nil, matchedRelated: nil, reviewCount: 0
                    )
                    children.append(DisplayRow(
                        row: kidRow,
                        listing: input.listings[kid.sourcePath],
                        depth: 1,
                        threadCount: 0,
                        isExpanded: false,
                        isOrphanThread: false,
                        isLoadingThreads: false,
                        parentID: node.id
                    ))
                    parents[kidRow.id] = row.summary
                }
            }
            rootsInOrder.append((root, children))
            out.append(root)
            out.append(contentsOf: children)
        }

        var groups: [Group] = []
        if input.grouped {
            var order: [SessionManagerModel.ProjectBucket] = []
            var buckets: [SessionManagerModel.ProjectBucket: [DisplayRow]] = [:]
            for entry in rootsInOrder {
                let key = entry.root.row.project
                if buckets[key] == nil {
                    buckets[key] = []
                    order.append(key)
                }
                buckets[key]?.append(entry.root)
                buckets[key]?.append(contentsOf: entry.children)
            }
            groups = order.map { Group(bucket: $0, rows: buckets[$0] ?? []) }
        }
        return BuildOutput(rows: out, groups: groups, hidden: tree.hiddenCounts, parents: parents, hasThreads: hasThreads)
    }
}
