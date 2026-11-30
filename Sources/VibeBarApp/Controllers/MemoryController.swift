import AppKit
import Combine
import Foundation
import VibeBarCore

/// Owns the memory engine for the bound vault and publishes what the
/// Workbench draws (`docs/memory-engine.md`).
///
/// Everything that touches the disk — the Obsidian registry, the binding
/// check, the index, a search — runs off the main actor; the main actor only
/// receives finished values, each published once per change. The engine is
/// built when a binding becomes usable and torn down when it does not.
@MainActor
final class MemoryController: ObservableObject {
    @Published private(set) var state: MemoryBindingState = .unbound
    @Published private(set) var candidates: [MemoryVaultCandidate] = []
    @Published private(set) var overview: MemoryOverview?
    @Published private(set) var isIndexing = false
    @Published private(set) var searchResults: [MemorySearchItem]?
    @Published private(set) var preview: MemoryReadResult?
    /// The note `preview` (or the read in flight) is for, and whether that
    /// read found nothing.
    @Published private(set) var previewID: String?
    @Published private(set) var previewMissing = false
    @Published var message: String?

    // Browse (every note, grouped by hub). The summary comes first; a
    // group's rows only once it is expanded.
    @Published private(set) var browseSummary: MemoryBrowseSummary?
    @Published private(set) var browsePages: [MemoryBrowseGroupID: MemoryBrowsePage] = [:]
    @Published private(set) var browseFilter = MemoryBrowseFilter()
    /// Groups the user opened.
    @Published private(set) var browseExpanded: Set<MemoryBrowseGroupID> = []
    /// Groups a short filtered list opens on its own, so a hit is never
    /// hidden behind a fold. Recomputed with every summary.
    @Published private(set) var browseAutoExpanded: Set<MemoryBrowseGroupID> = []
    /// The main section starts open; a segregated domain and the cold
    /// folders start closed, and the cold ones are not read until opened.
    @Published private(set) var browseOpenSections: Set<MemoryBrowseSection> = [.main]
    /// Demo mode only (`DemoPresenter`): open Browse, expand the first
    /// groups and select a note, so a capture shows the populated view.
    @Published private(set) var demoBrowseRequested = false
    /// A selection the page should adopt (demo mode only).
    @Published private(set) var demoSelection: String?
    private var demoBrowseOverview = false

    private let settingsStore: SettingsStore
    /// The engine's model seams (`docs/memory-engine.md` § 14): the model
    /// layer's judge, which answers with `MemoryRuleJudge` whenever the
    /// model may not be asked, and an embedder only when an endpoint offers
    /// embeddings.
    private let judge: any MemoryJudge
    private let embedder: (any MemoryEmbedder)?
    private var engine: MemoryEngine?
    /// Which engine and which asynchronous results are current
    /// (`MemoryEngineLifecycle`, unit tested in Core).
    private var lifecycle = MemoryEngineLifecycle()
    private var watcher: MemoryVaultWatcher?
    private var maintenanceTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private var evaluation: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    /// Only the latest preview read may publish (`MemoryLatestRequest`).
    private var previewRequests = MemoryLatestRequest()
    /// Only the latest search may publish, even one that slipped past its
    /// cancellation check.
    private var searchRequests = MemoryLatestRequest()
    private var browseActive = false
    private var browseTask: Task<Void, Never>?
    private var browseRequests = MemoryLatestRequest()
    /// Rows asked for per expanded group ("Load more" raises it).
    private var browseLimits: [MemoryBrowseGroupID: Int] = [:]
    /// A filtered list at most this long opens every matching group.
    private static let browseAutoExpandLimit = 300
    /// Settings as last applied, read by the MCP closure without a hop.
    private var settings: MemorySettings

    init(
        settingsStore: SettingsStore,
        judge: any MemoryJudge = MemoryRuleJudge(),
        embedder: (any MemoryEmbedder)? = nil
    ) {
        self.settingsStore = settingsStore
        self.judge = judge
        self.embedder = embedder
        settings = settingsStore.settings.memory
        settingsStore.$settings
            .map(\.memory)
            .removeDuplicates()
            .sink { [weak self] memory in
                Task { @MainActor in self?.apply(memory) }
            }
            .store(in: &cancellables)
    }

