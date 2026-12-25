import AppKit
import Combine
import VibeBarCore

@MainActor
final class GrokDesktopHookController: ObservableObject {
    @Published private(set) var status = AgentLibraryService.DesktopStatus.absent
    @Published private(set) var busy = false
    @Published private(set) var truncated = false
    private var observation: AnyCancellable?
    private var scanObservation: AnyCancellable?
    private weak var store: SettingsStore?
    private var library: AgentLibraryService?
    private let askedKey = "grokDesktopHookOffered"
    private var queue = GrokHookRefreshQueue()

    private weak var cost: CostUsageService?

    func start(_ settings: SettingsStore, cost: CostUsageService) {
        self.cost = cost
        guard !DemoMode.isEnabled else { return }
        store = settings
        library = try? AgentLibraryService(homeDirectory: URL(fileURLWithPath: RealHomeDirectory.path))
        scanObservation = cost.$lastRefreshedAt.sink { [weak self] _ in
            if self?.store?.settings.grokDesktopHookDrainPending == true { self?.refresh() }
            self?.truncated = GrokDesktopHook.truncated(home: RealHomeDirectory.path)
        }
        observation = settings.$settings
            .map { $0.isCoreProviderVisible(.grok) }
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor in self?.refresh(offer: true) }
            }
    }

    func refresh(offer: Bool = false, request: Bool? = nil) {
        guard let store, let library else { return }
        guard queue.begin(offer: offer, request: request) else { return }
        busy = true
        Task {
            defer {
                busy = false
                if let retry = queue.finish() {
                    refresh(offer: retry.offer, request: retry.request)
                }
            }
            let visible = store.settings.isCoreProviderVisible(.grok)
            let disabling = !visible || request == false ||
                (store.settings.grokDesktopHookDrainPending && request != true)
            let enabled = !disabling && store.settings.grokDesktopHookEnabled && !store.settings.grokDesktopHookDrainPending
            if disabling && store.settings.grokDesktopHookEnabled {
                // Freeze producers first. Leave read/commit consent in place
                // across failures and restarts until a full pass succeeds.
                store.settings.grokDesktopHookDrainPending = true
                store.flush()
                if await cost?.drainGrokDesktopBeforeDisabling() == true {
                    store.settings.grokDesktopHookEnabled = false
                    store.settings.grokDesktopHookDrainPending = false
                    store.flush()
                }
            }
            truncated = GrokDesktopHook.truncated(home: RealHomeDirectory.path)
            do {
                status = try await library.reconcileDesktopHook(enabled: enabled)
                guard visible, !disabling, !enabled, status == .absent, request == true ||
                        (offer && NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.grokapp.desktop") != nil
                         && !UserDefaults.standard.bool(forKey: askedKey)) else { return }
                let plan = try await library.desktopPlan()
                if plan.problems.contains(where: { $0.code == AgentLibraryError.ambiguousDefinition.code }) {
                    status = .ambiguous
                    return
                }
                guard let item = plan.items.first, item.action == .add || item.action == .reuse else { status = .invalid; return }
                guard store.settings.isCoreProviderVisible(.grok) else { return }
                UserDefaults.standard.set(true, forKey: askedKey)
                let alert = NSAlert()
                alert.messageText = L10n.Settings.GrokDesktopHook.confirm
                alert.informativeText = [
                    L10n.Settings.GrokDesktopHook.cursorExecution, L10n.Settings.GrokDesktopHook.folderTrust,
                    item.path, item.nativeEvent, L10n.Workbench.Library.Hook.allTools,
                    L10n.Workbench.Library.Hook.timeout, String(item.timeout ?? 0), item.command
                ].joined(separator: "\n")
                alert.addButton(withTitle: L10n.Common.cancel)
                alert.addButton(withTitle: L10n.Workbench.Library.Hook.confirmWrite)
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertSecondButtonReturn,
                      store.settings.isCoreProviderVisible(.grok) else { return }
                let result = try await library.applyHookPlan(plan)
                guard result.problems.isEmpty else { status = .invalid; return }
                store.settings.grokDesktopHookDrainPending = false
                store.settings.grokDesktopHookEnabled = true
                store.flush()
                status = try await library.reconcileDesktopHook(enabled: true)
            } catch {
                status = .invalid
                SafeLog.warn("Grok desktop hook reconciliation failed")
            }
        }
    }
}
