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
    @Published var message: String?

    private let settingsStore: SettingsStore
    private var engine: MemoryEngine?
    private var engineVaultID: String?
    private var watcher: MemoryVaultWatcher?
    private var maintenanceTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private var evaluation: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    /// Settings as last applied, read by the MCP closure without a hop.
    private var settings: MemorySettings

    init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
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
        // Off until bound (§ 1): with no binding nothing is read at launch;
        // the Memory page asks for the registry when it appears.
        if bindingChanged || (engine == nil && memory.binding != nil) { evaluate() }
    }

    /// Re-reads the registry and the vault marker in the background, then
    /// builds or drops the engine to match.
    func evaluate() {
        evaluation?.cancel()
        let binding = settings.binding
        evaluation = Task.detached(priority: .utility) { [weak self] in
            let registry = MemoryVaultRegistry.load(from: MemoryVaultRegistry.registryURL())
            let allowedRoot = DemoMode.isEnabled ? RealHomeDirectory.path : nil
            let visible = allowedRoot.map { root in registry.filter { $0.path.hasPrefix(root + "/") } } ?? registry
            let state = MemoryBindingEvaluator.evaluate(binding: binding, registry: registry, allowedRoot: allowedRoot)
            guard !Task.isCancelled else { return }
            await self?.adopt(state: state, candidates: visible)
        }
    }

    private func adopt(state: MemoryBindingState, candidates: [MemoryVaultCandidate]) {
        self.candidates = candidates
        if self.state != state { self.state = state }
        guard case let .ready(candidate, _) = state else {
            stopEngine()
            overview = nil
            return
        }
        if engineVaultID != candidate.id { startEngine(for: candidate) }
    }

    // MARK: Engine

    private func startEngine(for candidate: MemoryVaultCandidate) {
        stopEngine()
        engineVaultID = candidate.id
        Task.detached(priority: .utility) { [weak self] in
            guard let sidecar = VibeBarLocalStore.memoryVaultDirectory(vaultID: candidate.id) else { return }
            let deviceID = VibeBarLocalStore.memoryDeviceID()
            let engine: MemoryEngine
            do {
                engine = try MemoryEngine(configuration: MemoryEngineConfiguration(
                    vaultID: candidate.id,
                    vaultRoot: URL(fileURLWithPath: candidate.path, isDirectory: true),
                    sidecarDirectory: sidecar,
                    deviceID: deviceID
                ))
            } catch {
                await self?.show(error.localizedDescription)
                return
            }
            // § 12: the generator is set at bind when no Mac holds it yet.
            if await engine.currentVaultConfig().generator == nil {
                try? await engine.claimGenerator()
            }
            await self?.engineReady(engine, vaultID: candidate.id, root: candidate.path)
        }
    }

    private func engineReady(_ engine: MemoryEngine, vaultID: String, root: String) {
        guard engineVaultID == vaultID else { return }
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

    private func stopEngine() {
        watcher?.stop()
        watcher = nil
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
        engine = nil
        engineVaultID = nil
        searchResults = nil
        preview = nil
    }

    func reindex(thenMaintain: Bool = false, rebuild: Bool = false) {
        guard let engine else { return }
        isIndexing = true
        Task.detached(priority: .utility) { [weak self] in
            if rebuild { await engine.rebuildIndex() } else { await engine.reconcile() }
            let overview = await engine.overview()
            await self?.finishIndexing(overview, thenMaintain: thenMaintain)
        }
    }

    private func maintain() {
        guard let engine else { return }
        let briefEnabled = settings.dailyBrief
        Task.detached(priority: .utility) { [weak self] in
            _ = await engine.runMaintenance(briefEnabled: briefEnabled)
            let overview = await engine.overview()
            await self?.publish(overview)
        }
    }

    private func show(_ text: String) { message = text }

    private func publish(_ overview: MemoryOverview) {
        if self.overview != overview { self.overview = overview }
    }

    private func finishIndexing(_ overview: MemoryOverview, thenMaintain: Bool) {
        isIndexing = false
        publish(overview)
        if thenMaintain { maintain() }
    }

    private func publishSearch(_ items: [MemorySearchItem]) { searchResults = items }
    private func publishPreview(_ result: MemoryReadResult?) { preview = result }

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

    func takeOverGenerator() {
        guard let engine else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await engine.claimGenerator()
                let overview = await engine.overview()
                await self?.publish(overview)
            } catch {
                await self?.show(error.localizedDescription)
            }
        }
    }

    /// Debounced by the caller's typing; one search in flight at a time.
    func search(_ query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let engine, !trimmed.isEmpty else {
            searchResults = nil
            return
        }
        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            let result = await engine.search(MemorySearchRequest(query: trimmed, includeCold: true, limit: 30, maxChars: 40_000))
            guard !Task.isCancelled else { return }
            await self?.publishSearch(result.items)
        }
    }

    func loadPreview(id: String) {
        guard let engine else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = await engine.read(handle: id, section: nil, maxChars: 20_000)
            await self?.publishPreview(result)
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
            if let engine { return .ready(engine, MemoryMCPPolicy(allowWriteTools: settings.allowWriteTools)) }
            switch state {
            case .unbound:
                return .unavailable("No Obsidian vault is bound. The user can bind one in Vibe Bar → Workbench → Memory.")
            case .initialisable:
                return .unavailable("The bound vault is not initialised yet. The user can initialise it in Vibe Bar → Workbench → Memory.")
            case let .needsMigration(_, reason):
                return .unavailable("The bound vault needs migrating to format 2 (\(reason)).")
            case let .missing(_, _, reason):
                return .unavailable("The bound vault is unavailable (\(reason.rawValue)); memory is paused.")
            case .ready:
                return .unavailable("The memory index is still opening. Try again in a moment.")
            }
        }
    }
}