    // MARK: Settings

    private func apply(_ memory: MemorySettings) {
        let bindingChanged = memory.binding != settings.binding
        settings = memory
        // Unbinding needs no disk: drop the engine now, so no tool call is
        // answered from it while the evaluation below runs.
        if bindingChanged, memory.binding == nil {
            adopt(state: .unbound, candidates: candidates)
        }
        // Off until bound (§ 1): with no binding nothing is read at launch;
        // the Memory page asks for the registry when it appears.
        if bindingChanged || (engine == nil && memory.binding != nil) { evaluate() }
    }

    /// Re-reads the registry and the vault marker in the background, then
    /// builds, keeps or drops the engine to match. Only the latest
    /// evaluation, for the binding still in force, is adopted.
    func evaluate() {
        evaluation?.cancel()
        let binding = settings.binding
        let ticket = lifecycle.beginEvaluation(of: binding)
        evaluation = Task.detached(priority: .utility) { [weak self] in
            let registry = MemoryVaultRegistry.load(from: MemoryVaultRegistry.registryURL())
            let allowedRoot = DemoMode.isEnabled ? RealHomeDirectory.path : nil
            let visible = allowedRoot.map { root in registry.filter { MemoryBindingEvaluator.isInside($0.path, root: root) } } ?? registry
            let state = MemoryBindingEvaluator.evaluate(binding: binding, registry: registry, allowedRoot: allowedRoot)
            guard !Task.isCancelled else { return }
            await self?.adoptEvaluation(ticket: ticket, state: state, candidates: visible)
        }
    }

    private func adoptEvaluation(ticket: UInt64, state: MemoryBindingState, candidates: [MemoryVaultCandidate]) {
        guard lifecycle.accepts(evaluation: ticket, currentBinding: settings.binding) else { return }
        adopt(state: state, candidates: candidates)
    }

    private func adopt(state evaluated: MemoryBindingState, candidates: [MemoryVaultCandidate]) {
        self.candidates = candidates
        let adoption = lifecycle.adopt(evaluated, current: state)
        if state != adoption.state { state = adoption.state }
        switch adoption.action {
        case .none:
            break
        case .stop:
            tearDown()
            overview = nil
        case let .start(candidate, generation):
            tearDown()
            overview = nil
            openEngine(for: candidate, generation: generation)
        case .reconcile:
            reindex()
        }
        syncIndexing()
    }

    // MARK: Engine

    private func openEngine(for candidate: MemoryVaultCandidate, generation: UInt64) {
        let judge = self.judge
        let embedder = self.embedder
        Task.detached(priority: .utility) { [weak self] in
            guard let sidecar = VibeBarLocalStore.memoryVaultDirectory(vaultID: candidate.id) else {
                await self?.engineFailed(generation: generation, message: nil)
                return
            }
            let deviceID = VibeBarLocalStore.memoryDeviceID()
            let engine: MemoryEngine
            do {
                engine = try MemoryEngine(configuration: MemoryEngineConfiguration(
                    vaultID: candidate.id,
                    vaultRoot: URL(fileURLWithPath: candidate.path, isDirectory: true),
                    sidecarDirectory: sidecar,
                    deviceID: deviceID,
                    judge: judge,
                    embedder: embedder
                ))
            } catch {
                await self?.engineFailed(generation: generation, message: error.localizedDescription)
                return
            }
            // § 12: the generator is settled by the maintenance pass the
            // installed engine runs, never by an open that may be dropped.
            await self?.engineReady(engine, generation: generation, root: candidate.path)
        }
    }

    private func engineFailed(generation: UInt64, message: String?) {
        // Forget the vault, so the next evaluation tries again.
        lifecycle.openFailed(generation: generation)
        if let message, generation == lifecycle.generation { show(message) }
    }

