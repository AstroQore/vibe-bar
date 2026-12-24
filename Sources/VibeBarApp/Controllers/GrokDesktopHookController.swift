import AppKit
import Combine
import VibeBarCore

@MainActor
final class GrokDesktopHookController: ObservableObject {
    @Published private(set) var status = AgentLibraryService.DesktopStatus.absent
    @Published private(set) var busy = false
    private var observation: AnyCancellable?
    private weak var store: SettingsStore?
    private var library: AgentLibraryService?
    private let askedKey = "grokDesktopHookOffered"
    private var pending = false

    func start(_ settings: SettingsStore) {
        guard !DemoMode.isEnabled else { return }
        store = settings
        library = try? AgentLibraryService(homeDirectory: URL(fileURLWithPath: RealHomeDirectory.path))
        observation = settings.$settings
            .map { $0.isCoreProviderVisible(.grok) }
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor in self?.refresh(offer: true) }
            }
    }

    func refresh(offer: Bool = false, request: Bool? = nil) {
        guard let store, let library else { return }
        guard !busy else { pending = true; return }
        busy = true
        Task {
            defer {
                busy = false
                if pending {
                    pending = false
                    refresh(offer: true)
                }
            }
            let visible = store.settings.isCoreProviderVisible(.grok)
            let enabled = visible && request != false && store.settings.grokDesktopHookEnabled
            if !enabled && store.settings.grokDesktopHookEnabled {
                store.settings.grokDesktopHookEnabled = false
                store.flush()
            }
            do {
                status = try await library.reconcileDesktopHook(enabled: enabled)
                guard visible, !enabled, request == true ||
                        (offer && !UserDefaults.standard.bool(forKey: askedKey)) else { return }
                let plan = try await library.desktopPlan()
                guard let item = plan.items.first, item.action == .add else { status = .invalid; return }
                guard store.settings.isCoreProviderVisible(.grok) else { return }
                UserDefaults.standard.set(true, forKey: askedKey)
                let alert = NSAlert()
                alert.messageText = Harness.grokBuild.displayName + " · " + L10n.Workbench.Library.Hook.confirmShare
                alert.informativeText = [
                    L10n.Workbench.Library.Hook.confirmBody, item.path,
                    L10n.Workbench.Library.Hook.event + " · " + item.nativeEvent,
                    L10n.Workbench.Library.Hook.matcher + " · " + L10n.Workbench.Library.Hook.allTools,
                    L10n.Workbench.Library.Hook.timeout + " · " + String(item.timeout ?? 0),
                    item.command
                ].joined(separator: "\n")
                alert.addButton(withTitle: L10n.Common.cancel)
                alert.addButton(withTitle: L10n.Workbench.Library.Hook.confirmWrite)
                guard alert.runModal() == .alertSecondButtonReturn,
                      store.settings.isCoreProviderVisible(.grok) else { return }
                let result = try await library.applyHookPlan(plan)
                guard result.problems.isEmpty else { status = .invalid; return }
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
