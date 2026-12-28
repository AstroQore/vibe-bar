import Foundation
import VibeBarCore

/// Window-scoped state for the Workbench, built on first open.
///
/// The Workbench's page models are expensive enough to be worth keeping —
/// the usage page holds a whole query snapshot and can be polling — but
/// pointless for the menu-bar-only session that never opens the window. So
/// `AppEnvironment` holds this lazily, and the models inside it are lazy in
/// turn: opening the Workbench on Sessions never builds the usage queries.
///
/// The laziness is spelled out with explicit storage rather than `lazy var`
/// because something has to be able to ask "was this ever built?" without
/// building it: `stopBackgroundWork` runs when the window closes, and a
/// teardown that constructs the models it is tearing down (opening a SQLite
/// index on the way out, for a page the user never opened) would be worse
/// than the leak it fixes.
@MainActor
final class WorkbenchServices: ObservableObject {
    private let usageLedger: UsageEventLedger?
    private let costService: CostUsageService
    private let settingsStore: SettingsStore
    private let skillsService: SkillsService
    /// The app-wide session index, shared with the MCP surface exactly as
    /// `skillsService` is — see `SharedSessionIndex`. A closure, not the
    /// value: building it opens `session_index.sqlite3`, and only the
    /// Sessions page should be able to cause that.
    private let sessionIndex: () -> SharedSessionIndex
    private let insights: SessionInsightsController
    /// The sync group: other devices' sessions, transcripts and skill states.
    let deviceSync: DeviceSyncModel?

    private var usagePageSelected = false
    private var windowPresented = false
    private var usageRunning = false

    func usagePageChanged(_ selected: Bool) {
        usagePageSelected = selected
        reconcileUsage()
    }

    func windowPresentationChanged(_ presented: Bool) {
        windowPresented = presented
        reconcileUsage()
    }

    private func reconcileUsage() {
        let active = usagePageSelected && windowPresented
        guard usageRunning != active else { return }
        usageRunning = active
        deviceSync?.showUsage(active)
        if active { usageStats.activate() }
        else { usageStatsStorage?.stop() }
    }

    private var usageStatsStorage: UsageStatsViewModel?
    private var sessionsStorage: SessionManagerModel?
    private var sessionsPageStorage: SessionsPageController?
    private var skillsStorage: SkillsManagerModel?
    private var libraryStorage: AgentLibraryManagerModel?

    init(
        usageLedger: UsageEventLedger?,
        costService: CostUsageService,
        settingsStore: SettingsStore,
        skillsService: SkillsService,
        sessionIndex: @escaping () -> SharedSessionIndex,
        insights: SessionInsightsController,
        deviceSync: DeviceSyncModel? = nil
    ) {
        self.deviceSync = deviceSync
        self.usageLedger = usageLedger
        self.costService = costService
        self.settingsStore = settingsStore
        self.skillsService = skillsService
        self.sessionIndex = sessionIndex
        self.insights = insights
    }

    var usageStats: UsageStatsViewModel {
        if let usageStatsStorage { return usageStatsStorage }
        let model = UsageStatsViewModel(ledger: usageLedger, sessionIndex: sessionIndex)
        usageStatsStorage = model
        return model
    }

    var sessions: SessionManagerModel {
        if let sessionsStorage { return sessionsStorage }
        let model = SessionManagerModel(settingsStore: settingsStore, index: sessionIndex())
        model.deviceSync = deviceSync
        sessionsStorage = model
        return model
    }

    /// The Sessions page's column models over `sessions`, with the
    /// structure service behind its turn view and list stats. Building it
    /// opens nothing; the service opens `session_structure.sqlite3` on its
    /// first read.
    var sessionsPage: SessionsPageController {
        if let sessionsPageStorage { return sessionsPageStorage }
        let controller = SessionsPageController(
            manager: sessions,
            structure: SessionStructureService.live(),
            detail: SessionDetailStatsService.live(ledger: usageLedger)
        )
        controller.insights = insights
        insights.attach(page: controller)
        sessionsPageStorage = controller
        return controller
    }

    /// Lazy for the same reason as the usage page, and more so: building it
    /// opens `~/.vibebar/skills.json` and, on first activation, walks every
    /// agent CLI's skills directory. The service behind it is the app-wide
    /// one, shared with MCP's `skills.install`.
    var skills: SkillsManagerModel {
        if let skillsStorage { return skillsStorage }
        let model = SkillsManagerModel(settingsStore: settingsStore, service: skillsService)
        skillsStorage = model
        return model
    }

    /// The Library's MCP and AGENTS.md pages share this model, so moving
    /// between the two sidebar pages keeps the last inventory on screen.
    /// Building it reads nothing; each page refreshes its own resource.
    var library: AgentLibraryManagerModel {
        if let libraryStorage { return libraryStorage }
        let model = AgentLibraryManagerModel(homeDirectory: RealHomeDirectory.url)
        libraryStorage = model
        return model
    }

    /// Wind down anything a closed window left running. The models stay, so
    /// re-opening is still instant and `activate()` restarts what it needs.
    func stopBackgroundWork() {
        windowPresentationChanged(false)
        if let sessionsPageStorage {
            sessionsPageStorage.stop()
        } else {
            sessionsStorage?.stop()
        }
    }
}