    private func engineReady(_ engine: MemoryEngine, generation: UInt64, root: String) {
        // A start, stop or rebind since this open began makes it stale.
        guard lifecycle.opened(generation: generation) else { return }
        // Never two watchers: whatever was left is stopped first.
        watcher?.stop()
        self.engine = engine
        let watcher = MemoryVaultWatcher(root: URL(fileURLWithPath: root, isDirectory: true)) { [weak self] in
            Task { @MainActor in self?.reindex() }
        }
        watcher.start()
        self.watcher = watcher
        reindex(thenMaintain: true)
        maintenanceTimer?.invalidate()
        maintenanceTimer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.maintain() }
        }
    }

    /// Stops the watcher and timers and drops the engine. The lifecycle has
    /// already moved to a new generation, so anything still in flight for
    /// the old engine is ignored when it lands.
    private func tearDown() {
        watcher?.stop()
        watcher = nil
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
        engine = nil
        searchTask?.cancel()
        searchRequests.invalidate()
        searchResults = nil
        previewTask?.cancel()
        previewRequests.invalidate()
        preview = nil
        previewID = nil
        previewMissing = false
        browseTask?.cancel()
        browseRequests.invalidate()
        browseSummary = nil
        browsePages = [:]
        browseAutoExpanded = []
    }

    private func syncIndexing() {
        if isIndexing != lifecycle.isIndexing { isIndexing = lifecycle.isIndexing }
    }

    func reindex(thenMaintain: Bool = false, rebuild: Bool = false) {
        guard let engine, let generation = lifecycle.beginIndexing() else { return }
        syncIndexing()
        Task.detached(priority: .utility) { [weak self] in
            let report = rebuild ? await engine.rebuildIndex() : await engine.reconcile()
            let config = await engine.currentVaultConfig()
            let overview = await engine.overview()
            await self?.finishIndexing(overview, report: report, config: config, generation: generation, thenMaintain: thenMaintain)
        }
    }

    private func maintain() {
        guard let engine, lifecycle.isCurrent(lifecycle.generation) else { return }
        let generation = lifecycle.generation
        let briefEnabled = settings.dailyBrief
        Task.detached(priority: .utility) { [weak self] in
            _ = await engine.runMaintenance(briefEnabled: briefEnabled)
            let overview = await engine.overview()
            await self?.publish(overview, generation: generation)
        }
    }

    private func show(_ text: String) { message = text }

    /// Only the current engine's overview is shown. The index may have
    /// moved with it, so an open Browse view asks again (a cached answer
    /// when it did not).
    private func publish(_ overview: MemoryOverview, generation: UInt64) {
        guard lifecycle.isCurrent(generation) else { return }
        if self.overview != overview { self.overview = overview }
        if browseActive { refreshBrowse() }
    }

    private func finishIndexing(
        _ overview: MemoryOverview,
        report: MemoryIndexReport,
        config: MemoryVaultConfig,
        generation: UInt64,
        thenMaintain: Bool
    ) {
        // A pass of an older engine changes nothing, not even the spinner.
        guard lifecycle.finishIndexing(generation: generation) else { return }
        syncIndexing()
        // A pass that paused takes the tools offline until one succeeds; the
        // engine and watcher stay up so that next pass can happen.
        let next = MemoryEngineGate.state(after: report, current: state, engineConfig: config)
        if next != state { state = next }
        publish(overview, generation: generation)
        if thenMaintain, state.isReady { maintain() }
    }

    private func publishSearch(_ items: [MemorySearchItem], ticket: UInt64, generation: UInt64) {
        guard lifecycle.isCurrent(generation), searchRequests.accepts(ticket) else { return }
        searchResults = items
    }

    private func publishPreview(_ result: MemoryReadResult?, id: String, ticket: UInt64, generation: UInt64) {
        // A read for a note no longer selected, or of an older engine, is
        // dropped: the latest selection never waits on a slower old read.
        guard lifecycle.isCurrent(generation), previewRequests.accepts(ticket), previewID == id else { return }
        preview = result
        previewMissing = result == nil
    }

    // MARK: Actions

    func bind(_ candidate: MemoryVaultCandidate) {
        settingsStore.settings.memory.binding = MemoryVaultBindingSettings(vaultID: candidate.id, path: candidate.path)
    }

    func unbind() {
        settingsStore.settings.memory.binding = nil
    }

    func initialise() {
        guard case let .initialisable(candidate) = state else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                _ = try MemoryVaultInitializer.initialise(
                    vaultRoot: URL(fileURLWithPath: candidate.path, isDirectory: true),
                    deviceID: VibeBarLocalStore.memoryDeviceID()
                )
                await self?.evaluate()
            } catch {
                await self?.show(error.localizedDescription)
            }
        }
    }

    /// The user confirmed "make this Mac the generator" (§ 12): the only
    /// path that replaces another Mac's claim.
    func takeOverGenerator() {
        guard let engine, lifecycle.isCurrent(lifecycle.generation) else { return }
        let generation = lifecycle.generation
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await engine.takeOverGenerator()
                let overview = await engine.overview()
                await self?.publish(overview, generation: generation)
            } catch {
                await self?.show(error.localizedDescription)
            }
        }
    }

    /// Debounced by the caller's typing; one search in flight at a time.
    func search(_ query: String) {
        searchTask?.cancel()
        let ticket = searchRequests.begin()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let engine, !trimmed.isEmpty else {
            searchResults = nil
            return
        }
        let generation = lifecycle.generation
        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            // The Workbench browses everything, superseded notes included (flagged).
            let result = await engine.search(MemorySearchRequest(
                query: trimmed, includeCold: true, limit: 30, maxChars: 40_000, includeSuperseded: true
            ))
            guard !Task.isCancelled else { return }
            await self?.publishSearch(result.items, ticket: ticket, generation: generation)
        }
    }

    func loadPreview(id: String) {
        previewTask?.cancel()
        let ticket = previewRequests.begin()
        previewID = id
        preview = nil
        previewMissing = false
        guard let engine else { return }
        let generation = lifecycle.generation
        previewTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = await engine.read(handle: id, section: nil, maxChars: 20_000)
            guard !Task.isCancelled else { return }
            await self?.publishPreview(result, id: id, ticket: ticket, generation: generation)
        }
    }

    // MARK: Browse

    /// The Browse view appeared or went away. Nothing is read while it is
    /// not shown.
    func setBrowsing(_ active: Bool) {
        guard browseActive != active else { return }
        browseActive = active
        if active {
            refreshBrowse()
        } else {
            browseTask?.cancel()
            browseRequests.invalidate()
        }
    }

    /// A new filter. Typing is debounced; a menu pick is not.
    func setBrowseFilter(_ filter: MemoryBrowseFilter) {
        guard filter != browseFilter else { return }
        let typed = filter.text != browseFilter.text
        browseFilter = filter
        refreshBrowse(debounce: typed)
    }

    func isBrowseGroupExpanded(_ id: MemoryBrowseGroupID) -> Bool {
        browseExpanded.contains(id) || browseAutoExpanded.contains(id)
    }

    func toggleBrowseGroup(_ id: MemoryBrowseGroupID) {
        if isBrowseGroupExpanded(id) {
            browseExpanded.remove(id)
            browseAutoExpanded.remove(id)
            browseLimits[id] = nil
            browsePages[id] = nil
        } else {
            browseExpanded.insert(id)
            browseLimits[id] = MemoryEngine.browsePageSize
            fetchBrowseRows([id])
        }
    }

    func showMoreBrowseRows(_ id: MemoryBrowseGroupID) {
        browseLimits[id, default: MemoryEngine.browsePageSize] += MemoryEngine.browsePageSize
        fetchBrowseRows([id])
    }

    func toggleBrowseSection(_ section: MemoryBrowseSection) {
        if browseOpenSections.contains(section) {
            browseOpenSections.remove(section)
        } else {
            browseOpenSections.insert(section)
            // Cold folders are catalogued only now; a domain's headings are
            // already in the summary, but a short filter opens its groups.
            refreshBrowse()
        }
    }

    /// Summary first, then the rows of every open group, in one detached
    /// task; only the latest may publish.
    private func refreshBrowse(debounce: Bool = false) {
        guard let engine, browseActive else { return }
        browseTask?.cancel()
        let ticket = browseRequests.begin()
        let generation = lifecycle.generation
        let filter = browseFilter
        let openSections = browseOpenSections
        let expanded = browseExpanded
        let limits = browseLimits
        let autoLimit = Self.browseAutoExpandLimit
        browseTask = Task.detached(priority: .userInitiated) { [weak self] in
            if debounce {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }
            let summary = await engine.browseSummary(filter: filter, includeCold: openSections.contains(.cold))
            guard !Task.isCancelled else { return }
            let present = Set(summary.sections.flatMap { $0.groups.map(\.id) })
            var auto: Set<MemoryBrowseGroupID> = []
            if !filter.needle.isEmpty, summary.shown <= autoLimit {
                auto = present.filter { openSections.contains($0.section) }
            }
            var wanted: [MemoryBrowseGroupID: Int] = [:]
            for id in expanded.union(auto) where present.contains(id) {
                wanted[id] = limits[id] ?? MemoryEngine.browsePageSize
            }
            let pages = wanted.isEmpty ? [:] : await engine.browseRows(wanted, filter: filter)
            guard !Task.isCancelled else { return }
            await self?.publishBrowse(summary, pages: pages, auto: auto, ticket: ticket, generation: generation)
        }
    }

    private func publishBrowse(
        _ summary: MemoryBrowseSummary,
        pages: [MemoryBrowseGroupID: MemoryBrowsePage],
        auto: Set<MemoryBrowseGroupID>,
        ticket: UInt64,
        generation: UInt64
    ) {
        guard lifecycle.isCurrent(generation), browseRequests.accepts(ticket), summary.filter == browseFilter else { return }
        if browseSummary != summary { browseSummary = summary }
        if browseAutoExpanded != auto { browseAutoExpanded = auto }
        // Pages of groups no longer open are dropped with the rest.
        let open = browseExpanded.union(auto)
        let kept = pages.filter { open.contains($0.key) }
        if browsePages != kept { browsePages = kept }
        if demoBrowseRequested, demoBrowseOverview, !browseOpenSections.contains(.cold) {
            // The whole outline: every section open, no group expanded.
            browseOpenSections.formUnion(summary.sections.map(\.section))
            refreshBrowse()
        } else if demoBrowseRequested, !demoBrowseOverview, browseExpanded.isEmpty {
            let first = summary.sections.first { $0.section == .main }?.groups.filter { $0.kind == .hub }.prefix(2) ?? []
            for group in first {
                browseExpanded.insert(group.id)
                browseLimits[group.id] = MemoryEngine.browsePageSize
            }
            fetchBrowseRows(first.map(\.id))
        }
    }

    /// `outline`: every section open and no group expanded, instead of
    /// the first two groups expanded with a note selected.
    func requestDemoBrowse(outline: Bool = false) {
        guard DemoMode.isEnabled else { return }
        demoBrowseOverview = outline
        demoBrowseRequested = true
    }

    /// Rows for groups just opened, without recomputing the summary. Does
    /// not take the summary's ticket: a running refresh still publishes.
    private func fetchBrowseRows(_ ids: [MemoryBrowseGroupID]) {
        guard let engine, browseActive else { return }
        let generation = lifecycle.generation
        let filter = browseFilter
        var wanted: [MemoryBrowseGroupID: Int] = [:]
        for id in ids { wanted[id] = browseLimits[id] ?? MemoryEngine.browsePageSize }
        Task.detached(priority: .userInitiated) { [weak self] in
            let pages = await engine.browseRows(wanted, filter: filter)
            await self?.publishBrowseRows(pages, filter: filter, generation: generation)
        }
    }

    private func publishBrowseRows(_ pages: [MemoryBrowseGroupID: MemoryBrowsePage], filter: MemoryBrowseFilter, generation: UInt64) {
        guard lifecycle.isCurrent(generation), filter == browseFilter else { return }
        for (id, page) in pages where isBrowseGroupExpanded(id) && browsePages[id] != page {
            browsePages[id] = page
        }
        if demoBrowseRequested, !demoBrowseOverview, demoSelection == nil,
           let row = pages.values.sorted(by: { $0.group.key < $1.group.key }).first?.rows.dropFirst().first {
            demoSelection = row.handle
            loadPreview(id: row.handle)
        }
    }

    func openInObsidian(_ link: String) {
        guard let url = URL(string: link), url.scheme == "obsidian" else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: MCP

    /// The memory tools' view of the controller. Reads only the published
    /// engine and the applied settings.
    nonisolated func mcpAvailability() async -> MemoryMCPAvailability {
        await MainActor.run {
            MemoryEngineGate.availability(
                engine: engine, state: state, binding: settings.binding,
                policy: MemoryMCPPolicy(allowWriteTools: settings.allowWriteTools)
            )
        }
    }
}
