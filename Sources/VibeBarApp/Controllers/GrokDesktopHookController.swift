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
                        (offer && NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.grokapp.desktop") != nil
                         && !UserDefaults.standard.bool(forKey: askedKey)) else { return }
                let plan = try await library.desktopPlan()
                guard let item = plan.items.first, item.action == .add else { status = .invalid; return }
                guard store.settings.isCoreProviderVisible(.grok) else { return }
                UserDefaults.standard.set(true, forKey: askedKey)
                let alert = NSAlert()
                alert.messageText = L10n.Workbench.Library.Hook.confirmShare
                // No existing hook key describes these consent consequences.
                // Use complete fallback sentences until the catalog ships them.
                let notice = L10n.resolvedLocale.hasPrefix("zh")
                    ? "Cursor IDE 和 CLI 也会执行此命令，Vibe Bar 会忽略它们的事件。安装用户钩子后，Grok Build 会在更多文件夹中要求确认信任。"
                    : "Cursor IDE and CLI also run this command. Vibe Bar ignores their events. With user hooks installed, Grok Build asks you to trust more folders."
                alert.informativeText = [
                    Harness.grokBuild.displayName, L10n.Workbench.Library.Hook.confirmBody, notice,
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
