import AppKit
import Foundation
import Combine
import Synchronization
import VibeBarCore

@MainActor
final class AppEnvironment: ObservableObject {
    let grokDesktopHook = GrokDesktopHookController()
    let accountStore: AccountStore
    let settingsStore: SettingsStore
    @Published var consoleCreditReadings: [ConsoleCreditProvider: ConsoleCreditReading] = [:]
    @Published var consoleCreditTasks: [ConsoleCreditProvider: Task<Void, Never>] = [:]
    let quotaService: QuotaService
    let scheduler: QuotaRefreshScheduler
    let serviceStatus: ServiceStatusController
    let costService: CostUsageService
    let remoteProbeService: RemoteProbeService
    let updateController: AppUpdateController
    /// Per-page card arrangement, shared by the popover and the Settings
    /// layout editor. Loads `~/.vibebar/layout.json` once at startup.
    let pageLayout: PageLayoutModel
    /// Per-request usage ledger, opened once. `nil` when the SQLite file
    /// cannot be opened — every reader treats that as "no history", so a
    /// broken ledger costs the usage page, not the app.
    let usageLedger: UsageEventLedger?
    private(set) lazy var deviceSync: DeviceSyncModel = {
        let preferences = settingsStore.settings.deviceSync
        if DemoMode.isEnabled {
            let members = deviceSyncDemo?.status.details ?? []
            if let ledger = usageLedger, let local = members.first(where: \.isLocal)?.id {
                let peers = Set(members.map(\.id)).subtracting([local])
                Task { try? await ledger.attachDemoDevices(local: local, peers: peers) }
            }
            return DeviceSyncModel(engine: nil, usage: nil,
                presentation: deviceSyncDemo ?? .init(preferences: preferences),
                overview: DeviceSyncDemo.overviewPreview ?? { _ in .init(total: .empty, byDevice: [:]) },
                libraryPreview: DeviceSyncDemo.libraryPreview,
                previewTranscript: DeviceSyncDemo.transcriptPreview,
                previewSessions: DeviceSyncDemo.sessionPreview,
                sharedActivity: DeviceSyncDemo.sharedActivity)
        }
        let usageAllowed = Mutex(preferences.syncUsage)
        let quotaAmountsAllowed = Mutex(preferences.includeQuotaAmounts)
        let privacyPaused = Mutex(settingsStore.settings.costData.privacyModeEnabled ||
                                  settingsStore.costPrivacyRecovery != .inactive)
        let availability = UsageSummaryAvailability.production
        let engine = DeviceSyncEngine(usageAvailability: availability,
                                      usageSyncAllowed: { usageAllowed.withLock { $0 } },
                                      allowsQuotaAmounts: { quotaAmountsAllowed.withLock { $0 } },
                                      privacyPaused: { privacyPaused.withLock { $0 } })
        let usage = usageLedger.map {
            DeviceSyncUsageService(ledger: $0, engine: engine, requiresCostAuthority: true, availability: availability,
                syncUsage: { [weak settingsStore] in settingsStore?.settings.deviceSync.syncUsage == true })
        }
        let library = DeviceSyncLibraryService(engine: engine, skills: skillsService,
            ensureCollections: { _ in try await engine.ensureCurrentCollections() })
        return DeviceSyncModel(engine: engine, usage: usage, library: library, presentation: .init(preferences: preferences),
            quota: DeviceSyncQuotaService(engine: engine),
            sessions: DeviceSyncSessionService(engine: engine, ledger: usageLedger),
            transcripts: DeviceSyncTranscriptService(engine: engine, sessionReader: SessionReviewIndex()),
            localSessionIndex: { [weak self] in
                guard let index = self?.sessionIndexStorage else { return (nil, 0) }
                return (index.store, index.refreshes?.state.generation ?? 0)
            },
            overview: { [weak self] tools in
                self?.deviceSyncOverview(tools: tools) ?? .init(total: .empty, byDevice: [:])
            },
            localQuota: { [weak self] in
                guard let self else { return .init() }
                let settings = self.settingsStore.settings
                return .init(accounts: self.accountStore.accounts.map {
                    self.quotaService.localQuotaForSync($0, settings: settings)
                }, settings: settings)
            },
            quotaIdentityReady: { [weak self] in self?.quotaService.quotaAccountSubjectsReady ?? false },
            resolveQuotaSubjects: { [weak self] quota in
                await self?.quotaService.resolveQuotaSubjectContinuity { tool, email in
                    await quota.hasPublishedForecastLane(tool: tool, email: email)
                }
            },
            quotaPresentation: { [weak self] in
                guard let self else { return nil }
                return settingsStore.settings.deviceSyncQuotaPresentation(registry: quotaService.fieldRegistry)
            },
            localCost: { [weak self] in self?.costService.deviceSyncLocalCost() },
            selectedProbes: { [weak self] in self?.settingsStore.settings.remoteCostIncludedMachineIDs ?? [] },
            privacyPauseChanged: { paused in privacyPaused.withLock { $0 = paused } },
            usageConsentChanged: { allowed in usageAllowed.withLock { $0 = allowed } },
            quotaConsentChanged: { allowed in quotaAmountsAllowed.withLock { $0 = allowed } },
            writePreferences: { [weak self] preferences in
                guard let store = self?.settingsStore else { return }
                let consentChanged = preferences.quotaAmountsConsent != store.settings.deviceSync.quotaAmountsConsent
                let quotaChanged = preferences.syncQuota != store.settings.deviceSync.syncQuota
                store.settings.deviceSync = preferences
                if consentChanged || quotaChanged { store.flush() }
            },
            usageChanged: { [weak self] in
                guard let self else { return }
                scheduleRemoteCostAggregation(machineIDs: settingsStore.settings.remoteCostIncludedMachineIDs)
            },
            costPaused: { [weak self] in self?.costService.isCostCollectionPaused ?? true },
            groupComputing: { [weak self] active in self?.costService.setGroupComputing(active) },
            readingTotals: { [weak self] active in self?.costService.setReadingGroupTotals(active) },
            invalidateCost: { [weak self] in
                self?.remoteCostAggregationGeneration &+= 1
                self?.costService.invalidateSelection()
            },
            forecastActivityChanged: { [weak self] activity in self?.quotaService.applyDeviceSyncActivity(activity) })
    }()
    private let deviceSyncDemo: DeviceSyncPresentation?
    private let quotaSubjectPersistence: CurrentValueSubject<Bool, Never>

    /// Local MCP server. Built here so its lifetime matches the app's; the
    /// socket itself exists only while `AppSettings.mcpServer.enabled` is on.
    private(set) var mcp: MCPController!
    /// The memory engine for the bound Obsidian vault (`docs/memory-engine.md`).
    private(set) var memory: MemoryController!
    /// Pushes rendered slides to the user's e-ink panels. Built in `start()`
    /// for the same reason `mcp` is: its data source is this environment, so
    /// it cannot exist before the services it reads from do.
    private(set) var einkSyncService: EInkSyncService!
    /// One skills actor for the whole process, shared by the Workbench's
    /// Skills page and the MCP `skills.install` tool. Two instances would mean
    /// two writers doing read-modify-write on `~/.vibebar/skills.json`, so an
    /// agent installing a skill while the page is open could drop a record.
    /// Free to hold: the registry file is read lazily on first access.
    let skillsService = SkillsService()
    /// The optional model-calling layer. It reads the user's model settings
    /// through `modelGatewayEnvironment`, which a settings sink in `init` keeps current, so a
    /// call never touches the main actor; everything is off until the user
    /// turns it on (`ModelEndpointSettings`).
    let modelGatewayEnvironment = ModelGatewayEnvironmentBox()
    private(set) lazy var modelGateway: ModelGateway = {
        let box = modelGatewayEnvironment
        return ModelGateway(environment: { box.value })
    }()
    /// Quota alerts as macOS notifications. Evaluated after each successful
    /// refresh (the `$lastSuccessByAccount` sink); asks for permission only
    /// when the user turns alerts on in Settings.
    let quotaAlerts = QuotaAlertNotifier()
    /// Session status, turn-end notifications, work categories, project
    /// suggestions and skill diagnostics (`ModelInsightSettings`). Built in
    /// `start()`; every feature is off until its switch is on.
    private(set) var sessionInsights: SessionInsightsController!
    /// Whole-window size estimates per (account, bucket), computed off the
    /// main actor after a refresh and published only when one changes. Views
    /// read this dictionary; nothing queries the ledger while drawing.
    @Published private(set) var capacityEstimates: [SubscriptionHistoryKey: QuotaCapacityEstimate] = [:]
    /// The ledger answers the estimates were computed from, keyed by account
    /// and bucket and stamped with the window start and ledger revision.
    private var capacityAccounts: [AccountIdentity] = []
    private var capacityLedgerTask: Task<Void, Never>?
    private var capacityUsageCache: [SubscriptionHistoryKey: CapacityUsageEntry] = [:]
    /// What this Mac logged, in the current window, for each product of a
    /// shared pool that is exactly one local harness
    /// (`QuotaProductHarnessTable`). Computed in the same pass as the
    /// estimates, under the same gates; absent means "say nothing".
    @Published private(set) var productLocalUsage: [QuotaProductUsageKey: QuotaProductLocalUsage] = [:]
    private var productUsageCache: [QuotaProductUsageKey: CapacityUsageEntry] = [:]
    private var capacityTask: Task<Void, Never>?
    private var capacityPending = false
    /// The opt-in daily skill update check. Built outside demo mode only;
    /// idle — no timer, no request — while its setting is off (the default).
    private var skillUpdateCheckDriver: SkillUpdateCheckDriver?

    @Published private(set) var hasClaudeWebCookies: Bool
    @Published private(set) var hasOpenAIWebCookies: Bool
    @Published private(set) var hasGeminiWebCookies: Bool
    @Published private(set) var hasGrokWebCookies: Bool
    @Published private(set) var isImportingOpenAIBrowserCookies = false
    @Published private(set) var isImportingClaudeBrowserCookies = false
    @Published private(set) var isImportingGeminiBrowserCookies = false
    @Published private(set) var isImportingGrokBrowserCookies = false
    @Published private(set) var openAIBrowserCookieImportStatus: BrowserCookieImportStatus?
    @Published private(set) var claudeBrowserCookieImportStatus: BrowserCookieImportStatus?
    @Published private(set) var geminiBrowserCookieImportStatus: BrowserCookieImportStatus?
    @Published private(set) var grokBrowserCookieImportStatus: BrowserCookieImportStatus?
    @Published private(set) var routeHealth: [PrimaryProviderRoute: PrimaryProviderRouteHealth]
    @Published private(set) var pricingRefreshStatus = MultiSourcePricingRefresher.loadStatus()
    @Published private(set) var isRefreshingPricing = false
    @Published private(set) var menuBarWatchdog: MenuBarBlockWatchdog?

    private let openAIWebLoginController = OpenAIWebLoginController()
    private let claudeWebLoginController = ClaudeWebLoginController()
    private let miscWebLoginRegistry = MiscWebLoginRegistry()
    private let workbenchWindowController = WorkbenchWindowController()
    private let onboardingWindowController = OnboardingWindowController()
    /// Opens the compact popover from its status item. Installed by the
    /// `AppDelegate` once the status item exists, so the setup assistant's
    /// Finish can land the user on the readout; nil in demo mode, where
    /// there is no status item to anchor to.
    var presentPopoverHandler: (() -> Void)?
    private var einkWakeObserver: NSObjectProtocol?
    private var workbenchServicesStorage: WorkbenchServices?
    private let sessionIndexOpener = SharedSessionIndex.StoreOpener()
    private var sessionIndexStorage: SharedSessionIndex?
    private var sessionIndexPreparation: Task<SessionIndexReparse.Outcome?, Never>?
    private var sessionIndexMaintenance: Task<Void, Never>?
    private var changingCostPrivacy = false
    private var failedCostPrivacyIntent: Bool?
    private var cancellables: Set<AnyCancellable> = []
    private var routineBudgetInFlightAccountIds: Set<String> = []
    private var lastRoutineBudgetAttemptByAccount: [String: Date] = [:]
    private var persistentClaudeCookieImportInFlight = false
    private var browserClaudeCookieImportInFlight = false
    private var persistentOpenAICookieImportInFlight = false
    private var browserOpenAICookieImportInFlight = false
    private var browserGeminiCookieImportInFlight = false
    private var browserGrokCookieImportInFlight = false
    private var pricingRefreshTask: Task<Void, Never>?
    private var costScanTask: Task<Void, Never>?
    /// Last quota this environment reacted to, per account. See the
    /// `$lastSuccessByAccount` sink.
    private var handledQuotaByAccount: [String: AccountQuota] = [:]
    private var webCookiePresenceProbedAt: Date?
    private var webCookiePresenceGeneration: UInt64 = 0
    private var routeHealthProbeGeneration: UInt64 = 0
    private var routeHealthWriteGeneration: [PrimaryProviderRoute: UInt64] = [:]
    private var remoteCostAggregationGeneration: UInt64 = 0
    private var menuBarReregisterHandler: (() -> Void)?
    /// Long enough to fold the probes of one refresh burst — the Gemini card
    /// refreshes two providers back to back — and short enough that a cookie
    /// change made outside Vibe Bar still shows up on the next manual refresh.
    private static let webCookiePresenceTTL: TimeInterval = 5

    init(deviceSyncDemo: DeviceSyncPresentation? = nil) {
        self.deviceSyncDemo = deviceSyncDemo
        let settings = SettingsStore()
        // Before anything below can contact a provider. A sink keeps it current.
        ExitRegionGuard.shared.apply(settings.settings.exitRegionGuard)
        let quotaSubjectPersistence = CurrentValueSubject<Bool, Never>(false)
        self.quotaSubjectPersistence = quotaSubjectPersistence
        let isDemo = DemoMode.isEnabled
        self.updateController = AppUpdateController(
            updateChannel: settings.settings.updateChannel,
            // Sparkle would otherwise read its own defaults and may decide a
            // daily check is due the moment the updater starts.
            isEnabled: !isDemo
        )
        let accounts = AccountStore(request: AccountReloadRequest(settings: settings.settings))
        let service = QuotaService.makeDefault(
            mockProvider: { [weak settings] in
                settings?.mockEnabled ?? false
            },
            pollInterval: { [weak settings] in settings?.settings.refreshIntervalSeconds ?? 300 },
            retentionProvider: { [weak settings] in
                settings?.settings.costData.retentionDays ?? CostDataSettings.defaultRetentionDays
            },
            initialAccountIds: accounts.accounts.compactMap { account in
                // API-key providers need their setup state when the instance
                // has no key, even if a previous reading is on disk.
                if (account.tool == .openCodeGo || account.tool == .vercelTokenPass || account.tool == .deepSeek), account.source == .notConfigured, !DemoMode.isEnabled {
                    return nil
                }
                return account.id
            },
            initialSubjectAccountIDs: accounts.accounts.filter {
                ($0.accountId ?? "").isEmpty && $0.tool != .gemini
            }.map(\.id),
            geminiWebFallback: { account, cookieHeader in
                try await GeminiWebQuotaCalibrator.shared.fetch(
                    account: account,
                    cookieHeader: cookieHeader
                )
            },
            persistQuotaSubjects: { quotaSubjectPersistence.value }
        )

        self.settingsStore = settings
        self.accountStore = accounts
        self.quotaService = service
        self.pageLayout = PageLayoutModel(settingsStore: settings)
        self.serviceStatus = ServiceStatusController()
        let ledger: UsageEventLedger?
        do {
            ledger = try UsageEventLedger()
        } catch {
            SafeLog.warn("Opening the usage ledger failed: \(SafeLog.sanitize(error.localizedDescription))")
            ledger = nil
        }
        self.usageLedger = ledger
        let costService = CostUsageService(mockProvider: { [weak settings] in
            settings?.mockEnabled ?? false
        }, costDataSettingsProvider: { [weak settings] in
            settings?.settings.costData ?? .default
        }, usageLedger: ledger)
        self.costService = costService
        self.remoteProbeService = RemoteProbeService()

        // Give the quota refresh path the same activity inputs the popover
        // passes when it renders a forecast (see
        // `SubscriptionUtilizationView.paceForecast(for:)`), so the projection
        // recorded into the forecast timeline is the projection the user saw.
        // Cached published state only — this runs after every successful quota
        // refresh and must never trigger a cost scan.
        service.activityContextProvider = { [weak costService] tool in
            guard let snapshot = costService?.quotaActivitySnapshot(for: tool) else { return .empty }
            return QuotaActivityContext(
                heatmap: snapshot.heatmap,
                dailyActivity: snapshot.dailyHistory
            )
        }
        // What the discovered-field registry must not forget: every field a
        // mini window selects, every field the user has named, and every
        // *group* the user has named — shared or per-window. Anything else
        // that vanishes from a provider's response was never the user's and
        // drops on the next refresh.
        service.registryKeepProvider = { [weak settingsStore] in
            guard let settings = settingsStore?.settings else { return QuotaFieldKeepSet() }
            let mini = settings.miniWindow
            var fieldIds = Set(mini.customLabels.keys)
            var groupKeys = Set(mini.groupLabels.keys)
            for window in mini.windows {
                fieldIds.formUnion(window.fieldIds)
                fieldIds.formUnion(window.customLabels.keys)
                groupKeys.formUnion(window.groupLabels.keys)
                // Per-style names claim their targets too — a tile-only
                // rename must anchor a discovered field exactly like a
                // window-level one.
                for labels in window.modeCustomLabels.values {
                    fieldIds.formUnion(labels.keys)
                }
                for labels in window.modeGroupLabels.values {
                    groupKeys.formUnion(labels.keys)
                }
            }
            // The menu bar selects from the same registry: a discovered
            // bucket shown only there must survive a response that
            // temporarily omits it.
            //
            // A composed strip is a *second* referrer, and one the default
            // strip knows nothing about — a block can name a bucket the field
            // list never selected, through the block itself, a colour that
            // follows a quota, or a visibility rule. Its references are kept
            // whether or not custom mode is currently on, because a stored
            // composition is exactly the arrangement switching back restores.
            for kind in MenuBarItemKind.allCases {
                let item = settings.menuBarItem(kind)
                fieldIds.formUnion(item.selectedFieldIds)
                fieldIds.formUnion(item.customLabels.keys)
                if let composition = item.composition {
                    fieldIds.formUnion(composition.referencedFieldIds)
                }
            }
            // E-ink slides are a third referrer. A bucket chosen only for a
            // panel has no mini window and no menu-bar item behind it, so
            // without this a provider response that briefly omits it would
            // drop it from the registry — and the slide would quietly stop
            // drawing that row.
            fieldIds.formUnion(
                settings.einkSync.referencedQuotaFieldIDs(layouts: settings.einkCanvasLayouts)
            )
            return QuotaFieldKeepSet(fieldIds: fieldIds, groupKeys: groupKeys)
        }

        if isDemo {
            // No Keychain in demo mode. A web-sourced demo account stands in
            // for "cookies are present", which is all these flags gate.
            func declaresWebAccount(_ tool: ToolType) -> Bool {
                accounts.accounts(for: tool).contains { $0.source == .webCookie }
            }
            self.hasClaudeWebCookies = declaresWebAccount(.claude)
            self.hasOpenAIWebCookies = declaresWebAccount(.codex)
            self.hasGeminiWebCookies = declaresWebAccount(.gemini)
            self.hasGrokWebCookies = declaresWebAccount(.grok)
        } else {
            self.hasClaudeWebCookies = ClaudeWebCookieStore.hasCookieHeader()
            self.hasOpenAIWebCookies = OpenAIWebCookieStore.hasCookieHeader()
            self.hasGeminiWebCookies = GeminiWebCookieStore.hasCookieHeader()
            self.hasGrokWebCookies = GrokWebCookieStore.hasCookieHeader()
        }
        // Filled in by the async probe at the end of `init`. Checking all
        // twelve routes synchronously here meant launch blocked on a dozen
        // Keychain round trips plus a `/bin/ps` spawn before the menu bar item
        // even appeared; the surfaces that read this treat a missing route as
        // "not checked yet", which for the first few milliseconds is the truth.
        self.routeHealth = [:]

        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [weak accounts, weak settings] in
                guard let accounts, let settings else { return [] }
                if settings.mockEnabled {
                    return MockDataProvider.sampleAccounts()
                }
                return QuotaAccountPolicy.candidates(accounts.accounts, settings: settings.settings)
            },
            // Cursor's account reads Grok's pool on The X Subscription: not
            // polled automatically there, still refreshed when a caller names
            // `cursor` (`XSubscriptionPolicy`).
            automaticAccountFilter: { [weak accounts, weak service] candidates in
                let grokQuota = accounts?.accounts(for: .grok).first.flatMap { service?.localCachedQuota(for: $0.id) }
                return QuotaAccountPolicy.automaticallyPolled(candidates, grok: grokQuota)
            },
            intervalProvider: { [weak settings] in
                settings?.refreshIntervalSeconds ?? AppSettings.default.refreshIntervalSeconds
            }
        )
        self.scheduler = scheduler
        grokDesktopHook.start(settings, cost: costService)

        // Ahead of every sink that refreshes, so an edit is in force for it.
        settings.$settings
            .map(\.exitRegionGuard)
            .removeDuplicates()
            .sink { ExitRegionGuard.shared.apply($0) }
            .store(in: &cancellables)

        // Re-schedule + reload accounts when interval / mock / usage mode
        // changes. Quota refresh is cheap (in-memory + a couple of HTTPS
        // calls) so we always trigger it.
        settings.$settings
            .dropFirst()
            .removeDuplicates {
                $0.refreshIntervalSeconds == $1.refreshIntervalSeconds
                    && $0.mockEnabled == $1.mockEnabled
                    && $0.codexUsageMode == $1.codexUsageMode
                    && $0.claudeUsageMode == $1.claudeUsageMode
                    && $0.geminiUsageMode == $1.geminiUsageMode
                    && $0.antigravityUsageMode == $1.antigravityUsageMode
                    && $0.miscProviderInstances == $1.miscProviderInstances
            }
            .sink { [weak self] settings in
                guard let self else { return }
                // Adapters resolve usage modes and misc-provider plans from
                // settings.json on disk; make sure the edit is there before
                // the refresh this sink triggers reads it. `@Published` emits
                // during willSet, so flush the emitted value, not the store's.
                self.settingsStore.flush(settings)
                // Same reason the reload takes the emitted value: the store
                // still holds the previous settings at this point.
                let reload = self.accountStore.reload(AccountReloadRequest(settings: settings))
                self.recheckPrimaryRouteHealth()
                self.scheduler.reschedule()
                // The refresh reads the accounts, so it waits for the reload.
                Task { @MainActor [weak self] in
                    await reload.value
                    self?.scheduler.triggerRefresh()
                }
            }
            .store(in: &cancellables)

        // The browsers cookie imports may read follow the setting from the
        // first load on; the importers read the mirror, not the store.
        BrowserCookieImportPreference.apply(settings.settings.cookieImportBrowsers)
        settings.$settings
            .map(\.cookieImportBrowsers)
            .removeDuplicates()
            .dropFirst()
            .sink { BrowserCookieImportPreference.apply($0) }
            .store(in: &cancellables)

        // Cost re-scan is the expensive path (full filesystem walk + JSONL
        // parse). Outside its own slow loop, only run it when the *data
        // source* actually changes — mock mode or claude usage mode. The
        // refresh-interval slider has no effect on what cost data we'd read,
        // so a flurry of slider edits shouldn't kick off back-to-back full
        // scans. Debounce smooths multi-step settings transitions too.
        settings.$settings
            .dropFirst()
            .removeDuplicates {
                $0.mockEnabled == $1.mockEnabled
                    && $0.claudeUsageMode == $1.claudeUsageMode
                    && $0.codexUsageMode == $1.codexUsageMode
                    && $0.geminiUsageMode == $1.geminiUsageMode
                    && $0.antigravityUsageMode == $1.antigravityUsageMode
            }
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    await self?.costService.refreshAll()
                }
            }
            .store(in: &cancellables)

        settings.$settings
            .dropFirst()
            .map(\.costData)
            .removeDuplicates()
            .sink { [weak self] costData in
                guard self?.changingCostPrivacy == false else { return }
                Task { @MainActor in
                    await self?.costService.applyCostDataSettings()
                    if !costData.privacyModeEnabled {
                        await self?.costService.refreshAll()
                    }
                }
            }
            .store(in: &cancellables)

        settings.$settings
            .dropFirst()
            .map(\.updateChannel)
            .removeDuplicates()
            .sink { [weak self] channel in
                self?.updateController.setUpdateChannel(channel)
            }
            .store(in: &cancellables)

        // An edit to the alert settings is evaluated at once: switching alerts
        // off forgets the record, switching a kind on takes its silent first
        // look. Both are user actions, never refresh ticks.
        settings.$settings
            .dropFirst()
            .map(\.quotaAlerts)
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleQuotaAlertEvaluation() }
            .store(in: &cancellables)

        // Privacy mode clears derived spend data, the window estimates included.
        settings.$settings
            .dropFirst()
            .map(\.costData.privacyModeEnabled)
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleCapacityEstimates() }
            .store(in: &cancellables)

        settings.$settings
            .map(\.enabledConsoleCredits)
            .removeDuplicates()
            .sink { [weak self] enabled in self?.applyConsoleCreditSettings(enabled) }
            .store(in: &cancellables)

        quotaAlerts.install()
        quotaAlerts.openPopover = { [weak self] in self?.presentPopoverHandler?() }

        settings.$settings
            .dropFirst()
            .map(\.pricingRefreshIntervalSeconds)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.schedulePricingRefreshLoop()
            }
            .store(in: &cancellables)

        settings.$settings
            .dropFirst()
            .map(\.modelPricingOverrides)
            .removeDuplicates()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] overrides in
                guard let self else { return }
                let result = MultiSourcePricingRefresher.rebuildFromCaches(
                    overrides: overrides
                )
                self.pricingRefreshStatus = result.status
                if result.changed {
                    _ = PricingResolver.reloadIfChanged()
                    Task { @MainActor [weak self] in
                        await self?.costService.refreshAll()
                    }
                }
            }
            .store(in: &cancellables)

        // Remote facts become visible to cost surfaces only after the user
        // selects their machine IDs. Rebuild after either a successful Relay
        // import or a selection change; generation fencing prevents a slower
        // old selection from publishing after a newer click.
        remoteProbeService.$machines
            .combineLatest(
                settings.$settings
                    .map(\.remoteCostIncludedMachineIDs)
                    .removeDuplicates()
            )
            .sink { [weak self] _, machineIDs in
                self?.scheduleRemoteCostAggregation(machineIDs: machineIDs)
            }
            .store(in: &cancellables)

        // Last, and after every service it reads from is live: an agent that
        // connects the instant the socket appears must not race a half-built
        // environment. Demo mode keeps the server: its socket lives inside
        // the demo home and answers from the demo store, and the Settings
        // pane that documents it is one of the screenshots.
        let insights = SessionInsightsController(
            settingsStore: settings,
            gateway: modelGateway,
            environmentBox: modelGatewayEnvironment,
            notifier: quotaAlerts,
            sessionIndex: { [unowned self] in self.sessionIndex },
            workbenchOnScreen: { [unowned self] in self.workbenchWindowController.isWindowOnScreen }
        )
        sessionInsights = insights
        let memoryBox = modelGatewayEnvironment
        memory = MemoryController(
            settingsStore: settings,
            judge: ModelGatewayMemoryJudge(client: insights.client) {
                memoryBox.value.allowsDecision(for: .memoryJudge)
            },
            embedder: ModelGatewayMemoryEmbedder.isSupported(settings.settings.modelEndpoints)
                ? ModelGatewayMemoryEmbedder() : nil
        )
        let mcp = MCPController(environment: self)
        self.mcp = mcp
        mcp.start(settingsStore: settings)

        // E-ink sync reads the same cached quota and ledger the popover does,
        // so it is built here and handed a closure rather than its own copies
        // of anything. It stays idle until the settings say otherwise.
        let eink = EInkSyncService(snapshotProvider: { [weak self] request in
            guard let self else { throw CancellationError() }
            return await self.einkAssembler(selectedFieldIDs: request.quotaFieldIDs)
                .assemble(includeUsage: request.includesUsage)
        })
        self.einkSyncService = eink
        eink.apply(settings: settings.settings.einkSync, layouts: settings.settings.einkCanvasLayouts)

        settings.$settings
            .map(EInkConfiguration.init(settings:))
            .removeDuplicates()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak eink] configuration in
                eink?.apply(settings: configuration.sync, layouts: configuration.layouts)
            }
            .store(in: &cancellables)

        settings.$displayVisibility
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak eink] _ in eink?.displayedQuotasDidChange() }
            .store(in: &cancellables)

        // The model layer's copy of its settings and the privacy switch. A
        // cheap struct compare, so it runs on every settings change rather
        // than behind a debounce: turning privacy mode on must stop the
        // very next call.
        let modelBox = modelGatewayEnvironment
        settings.$settings.combineLatest(costService.$privacyRecovery)
            .map { settings, recovery in
                ModelGatewayEnvironment(settings: settings.modelEndpoints,
                    privacyModeEnabled: settings.costData.privacyModeEnabled || recovery != .inactive)
            }
            .removeDuplicates()
            .sink { modelBox.value = $0 }
            .store(in: &cancellables)

        // The Remote service uses a read-only ledger and skips credentials
        // and Relay requests in demo mode.
        remoteProbeService.start()

        // Demo mode stops here. Everything below either leaves the demo home
        // (provider, status, pricing and Relay refreshes; Keychain and browser
        // cookie imports) or would overwrite the snapshot the home shipped
        // with (the cost rescan). See `DemoMode`.
        guard !isDemo else { return }

        scheduler.onRefreshTriggered = { [weak self] in
            self?.refreshEnabledConsoleCredits(automatically: true)
        }
        scheduler.start()
        serviceStatus.start()
        settings.$settings.combineLatest(costService.$privacyRecovery)
            .removeDuplicates { previous, current in
                previous.0.deviceSync == current.0.deviceSync &&
                    previous.0.costData.privacyModeEnabled == current.0.costData.privacyModeEnabled &&
                    previous.0.remoteCostIncludedMachineIDs == current.0.remoteCostIncludedMachineIDs &&
                    previous.1 == current.1
            }
            .sink { [weak self] current, recovery in
                guard let self else { return }
                deviceSync.apply(preferences: current.deviceSync,
                                 privacyMode: current.costData.privacyModeEnabled || recovery != .inactive)
                deviceSync.requestRefresh()
            }
            .store(in: &cancellables)
        deviceSync.$presentation.map(\.status)
            .removeDuplicates()
            .combineLatest(settings.$settings.map(\.deviceSync.syncQuota).removeDuplicates())
            .sink { [weak self] status, enabled in
                guard let self else { return }
                if !enabled || !status.details.contains(where: \.isLocal) || status.local == .revoked {
                    updateQuotaSubjectPersistence(false)
                } else {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let member = await deviceSync.hasQuotaWorkspaceMembership()
                        guard deviceSync.presentation.status == status else { return }
                        updateQuotaSubjectPersistence(member && settingsStore.settings.deviceSync.syncQuota)
                    }
                }
            }
            .store(in: &cancellables)
        deviceSync.$presentation.map(\.quota)
            .removeDuplicates()
            .sink { [weak self, weak service] selection in
                service?.applyDeviceSyncQuota(selection)
                self?.scheduleCapacityEstimates()
            }
            .store(in: &cancellables)
        accounts.$accounts
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleCapacityEstimates() }
            .store(in: &cancellables)
        costService.$isRefreshing
            .removeDuplicates()
            .filter { !$0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleCapacityEstimates() }
            .store(in: &cancellables)
        if let ledger {
            capacityLedgerTask = Task { @MainActor [weak self] in
                for await _ in await ledger.capacityUsageChanges() {
                    guard let self else { break }
                    if !self.costService.isRefreshing { self.scheduleCapacityEstimates() }
                }
            }
        }
        deviceSync.startWhenConfigured()
        eink.start()
        skillUpdateCheckDriver = SkillUpdateCheckDriver(service: skillsService, settings: settings)
        syncCompanionSkillsAfterLaunch()
        installEInkWakeObserver()

        // Kick off the cost scan loop: once at launch, then on its own slow
        // cadence. Cost data updates slowly compared to live quota, and a
        // scan is far more expensive than a quota refresh, so it also runs on
        // data-source settings changes and the explicit Cost Data rescan
        // button — but never on the quota refresh interval.
        scheduleCostScanLoop()

        // Refresh every source immediately and then at the interval selected
        // in Settings. Each source has its own last-known-good cache, so one
        // broken upstream does not erase the other catalogs.
        schedulePricingRefreshLoop()
        recheckPrimaryRouteHealth()
        importPersistentClaudeCookiesAndRefreshIfNeeded()
        importClaudeBrowserCookiesAndRefreshIfNeeded()
        importPersistentOpenAICookiesAndRefreshIfNeeded()
        importOpenAIBrowserCookiesAndRefreshIfNeeded()
        importGeminiBrowserCookiesAndRefreshIfNeeded()
        importGrokBrowserCookiesAndRefreshIfNeeded()

        // Push Claude/Codex extras parsed by adapters into CostUsageService.
        //
        // Only the accounts whose quota actually changed: the publisher emits
        // the whole map on every single-account write, so walking all of it
        // made the work quadratic in account count, and both callees are
        // idempotent restatements for an unchanged quota anyway.
        service.$lastSuccessByAccount
            .receive(on: RunLoop.main)
            .sink { [weak self] map in
                guard let self else { return }
                for (accountID, quota) in map where self.handledQuotaByAccount[accountID] != quota {
                    self.handledQuotaByAccount[accountID] = quota
                    if let extras = quota.providerExtras {
                        self.costService.setLiveExtras(extras, for: quota.tool)
                    }
                    self.scheduleClaudeRoutineBudgetPatchIfNeeded(for: quota)
                }
                self.scheduleQuotaAlertEvaluation()
                // Window estimates wait for `capacityEvidenceRevision`: this
                // publish lands before the refresh's observations, cycles and
                // credits do, and an estimate from them would still count the
                // previous fill.
                if self.handledQuotaByAccount.contains(where: { map[$0.key] == nil }) {
                    self.handledQuotaByAccount = self.handledQuotaByAccount.filter {
                        map[$0.key] != nil
                    }
                }
            }
            .store(in: &cancellables)

        // A refresh's observations, cycles and credits are all published
        // before this moves, so the estimate never mixes a new used share
        // with the evidence from before it (an early refill it would miss).
        // The current value on subscribe is the launch pass.
        service.$capacityEvidenceRevision
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleCapacityEstimates()
            }
            .store(in: &cancellables)

        // A delayed same-clock receipt can re-arm a threshold independently
        // of the capacity estimator or the confidence of the preceding cycle.
        service.$historyByAccountBucket
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleQuotaAlertEvaluation() }
            .store(in: &cancellables)
    }

    deinit {
        pricingRefreshTask?.cancel()
        costScanTask?.cancel()
        capacityLedgerTask?.cancel()
    }

    /// Local cost scans on their own slow cadence, decoupled from the quota
    /// refresh interval the user controls in Settings.
    ///
    /// Fixed rather than configurable on purpose: this is a cost floor, not a
    /// feature. A full pass walks every session transcript on the machine, so
    /// the cadence has to stay well above the worst-case pass duration —
    /// exposing it as a setting would just let it be turned back into the
    /// permanent-scan behaviour this replaced.
    private static let costScanIntervalSeconds: TimeInterval = 15 * 60

    private func scheduleCostScanLoop() {
        costScanTask?.cancel()
        costScanTask = Task { @MainActor [weak self] in
            var appliedCostDataSettings = false
            while !Task.isCancelled {
                guard let self else { return }
                if !appliedCostDataSettings {
                    await self.costService.applyCostDataSettings()
                    appliedCostDataSettings = true
                }
                await self.costService.refreshAll()
                do {
                    try await Task.sleep(for: .seconds(Self.costScanIntervalSeconds))
                } catch {
                    return
                }
            }
        }
    }

    func refreshPricingNow() {
        guard !DemoMode.isEnabled else { return }
        Task { @MainActor [weak self] in
            await self?.refreshPricing()
        }
    }

    private func schedulePricingRefreshLoop() {
        pricingRefreshTask?.cancel()
        pricingRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshPricing()
                let seconds = max(
                    self.settingsStore.settings.pricingRefreshIntervalSeconds,
                    15 * 60
                )
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    return
                }
            }
        }
    }

    private func refreshPricing() async {
        guard !isRefreshingPricing else { return }
        isRefreshingPricing = true
        defer { isRefreshingPricing = false }

        let result = await MultiSourcePricingRefresher.refreshAll(
            overrides: settingsStore.settings.modelPricingOverrides
        )
        pricingRefreshStatus = result.status
        if result.changed {
            _ = PricingResolver.reloadIfChanged()
            await costService.refreshAll()
        }
    }

    /// Another device's reading of this account when it is newer than this
    /// Mac's own; `nil` otherwise and outside a group.
    func syncedQuota(accountID: String?) -> DeviceSyncQuotaSnapshot? {
        guard let accountID else { return nil }
        return deviceSync.presentation.quota.newerRemote(
            accountID: accountID, localFetchedAt: quotaService.localCachedQuota(for: accountID)?.queriedAt)
    }

    func deviceSyncOverview(tools: [ToolType]) -> DeviceSyncCostOverview {
        costService.deviceSyncOverview(tools: tools, localDeviceID: deviceSync.presentation.status.details.first(where: \.isLocal)?.id)
    }

    private func scheduleRemoteCostAggregation(machineIDs: Set<String>) {
        remoteCostAggregationGeneration &+= 1
        let generation = remoteCostAggregationGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Resolve both lanes for the same Probe selection, then publish
            // them together so a newly selected Probe cannot race its mirror.
            // A sync database that cannot be read costs its own devices, not
            // the Probes.
            let synced = (try? await deviceSync.costContribution(excludingMirrorsOf: machineIDs)) ?? .empty
            let snapshots = await remoteProbeService.costSnapshots(
                includingMachineIDs: machineIDs,
                replacements: synced.replacements
            )
            guard generation == remoteCostAggregationGeneration else { return }
            costService.setRemoteSnapshots(snapshots, contribution: synced,
                excluding: deviceSync.presentation.preferences.excludedCostDevices)
            deviceSync.didApplyUsageCost(synced)
        }
    }

    func account(for tool: ToolType) -> AccountIdentity? {
        if settingsStore.mockEnabled {
            return MockDataProvider.sampleAccounts().first { $0.tool == tool }
        }
        return accountStore.accounts(for: tool).first
    }

    func account(for instance: MiscProviderInstance) -> AccountIdentity? {
        if settingsStore.mockEnabled {
            return MockDataProvider.sampleAccounts().first { $0.tool == instance.tool }
        }
        return accountStore.account(forMiscProviderInstanceID: instance.id)
    }

    func quota(for tool: ToolType) -> AccountQuota? {
        guard let account = account(for: tool) else { return nil }
        // On The X Subscription, Cursor's account is a second reader of
        // Grok's pool: the menu bar, mini windows, e-ink, Overview and
        // editors see no Cursor quota, so nothing draws it twice or from a
        // copy that is no longer polled (`XSubscriptionPolicy`).
        if tool == .cursor, isXSubscriptionUnified { return nil }
        return displayedQuota(accountID: account.id)
    }

    /// An account's reading as a surface draws it: what is switched off is
    /// already gone (`DisplayVisibility.project`). Anything that records,
    /// forecasts, publishes or answers an agent reads `quotaService` instead.
    func displayedQuota(accountID: String) -> AccountQuota? {
        quotaService.cachedQuota(for: accountID).map(settingsStore.displayVisibility.project)
    }

    /// The panel's brand marks, rasterized once.
    ///
    /// Held rather than rebuilt with the assembler: the art is static, the
    /// threshold pass is the expensive part, and every refresh and every
    /// preview wants the same handful of PNGs.
    private static let sharedEInkLogos = EInkBrandLogos()

    var einkLogos: EInkBrandLogos { Self.sharedEInkLogos }

    /// Builds the assembler the E-ink sync engine and its preview share.
    ///
    /// Rebuilt per pass rather than stored, because it captures the ledger and
    /// the cost service as they are *now* — a stored assembler would keep a
    /// snapshot source alive across a settings change that replaced it.
    func einkAssembler(selectedFieldIDs: [String] = []) -> EInkDataAssembler {
        let usage: any EInkUsageQuerying = usageLedger.map {
            EInkLedgerUsageSource(ledger: $0)
        } ?? EInkEmptyUsageSource()
        return EInkDataAssembler(
            quotaLookup: { [weak self] tool in
                await MainActor.run { self?.quota(for: tool) }
            },
            usage: usage,
            allTimeCostSnapshots: { [weak self] in
                await MainActor.run {
                    guard let self else { return [] }
                    return ToolType.allCases.compactMap { self.costService.quotaActivitySnapshot(for: $0) }
                }
            },
            forecastLookup: { [weak self] tool, bucket in
                await MainActor.run {
                    guard let self, let account = self.account(for: tool) else { return nil }
                    let snapshot = self.costService.quotaActivitySnapshot(for: tool)
                    return self.quotaService.paceForecast(
                        accountId: account.id,
                        bucket: bucket,
                        activityHeatmap: snapshot?.heatmap,
                        dailyActivity: snapshot?.dailyHistory ?? [],
                        allowsPostResetGrace: true
                    )
                }
            },
            serviceStatus: { [weak self] in
                await MainActor.run {
                    guard let self else { return [] }
                    return Array(self.serviceStatus.snapshotByTool.values)
                }
            },
            logos: einkLogos,
            registry: quotaService.fieldRegistry,
            quotaPriority: EInkDataAssembler.priority(includingSelected: selectedFieldIDs)
        )
    }

    /// Installs or updates the companion skills this build ships (the
    /// `vibe-bar` and `vibe-bar-memory` skills) in `~/.agents/skills/`,
    /// once per launch, off the main thread and after launch has settled.
    /// An app update is a relaunch, so this is also how a new bundled
    /// version reaches every Mac. Edited copies are left alone and surface
    /// as an update on the Skills page (`SkillsService+Companions.swift`).
    private func syncCompanionSkillsAfterLaunch() {
        let service = skillsService
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(5))
            _ = await service.syncCompanionSkills()
        }
    }

    /// The panels were asleep with the Mac, so whatever they show is as stale
    /// as the sleep was long. One pass per enabled device on wake.
    private func installEInkWakeObserver() {
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.einkSyncService?.wakeFromSleep() }
        }
        einkWakeObserver = observer
    }

    func quota(for instance: MiscProviderInstance) -> AccountQuota? {
        guard let account = account(for: instance) else { return nil }
        return quotaService.cachedQuota(for: account.id)
    }

    /// Re-reads every account from the current settings without importing
    /// anything. A cookie import or delete changes what an always-present
    /// account (Muse, Mistral Vibe, Devin, Cursor) reports as its source, and
    /// that is only computed here — so the settings panel that made the change
    /// awaits this before refreshing.
    ///
    /// The probe runs off the main actor (`AccountStore.reload`); this returns
    /// once the newest reload has landed, so the caller's next read of
    /// `accountStore` sees it.
    func reloadAccounts() async {
        await accountStore.reload(AccountReloadRequest(settings: settingsStore.settings)).value
    }

    /// `reloadAccounts()` for synchronous call sites: the request is taken
    /// now, and `followUp` runs on the main actor once the newest reload has
    /// landed. Overlapping calls coalesce in `AccountStore` — the newest wins
    /// and every follow-up sees its result.
    private func reloadAccounts(then followUp: @escaping @MainActor () -> Void) {
        let reload = accountStore.reload(AccountReloadRequest(settings: settingsStore.settings))
        Task { @MainActor in
            await reload.value
            followUp()
        }
    }

    func reloadProviderCredentialsAndRefresh() {
        // The Refresh button reaches here too. Demo mode has nothing to
        // reload — no cookies, no credentials, no routes — and the importers
        // below read browser stores outside the demo home.
        guard !DemoMode.isEnabled else { return }
        // Forced: this is the path a login, a sign-out, or an explicit "reload
        // credentials" takes, so a cached presence reading would be exactly the
        // wrong answer.
        refreshWebCookiePresence(force: true)
        recheckPrimaryRouteHealth()
        importPersistentOpenAICookiesAndRefreshIfNeeded()
        importOpenAIBrowserCookiesAndRefreshIfNeeded()
        importPersistentClaudeCookiesAndRefreshIfNeeded()
        importClaudeBrowserCookiesAndRefreshIfNeeded()
        importGeminiBrowserCookiesAndRefreshIfNeeded()
        importGrokBrowserCookiesAndRefreshIfNeeded()
        // Cookies may have changed (login / re-login) — drop any stale
        // 1h failure cooldowns so the routine WebView probe gets a fresh
        // chance on the very next quota refresh.
        lastRoutineBudgetAttemptByAccount.removeAll()
        // Same reasoning for the misc-provider cookie re-import: its cooldown
        // exists to stop *scheduled* refreshes re-reading a signed-out
        // browser, and this path is the user saying the browser changed.
        MiscCookieAutoImporter.shared.resetCooldowns()
        // The credential probe runs off the main actor; the quota refresh
        // reads the accounts it found, so it waits for them.
        reloadAccounts { [weak self] in
            self?.scheduler.triggerRefresh()
        }
        serviceStatus.refreshAll()
    }

    func refreshAll() {
        reloadProviderCredentialsAndRefresh()
        refreshEnabledConsoleCredits()
        Task { @MainActor [weak self] in
            await self?.remoteProbeService.refresh()
        }
    }

    func retryCostPrivacyTransition() async -> Bool {
        guard let enabled = failedCostPrivacyIntent else { return false }
        return await setCostPrivacy(enabled)
    }

    func setCostPrivacy(_ enabled: Bool) async -> Bool {
        guard !changingCostPrivacy else { return false }
        changingCostPrivacy = true
        failedCostPrivacyIntent = enabled
        defer { changingCostPrivacy = false }

        costService.setPrivacyTransitionInFlight(true)
        let home = RealHomeDirectory.path
        let operation = await Task.detached(priority: .userInitiated) {
            GrokDesktopHook.beginPrivacy(home: home)
        }.value
        costService.setPrivacyTransitionInFlight(false)
        guard let operation else { return false }
        if enabled {
            var paused = settingsStore.settings
            paused.costData.privacyModeEnabled = true
            let saved = (try? await CostUsageService.retryPrivacyLock {
                try GrokDesktopHook.whilePrivate(operation.cleanup) {
                    settingsStore.flush(paused)
                }
            }) == true
            if saved { settingsStore.adoptFlushedPrivacySettings(paused) }
            let cleared = await costService.clearPrivateCostData(operation: operation.cleanup)
            if saved && cleared { failedCostPrivacyIntent = nil }
            return saved && cleared
        }

        // Stay private through a fresh clear. Only this explicit action can
        // use its ticket to reopen collection, even if settings were stale.
        guard await costService.clearPrivateCostData(operation: operation.cleanup) else { return false }
        var resumed = settingsStore.settings
        resumed.costData.privacyModeEnabled = false
        guard GrokDesktopHook.finishPrivacy(home: home, operation: operation, persistDisabled: {
            settingsStore.flush(resumed)
        }) else { return false }
        settingsStore.adoptFlushedPrivacySettings(resumed)
        failedCostPrivacyIntent = nil
        await costService.applyCostDataSettings()
        await costService.refreshAll()
        return true
    }

    func refreshCostUsage() {
        deviceSync.demandUsage(force: true)
        Task { @MainActor in
            await costService.refreshAll()
        }
    }

    func refresh(_ tool: ToolType) {
        refresh(tools: [tool])
    }

    func refresh(tools: [ToolType]) {
        let tools = tools.filter { !RetiredQuotaProviders.contains($0) }
        guard !tools.isEmpty, !DemoMode.isEnabled else { return }
        if tools.contains(.codex) { refreshConsoleCredits(.openAI) }
        if tools.contains(.claude) { refreshConsoleCredits(.anthropic) }
        if tools.contains(.gemini) { refreshConsoleCredits(.googleCloud) }
        refreshWebCookiePresence()
        for tool in tools {
            recheckPrimaryRouteHealth(provider: tool)
            // User-initiated: let the cookie re-import run again even if a
            // scheduled refresh already found the browser signed out.
            MiscCookieAutoImporter.shared.resetCooldown(for: tool)
        }
        // The sources on one card share a single account reload. Each
        // adapter still fetches using the account it was resolved against.
        reloadAccounts { [weak self] in
            guard let self else { return }
            for tool in tools {
                guard let account = self.account(for: tool) else { continue }
                Task { @MainActor in
                    _ = await self.quotaService.refresh(account)
                }
            }
        }
    }

    func refresh(_ instance: MiscProviderInstance) {
        guard let account = account(for: instance) else { return }
        MiscCookieAutoImporter.shared.resetCooldown(
            for: instance.tool, instanceID: instance.id
        )
        Task { @MainActor in
            _ = await quotaService.refresh(account)
        }
    }

    /// Re-probe the credential routes behind one provider, or all of them.
    ///
    /// Runs off the main actor: every route reads a credential file, a Keychain
    /// item, or — for AntiGravity — spawns `/bin/ps` and blocks on it, and this
    /// is reached from every refresh, including the one a popover open triggers.
    /// The results land back in one published assignment.
    func recheckPrimaryRouteHealth(provider: ToolType? = nil) {
        guard !DemoMode.isEnabled else { return }
        let routes = provider.map(PrimaryProviderRoute.routes(for:)) ?? PrimaryProviderRoute.allCases
        // Probes overlap: a slow all-route sweep can still be reading files
        // when a credential change fires a short provider-specific probe. The
        // newer probe describes the newer world, so each route remembers the
        // generation that last wrote it and an older sweep cannot roll it back.
        routeHealthProbeGeneration &+= 1
        let generation = routeHealthProbeGeneration
        Task { @MainActor [weak self] in
            let checked = await PrimaryProviderRouteHealthChecker.checkOffActor(routes, now: Date())
            guard let self else { return }
            var merged = self.routeHealth
            for (route, health) in checked {
                if let written = self.routeHealthWriteGeneration[route], written > generation { continue }
                merged[route] = health
                self.routeHealthWriteGeneration[route] = generation
            }
            // Every probe stamps a fresh `checkedAt`, so a plain comparison
            // would publish on every refresh; compare what Settings shows.
            if !PrimaryProviderRouteHealth.rendersSame(merged, self.routeHealth) {
                self.routeHealth = merged
            }
        }
    }

    /// Whether each provider has a saved web session cookie.
    ///
    /// Four Keychain round trips, and `SecureCookieHeaderStore` only caches
    /// *found* items — a provider the user has never signed into re-queries the
    /// Keychain every single time. That used to happen on the main actor once
    /// per refresh and once per *provider* refresh, so opening the Gemini card
    /// alone paid for eight of them. Probed off the actor, and reused inside one
    /// refresh burst so the Gemini pair does not probe twice.
    private func refreshWebCookiePresence(force: Bool = false) {
        let now = Date()
        if !force,
           let probedAt = webCookiePresenceProbedAt,
           now.timeIntervalSince(probedAt) < Self.webCookiePresenceTTL {
            return
        }
        webCookiePresenceProbedAt = now
        // The snapshot is all-or-nothing, so only the newest probe may publish:
        // a login or cookie deletion forces a fresh probe, and a still-running
        // older one finishing after it must not put the pre-login state back.
        webCookiePresenceGeneration &+= 1
        let generation = webCookiePresenceGeneration
        Task { @MainActor [weak self] in
            let presence = await Task.detached(priority: .userInitiated) {
                WebCookiePresence(
                    claude: ClaudeWebCookieStore.hasCookieHeader(),
                    openAI: OpenAIWebCookieStore.hasCookieHeader(),
                    gemini: GeminiWebCookieStore.hasCookieHeader(),
                    grok: GrokWebCookieStore.hasCookieHeader()
                )
            }.value
            guard let self, generation == self.webCookiePresenceGeneration else { return }
            self.publishIfChanged(presence.claude, to: \.hasClaudeWebCookies)
            self.publishIfChanged(presence.openAI, to: \.hasOpenAIWebCookies)
            self.publishIfChanged(presence.gemini, to: \.hasGeminiWebCookies)
            self.publishIfChanged(presence.grok, to: \.hasGrokWebCookies)
        }
    }

    /// Assigning a `@Published` property fires `objectWillChange` even when
    /// the value is the same, and every view observing this environment
    /// re-evaluates its body. The refresh paths re-derive these values on
    /// every pass, so publish only an actual change.
    private func publishIfChanged<Value: Equatable>(
        _ value: Value,
        to keyPath: ReferenceWritableKeyPath<AppEnvironment, Value>
    ) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    private struct WebCookiePresence: Sendable {
        let claude: Bool
        let openAI: Bool
        let gemini: Bool
        let grok: Bool
    }

    func showSettingsWindow() {
        showWorkbench(page: .settings)
    }

    func registerMenuBarHealth(
        watchdog: MenuBarBlockWatchdog,
        reregister: @escaping () -> Void
    ) {
        menuBarWatchdog = watchdog
        menuBarReregisterHandler = reregister
    }

    func repairMenuBarAllowList() async -> MenuBarAllowListRepair.Outcome {
        let outcome = await MenuBarAllowListRepair.apply()
        guard outcome.succeeded else { return outcome }
        // A clean allow-list can still leave this process holding the stale
        // NSStatusItem that the script tells shell users to recreate by
        // relaunching. The in-app path can do that narrower re-registration
        // for both successful outcomes without stopping MCP or the app.
        menuBarReregisterHandler?()
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(500))
            menuBarWatchdog?.checkNow()
            if menuBarWatchdog?.report.state == .healthy { return outcome }
        }
        return MenuBarAllowListRepair.Outcome(
            status: .failed,
            message: outcome.changed
                ? "The allow-list was repaired, but the status item has not become visible yet."
                : "The allow-list is clean, but the status item is still not visible."
        )
    }

    func showWorkbench(page: WorkbenchPage? = nil) {
        workbenchWindowController.show(environment: self, page: page)
    }

    func showSettings(_ destination: SettingsDestination) {
        workbenchWindowController.show(environment: self, page: .settings, settingsDestination: destination)
    }

    /// Open the first-run setup assistant, on `step` if one is named. Resets
    /// nothing: from Settings it is a guided tour of controls that also
    /// live there.
    func showOnboarding(step: OnboardingStep? = nil) {
        onboardingWindowController.show(environment: self, step: step)
    }

    /// Finishing and skipping both record completion; only finishing goes on
    /// to open the popover, because a user who skipped asked to be left alone.
    func finishOnboarding(openPopover: Bool) {
        settingsStore.settings.hasCompletedOnboarding = true
        onboardingWindowController.close()
        guard !DemoMode.isEnabled else { return }
        refreshAll()
        if openPopover {
            presentPopoverHandler?()
        }
    }

    /// Built on the first Workbench open and kept for the process lifetime, so
    /// reopening the window lands on the state the user left rather than on a
    /// fresh set of queries.
    var workbenchServices: WorkbenchServices {
        if let workbenchServicesStorage { return workbenchServicesStorage }
        let services = WorkbenchServices(
            usageLedger: usageLedger,
            costService: costService,
            settingsStore: settingsStore,
            skillsService: skillsService,
            sessionIndex: { [unowned self] in self.sessionIndex },
            insights: sessionInsights,
            deviceSync: deviceSync
        )
        workbenchServicesStorage = services
        return services
    }

    /// Wind down the Workbench's background work when its window closes.
    /// Reaches only the page models that were actually built — a session that
    /// never opened Usage Stats must not construct it on the way out.
    func stopWorkbenchBackgroundWork() {
        workbenchServicesStorage?.stopBackgroundWork()
    }

    /// The app's single session-index connection. The first consumer
    /// opens it on demand if it arrives before delayed launch discovery.
    var sessionIndex: SharedSessionIndex {
        if let sessionIndexStorage { return sessionIndexStorage }
        prepareSessionIndexIfNeeded()
        let index = SharedSessionIndex(
            settingsStore: settingsStore,
            store: sessionIndexOpener.open(),
            startupPreparation: sessionIndexPreparation
        )
        sessionIndexStorage = index
        return index
    }

    private func prepareSessionIndexIfNeeded() {
        guard !DemoMode.isEnabled, sessionIndexPreparation == nil else { return }
        // Drop stale parser cursors before any pass reads them.
        sessionIndexPreparation = Task.detached(priority: .utility) {
            await SessionIndexReparse.runIfNeededBehindGate()
        }
    }

    func startSessionIndexMaintenance() {
        guard !DemoMode.isEnabled, sessionIndexMaintenance == nil else { return }
        prepareSessionIndexIfNeeded()
        let opener = sessionIndexOpener
        let preparation = sessionIndexPreparation
        sessionIndexMaintenance = Task(priority: .utility) { [weak self] in
            // Let launch and the first popover settle before opening the index.
            let clock = SuspendingClock()
            let maintenanceDeadline = clock.now.advanced(by: .seconds(60))
            do { try await clock.sleep(for: .seconds(5)) }
            catch { return }
            let outcome = await preparation?.value
            guard !Task.isCancelled else { return }
            _ = await Task.detached(priority: .utility) { opener.open() }.value
            guard !Task.isCancelled else { return }
            self?.sessionIndex.refreshes?.enableAppDiscovery()
            if let outcome, outcome.cursorsDropped > 0 {
                await self?.sessionIndex.refreshes?.refreshAfterPreparation()
            }

            do { try await clock.sleep(until: maintenanceDeadline) }
            catch { return }
            // Bring an existing index's Claude titles in line with the
            // desktop app once per launch, even if a background pass has
            // not run yet. Use the same off-main utility slot as compaction.
            _ = await Task.detached(priority: .utility) {
                await ClaudeTitleSync.runAtLaunch()
            }.value
            guard !Task.isCancelled else { return }
            _ = await SessionIndexCompactor.standard.compactIfDue()
        }
    }

    func stopSessionIndexMaintenance() {
        sessionIndexMaintenance?.cancel()
        sessionIndexPreparation?.cancel()
        sessionIndexStorage?.refreshes?.stop()
    }

    /// Front an already-open Workbench without creating one. Used by the Dock
    /// reopen path, which must not resurrect a window the user just closed.
    @discardableResult
    func frontWorkbenchIfOpen() -> Bool {
        workbenchWindowController.frontExistingWindow()
    }

    /// Front an open or minimised setup assistant without creating one; the
    /// Dock reopen path's first stop, since on a first launch it is the only
    /// window there is.
    @discardableResult
    func frontOnboardingIfOpen() -> Bool {
        onboardingWindowController.frontExistingWindow()
    }

    func openClaudeWebLogin() {
        claudeWebLoginController.open { [weak self] in
            self?.publishIfChanged(ClaudeWebCookieStore.hasCookieHeader(), to: \.hasClaudeWebCookies)
            self?.reloadProviderCredentialsAndRefresh()
        }
    }

    func openOpenAIWebLogin() {
        openAIWebLoginController.open { [weak self] in
            self?.publishIfChanged(OpenAIWebCookieStore.hasCookieHeader(), to: \.hasOpenAIWebCookies)
            self?.reloadProviderCredentialsAndRefresh()
        }
    }

    /// Open the in-app WebView login flow for a misc provider whose
    /// cookies can't be auto-imported from the user's main browser
    /// (typically because of Chrome v11/app-bound cookie encryption,
    /// which SweetCookieKit doesn't read). After save, kicks a one-shot
    /// quota refresh so the misc card flips out of "Set up" state.
    func openMiscWebLogin(for tool: ToolType) {
        openMiscWebLogin(for: tool, instanceID: tool.rawValue)
    }

    func openMiscWebLogin(for tool: ToolType, instanceID: String) {
        guard let account = accountStore.account(forMiscProviderInstanceID: instanceID) else { return }
        miscWebLoginRegistry.openLogin(for: tool, instanceID: instanceID) { [weak self] in
            guard let self else { return }
            Task { _ = await self.quotaService.refresh(account) }
        }
    }

    func importOpenAIBrowserCookies() {
        importOpenAIBrowserCookiesAndRefreshIfNeeded(
            allowKeychainPrompt: true,
            userInitiated: true
        )
    }

    func importClaudeBrowserCookies() {
        importClaudeBrowserCookiesAndRefreshIfNeeded(
            allowKeychainPrompt: true,
            userInitiated: true
        )
    }

    func importGeminiBrowserCookies() {
        importGeminiBrowserCookiesAndRefreshIfNeeded(
            allowKeychainPrompt: true,
            userInitiated: true
        )
    }

    func importGrokBrowserCookies() {
        importGrokBrowserCookiesAndRefreshIfNeeded(
            allowKeychainPrompt: true,
            userInitiated: true
        )
    }

    private func importGrokBrowserCookiesAndRefreshIfNeeded(
        allowKeychainPrompt: Bool = false,
        userInitiated: Bool = false
    ) {
        if !allowKeychainPrompt, GrokWebCookieStore.hasCookieHeader() {
            return
        }
        guard !browserGrokCookieImportInFlight else { return }
        browserGrokCookieImportInFlight = true
        if userInitiated {
            isImportingGrokBrowserCookies = true
            grokBrowserCookieImportStatus = .importing
        }

        let report = userInitiated ? BrowserCookieImportReport() : nil
        let importTask = Task.detached(priority: userInitiated ? .userInitiated : .utility) { () -> GrokBrowserCookieImporter.Result? in
            do {
                return try GrokBrowserCookieImporter.importAndStoreFromBrowsers(
                    allowKeychainPrompt: allowKeychainPrompt,
                    report: report
                )
            } catch {
                // Reads report their own failures; only the save throws.
                report?.record(.saveFailed)
                return nil
            }
        }
        Task { @MainActor [weak self] in
            let result = await importTask.value
            guard let self else { return }
            self.browserGrokCookieImportInFlight = false
            if userInitiated {
                self.isImportingGrokBrowserCookies = false
            }
            self.publishIfChanged(GrokWebCookieStore.hasCookieHeader(), to: \.hasGrokWebCookies)
            self.recheckPrimaryRouteHealth(provider: .grok)
            guard let result else {
                if let report {
                    self.grokBrowserCookieImportStatus = .failure(site: "grok.com", report: report)
                }
                return
            }
            if userInitiated {
                self.grokBrowserCookieImportStatus = .imported(site: "grok.com", sourceLabel: result.sourceLabel)
            }
            self.reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
        }
    }

    private func importGeminiBrowserCookiesAndRefreshIfNeeded(
        allowKeychainPrompt: Bool = false,
        userInitiated: Bool = false
    ) {
        if !allowKeychainPrompt, GeminiWebCookieStore.hasCookieHeader() {
            return
        }
        guard !browserGeminiCookieImportInFlight else { return }
        browserGeminiCookieImportInFlight = true
        if userInitiated {
            isImportingGeminiBrowserCookies = true
            geminiBrowserCookieImportStatus = .importing
        }

        let report = userInitiated ? BrowserCookieImportReport() : nil
        let importTask = Task.detached(priority: userInitiated ? .userInitiated : .utility) { () -> GeminiBrowserCookieImporter.Result? in
            do {
                return try await GeminiBrowserCookieImporter.importValidatedAndStoreFromBrowsers(
                    allowKeychainPrompt: allowKeychainPrompt,
                    report: report
                )
            } catch {
                // Reads report their own failures; only the save throws.
                report?.record(.saveFailed)
                return nil
            }
        }
        Task { @MainActor [weak self] in
            let result = await importTask.value
            guard let self else { return }
            self.browserGeminiCookieImportInFlight = false
            if userInitiated {
                self.isImportingGeminiBrowserCookies = false
            }
            self.publishIfChanged(GeminiWebCookieStore.hasCookieHeader(), to: \.hasGeminiWebCookies)
            self.recheckPrimaryRouteHealth(provider: .gemini)
            guard let result else {
                if let report {
                    self.geminiBrowserCookieImportStatus = .failure(site: "gemini.google.com", report: report)
                }
                return
            }
            if userInitiated {
                if let error = result.validationError {
                    self.geminiBrowserCookieImportStatus = .importedUnverified(
                        site: "gemini.google.com",
                        sourceLabel: result.sourceLabel,
                        reason: error
                    )
                } else {
                    self.geminiBrowserCookieImportStatus = .imported(site: "gemini.google.com", sourceLabel: result.sourceLabel)
                }
            }
            self.reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
        }
    }

    private func importPersistentClaudeCookiesAndRefreshIfNeeded() {
        guard !persistentClaudeCookieImportInFlight else { return }
        persistentClaudeCookieImportInFlight = true
        let hadCookies = hasClaudeWebCookies
        ClaudeWebLoginController.importPersistentClaudeCookiesIfAvailable { [weak self] didImport in
            guard let self else { return }
            self.persistentClaudeCookieImportInFlight = false
            self.publishIfChanged(ClaudeWebCookieStore.hasCookieHeader(), to: \.hasClaudeWebCookies)
            self.recheckPrimaryRouteHealth(provider: .claude)
            guard didImport, !hadCookies else { return }
            self.lastRoutineBudgetAttemptByAccount.removeAll()
            self.reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
        }
    }

    private func importClaudeBrowserCookiesAndRefreshIfNeeded(
        allowKeychainPrompt: Bool = false,
        userInitiated: Bool = false
    ) {
        if !allowKeychainPrompt, ClaudeWebCookieStore.hasCookieHeader() {
            return
        }
        guard !browserClaudeCookieImportInFlight else { return }
        browserClaudeCookieImportInFlight = true
        if userInitiated {
            isImportingClaudeBrowserCookies = true
            claudeBrowserCookieImportStatus = .importing
        }

        let report = userInitiated ? BrowserCookieImportReport() : nil
        let importTask = Task.detached(priority: userInitiated ? .userInitiated : .utility) { () -> ClaudeBrowserCookieImporter.Result? in
            do {
                return try ClaudeBrowserCookieImporter.importAndStoreFromBrowsers(
                    allowKeychainPrompt: allowKeychainPrompt,
                    report: report
                )
            } catch {
                // Reads report their own failures; only the save throws.
                report?.record(.saveFailed)
                return nil
            }
        }
        Task { @MainActor [weak self] in
            let result = await importTask.value
            guard let self else { return }
            self.browserClaudeCookieImportInFlight = false
            if userInitiated {
                self.isImportingClaudeBrowserCookies = false
            }
            self.publishIfChanged(ClaudeWebCookieStore.hasCookieHeader(), to: \.hasClaudeWebCookies)
            self.recheckPrimaryRouteHealth(provider: .claude)
            guard let result else {
                if let report {
                    self.claudeBrowserCookieImportStatus = .failure(site: "claude.ai", report: report)
                }
                return
            }
            if userInitiated {
                self.claudeBrowserCookieImportStatus = .imported(site: "claude.ai", sourceLabel: result.sourceLabel)
            }
            self.lastRoutineBudgetAttemptByAccount.removeAll()
            self.reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
        }
    }

    private func importPersistentOpenAICookiesAndRefreshIfNeeded() {
        guard !persistentOpenAICookieImportInFlight else { return }
        persistentOpenAICookieImportInFlight = true
        let hadCookies = hasOpenAIWebCookies
        OpenAIWebLoginController.importPersistentOpenAICookiesIfAvailable { [weak self] didImport in
            guard let self else { return }
            self.persistentOpenAICookieImportInFlight = false
            self.publishIfChanged(OpenAIWebCookieStore.hasCookieHeader(), to: \.hasOpenAIWebCookies)
            self.recheckPrimaryRouteHealth(provider: .codex)
            guard didImport, !hadCookies else { return }
            self.reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
        }
    }

    private func importOpenAIBrowserCookiesAndRefreshIfNeeded(
        allowKeychainPrompt: Bool = false,
        userInitiated: Bool = false
    ) {
        if !allowKeychainPrompt, OpenAIWebCookieStore.hasCookieHeader() {
            return
        }
        guard !browserOpenAICookieImportInFlight else { return }
        browserOpenAICookieImportInFlight = true
        if userInitiated {
            isImportingOpenAIBrowserCookies = true
            openAIBrowserCookieImportStatus = .importing
        }

        let report = userInitiated ? BrowserCookieImportReport() : nil
        let importTask = Task.detached(priority: userInitiated ? .userInitiated : .utility) { () -> OpenAIBrowserCookieImporter.Result? in
            do {
                return try OpenAIBrowserCookieImporter.importAndStoreFromBrowsers(
                    allowKeychainPrompt: allowKeychainPrompt,
                    report: report
                )
            } catch {
                // Reads report their own failures; only the save throws.
                report?.record(.saveFailed)
                return nil
            }
        }
        Task { @MainActor [weak self] in
            let result = await importTask.value
            guard let self else { return }
            self.browserOpenAICookieImportInFlight = false
            if userInitiated {
                self.isImportingOpenAIBrowserCookies = false
            }
            self.publishIfChanged(OpenAIWebCookieStore.hasCookieHeader(), to: \.hasOpenAIWebCookies)
            self.recheckPrimaryRouteHealth(provider: .codex)
            guard let result else {
                if let report {
                    self.openAIBrowserCookieImportStatus = .failure(site: "chatgpt.com", report: report)
                }
                return
            }
            if userInitiated {
                self.openAIBrowserCookieImportStatus = .imported(site: "chatgpt.com", sourceLabel: result.sourceLabel)
            }
            self.reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
        }
    }

    @discardableResult
    func deleteClaudeWebCookies() -> Bool {
        do {
            ClaudeWebLoginController.clearPersistentClaudeWebsiteData()
            try ClaudeWebCookieStore.deleteCookieHeader()
            claudeBrowserCookieImportStatus = nil
            publishIfChanged(false, to: \.hasClaudeWebCookies)
            recheckPrimaryRouteHealth(provider: .claude)
            for account in accountStore.accounts(for: .claude) {
                quotaService.clear(accountId: account.id)
            }
            reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
            return true
        } catch {
            SafeLog.warn("Deleting Claude web cookies failed: \(SafeLog.sanitize(error.localizedDescription))")
            publishIfChanged(ClaudeWebCookieStore.hasCookieHeader(), to: \.hasClaudeWebCookies)
            return false
        }
    }

    @discardableResult
    func deleteOpenAIWebCookies() -> Bool {
        do {
            OpenAIWebLoginController.clearPersistentOpenAIWebsiteData()
            try OpenAIWebCookieStore.deleteCookieHeader()
            openAIBrowserCookieImportStatus = nil
            publishIfChanged(false, to: \.hasOpenAIWebCookies)
            recheckPrimaryRouteHealth(provider: .codex)
            for account in accountStore.accounts(for: .codex) {
                quotaService.clear(accountId: account.id)
            }
            reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
            return true
        } catch {
            SafeLog.warn("Deleting OpenAI web cookies failed: \(SafeLog.sanitize(error.localizedDescription))")
            publishIfChanged(OpenAIWebCookieStore.hasCookieHeader(), to: \.hasOpenAIWebCookies)
            return false
        }
    }

    @discardableResult
    func deleteGeminiWebCookies() -> Bool {
        do {
            try GeminiWebCookieStore.deleteCookieHeader()
            geminiBrowserCookieImportStatus = nil
            publishIfChanged(false, to: \.hasGeminiWebCookies)
            recheckPrimaryRouteHealth(provider: .gemini)
            for account in accountStore.accounts(for: .gemini) {
                quotaService.clear(accountId: account.id)
            }
            reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
            return true
        } catch {
            SafeLog.warn("Deleting Gemini web cookies failed: \(SafeLog.sanitize(error.localizedDescription))")
            publishIfChanged(GeminiWebCookieStore.hasCookieHeader(), to: \.hasGeminiWebCookies)
            return false
        }
    }

    @discardableResult
    func deleteGrokWebCookies() -> Bool {
        do {
            try GrokWebCookieStore.deleteCookieHeader()
            grokBrowserCookieImportStatus = nil
            publishIfChanged(false, to: \.hasGrokWebCookies)
            recheckPrimaryRouteHealth(provider: .grok)
            for account in accountStore.accounts(for: .grok) {
                quotaService.clear(accountId: account.id)
            }
            reloadAccounts { [weak self] in
                self?.scheduler.triggerRefresh()
            }
            return true
        } catch {
            SafeLog.warn("Deleting Grok web cookies failed: \(SafeLog.sanitize(error.localizedDescription))")
            publishIfChanged(GrokWebCookieStore.hasCookieHeader(), to: \.hasGrokWebCookies)
            return false
        }
    }

    /// Fallback Claude run-budget probe spins up a hidden WKWebView to scrape
    /// `claude.ai/v1/code/routines/run-budget`. Loading a real browser engine
    /// is expensive (~50–200 ms CPU plus memory) and the probe usually fails
    /// in a predictable way (no cookies, or the endpoint is gated). After a
    /// failure we hold off for an hour so we don't re-spin the WebView on
    /// every 10-minute quota refresh; on success the bucket gets a "used /
    /// limit" `shortLabel` containing "/", so this scheduler short-circuits
    /// at the next refresh anyway.
    private static let routineBudgetFailureCooldown: TimeInterval = 3600

    /// How long the probe waits when the popover is on screen.
    ///
    /// Every Claude refresh reaches this, and opening the popover triggers a
    /// refresh — so the WebView used to boot in the same run-loop turns the
    /// popover was laying itself out in, on the main actor, next to the
    /// rendering. Waiting lets the refresh settle first. Deliberately a delay
    /// rather than "skip while visible": the routines bucket only gets its
    /// "used / limit" label from this probe, and a user who leaves the popover
    /// open would otherwise never see it.
    private static let routineBudgetVisiblePopoverDelay: TimeInterval = 2

    /// Set by `StatusItemController` when the popover is shown or dismissed.
    /// Deliberately not `@Published`: nothing renders from it, and publishing it
    /// would invalidate every view observing this object at the exact moment the
    /// popover is trying to appear.
    private(set) var isPopoverVisible = false

    func setPopoverVisible(_ isVisible: Bool) {
        isPopoverVisible = isVisible
    }

    private func updateQuotaSubjectPersistence(_ enabled: Bool) {
        guard quotaSubjectPersistence.value != enabled else { return }
        quotaSubjectPersistence.value = enabled
        quotaService.quotaSubjectPersistenceChanged(
            enabled: enabled,
            accountIDs: accountStore.accounts.filter { ($0.accountId ?? "").isEmpty && $0.tool != .gemini }.map(\.id)
        )
    }

    private func scheduleClaudeRoutineBudgetPatchIfNeeded(for quota: AccountQuota) {
        guard quota.tool == .claude, !settingsStore.mockEnabled else { return }
        guard let routine = quota.bucket(id: "daily_routines") else { return }
        guard !routine.shortLabel.contains("/") else { return }
        guard !routineBudgetInFlightAccountIds.contains(quota.accountId) else { return }
        // No cookies → the WebView would just load the login page and the
        // parser would never see a budget JSON. Spinning it up costs CPU
        // for no chance of success.
        guard !ClaudeWebCookieStore.candidateCookieHeaders().isEmpty else { return }
        let now = Date()
        if let last = lastRoutineBudgetAttemptByAccount[quota.accountId],
           now.timeIntervalSince(last) < Self.routineBudgetFailureCooldown {
            return
        }
        routineBudgetInFlightAccountIds.insert(quota.accountId)
        lastRoutineBudgetAttemptByAccount[quota.accountId] = now

        let deferBy = isPopoverVisible ? Self.routineBudgetVisiblePopoverDelay : 0
        let readingID = quota.readingID
        Task { @MainActor [weak self, accountId = quota.accountId] in
            guard let self else { return }
            defer { self.routineBudgetInFlightAccountIds.remove(accountId) }
            if deferBy > 0 {
                try? await Task.sleep(for: .seconds(deferBy))
            }
            guard await ExitRegionGuard.shared.evaluate(.tool(.claude)).allowsRequest else {
                // Nothing was asked, so the hour-long cooldown does not apply.
                self.lastRoutineBudgetAttemptByAccount.removeValue(forKey: accountId)
                return
            }
            guard self.quotaService.readingID(for: accountId) == readingID,
                  let result = await ClaudeRoutineBudgetWebViewFetcher.fetch(),
                  self.quotaService.replaceBucket(self.routinesBucket(from: result), for: accountId,
                                                  readingID: readingID) else { return }
            // Success: clear the cooldown so a future cookie rotation can
            // reach the WebView immediately if the bucket regresses.
            self.lastRoutineBudgetAttemptByAccount.removeValue(forKey: accountId)
        }
    }

    private func routinesBucket(from result: ClaudeRoutinesFetcher.Result) -> QuotaBucket {
        QuotaBucket(
            id: "daily_routines",
            title: "Today · \(result.used) / \(result.limit)",
            shortLabel: "\(result.used)/\(result.limit)",
            usedPercent: result.usedPercent,
            resetAt: nextRoutineResetDate(),
            rawWindowSeconds: 86_400,
            groupTitle: "Daily Routines"
        )
    }

    private func nextRoutineResetDate(now: Date = Date()) -> Date? {
        Calendar.current.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime
        )
    }
}


/// The two top-level settings keys the E-ink sync engine reads, lifted into
/// one value so the Combine chain that watches them is a plain
/// `removeDuplicates()` rather than a tuple comparison the type checker has to
/// work out from scratch.
private struct EInkConfiguration: Equatable {
    let sync: EInkSyncSettings
    let layouts: [String: EInkCanvasLayout]

    init(settings: AppSettings) {
        self.sync = settings.einkSync
        self.layouts = settings.einkCanvasLayouts
    }
}

// MARK: - Quota alerts and window-size estimates

/// One cached ledger answer for a window estimate. Valid while the window
/// start, the reading it is cut off at and the ledger revision it was read
/// at all hold.
struct CapacityUsageEntry: Equatable {
    let windowStart: Date
    let cutoff: Date
    let revision: UInt64
    var sources: QuotaCapacitySources? = nil
    let usage: QuotaWindowLedgerUsage?
}

extension AppEnvironment {
    /// Queue an alert pass over every account's current numbers. In-memory
    /// work plus, only when the record changed, one small file write on the
    /// store's actor; no timer, no request.
    func scheduleQuotaAlertEvaluation() {
        guard QuotaAlertNotifier.isAvailable, !settingsStore.mockEnabled else { return }
        quotaAlerts.scheduleEvaluation { [weak self] in
            self?.quotaAlertInput()
        }
    }

    private func quotaAlertInput() -> QuotaAlertNotifier.Input? {
        let settings = settingsStore.settings
        guard !settingsStore.mockEnabled else { return nil }
        // No alert of Cursor's own for the pool Grok's account reports.
        let accounts = XSubscriptionPolicy.presentedAccounts(accountStore.accounts, grok: grokQuotaForXSubscription)
        let countsByTool = Dictionary(grouping: accounts, by: \.tool).mapValues(\.count)
        let snapshots: [QuotaAlertSnapshot] = accounts.compactMap { account in
            // A source that is switched off says nothing, here either.
            guard settingsStore.displayVisibility.showsCompany(of: account.tool),
                  let quota = quotaService.localCachedQuota(for: account.id).map(settingsStore.displayVisibility.project)
            else { return nil }
            let label: String? = (countsByTool[account.tool] ?? 0) > 1
                ? account.email.map(EmailMasker.mask)
                : nil
            return QuotaAlertSnapshot(
                accountId: account.id,
                tool: account.tool,
                accountLabel: label,
                buckets: quota.buckets,
                redemptionStarts: quotaService.redemptionStarts(quota),
                resetCredits: quota.resetCredits,
                balanceUSD: quota.providerExtras?.creditsRemainingUSD ?? quota.ollamaCredits?.balanceUSD,
                queriedAt: quota.queriedAt,
                isRetainedAfterFailure: quotaService.lastErrorByAccount[account.id] != nil
            )
        }
        // A reading older than two refresh intervals (at least 15 minutes) is
        // not news: the launch-time cache and a long sleep both fall here.
        let maxAge = TimeInterval(max(900, settings.refreshIntervalSeconds * 2))
        return QuotaAlertNotifier.Input(
            snapshots: snapshots,
            settings: settings.quotaAlerts,
            maxReadingAge: maxAge,
            hidesSpendFigures: settings.costData.privacyModeEnabled
        )
    }

    /// Recompute window estimates for every attributed bucket, off the main
    /// actor. A ledger query runs only for a bucket whose window start or the
    /// ledger revision moved since its cached answer; everything else is a
    /// division. Calls during a pass coalesce into one more pass.
    func scheduleCapacityEstimates() {
        guard capacityTask == nil else {
            capacityPending = true
            return
        }
        capacityTask = Task { @MainActor [weak self] in
            repeat {
                guard let self else { return }
                self.capacityPending = false
                await self.recomputeCapacityEstimates()
            } while self?.capacityPending == true
            self?.capacityTask = nil
        }
    }

    private func recomputeCapacityEstimates() async {
        let privacy = settingsStore.settings.costData.privacyModeEnabled
        if !privacy, costService.isRefreshing { return }
        let ledger = usageLedger
        let revision = await ledger?.quotaCapacityRevision() ?? 0
        let selection = deviceSync.presentation.quota
        let evidenceRevision = quotaService.capacityEvidenceRevision
        let accounts = accountStore.accounts
        let history = Dictionary(grouping: quotaService.observationsByAccountBucket.values.flatMap { $0 }, by: \.tool)
        var readyTools: [ToolType: Bool] = [:]
        var next: [SubscriptionHistoryKey: QuotaCapacityEstimate] = [:]
        var cache: [SubscriptionHistoryKey: CapacityUsageEntry] = [:]
        var nextProducts: [QuotaProductUsageKey: QuotaProductLocalUsage] = [:]
        var productCache: [QuotaProductUsageKey: CapacityUsageEntry] = [:]
        let quotas = accountStore.accounts.compactMap { quotaService.localCachedQuota(for: $0.id) }
        for quota in quotas {
            guard privacy || quotaService.capacityEvidenceIsSettled(for: quota) else { continue }
            for bucket in quota.buckets {
                // The ledger has no account dimension: with a second account
                // of the same provider in use during this window, its usage
                // would be counted against both.
                let shared = QuotaCapacityEstimator.windowStart(for: bucket).flatMap { start in
                    bucket.resetAt.map { end in
                        QuotaCapacityEstimator.hasOverlappingAccount(
                            accountId: quota.accountId, tool: quota.tool,
                            windowStart: start, windowEnd: end, accounts: quotas,
                            observations: history[quota.tool] ?? []
                        )
                    }
                } ?? false
                let products = QuotaProductHarnessTable.matches(tool: quota.tool, bucket: bucket)
                if !products.isEmpty {
                    await recomputeProductUsage(
                        quota: quota, bucket: bucket, products: products, shared: shared,
                        privacy: privacy, revision: revision, into: &nextProducts, cache: &productCache
                    )
                }
                guard QuotaCapacityAttributionTable.attribution(tool: quota.tool, bucketId: bucket.id) != nil
                else { continue }
                let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
                switch QuotaCapacityEstimator.preflight(
                    tool: quota.tool, bucket: bucket, privacyMode: privacy, sharedWithOtherAccount: shared
                ) {
                case .settled(let estimate):
                    next[key] = estimate
                case let .query(attribution, windowStart):
                    // A refill inside the window (a credit, an early reset)
                    // moves where counting starts, from what is already
                    // recorded: the bucket's reads, its cycles, the account's
                    // credit events.
                    let counting = quotaService.capacityCountingStart(for: quota, bucket: bucket, windowStart: windowStart)
                    guard case .from(let countFrom, _) = counting else {
                        next[key] = QuotaCapacityEstimator.estimate(
                            tool: quota.tool, bucket: bucket, usage: nil, privacyMode: privacy,
                            sharedWithOtherAccount: shared, countingStart: counting
                        )
                        continue
                    }
                    // Numerator and denominator describe the same moment: the
                    // ledger is read only up to the reading the share is from.
                    let cutoff = QuotaCapacityEstimator.usageQueryEnd(
                        bucket: bucket, readingAt: quota.queriedAt, countingFrom: countFrom
                    )
                    let ready: Bool
                    if let previous = readyTools[attribution.ledgerTool] {
                        ready = previous
                    } else {
                        if DemoMode.isEnabled {
                            ready = true
                        } else {
                            ready = (try? await ledger?.quotaCapacityReady(for: attribution.ledgerTool)) == true
                        }
                        readyTools[attribution.ledgerTool] = ready
                    }
                    guard ready else {
                        next[key] = .unreliable(.ledgerUnavailable, usedPercent: bucket.usedPercent, windowStart: windowStart)
                        continue
                    }
                    let sources = selection.capacitySources(for: quota)
                    var entry = capacityUsageCache[key]
                    if let ledger, await !ledger.quotaCapacityScanIsComplete(for: attribution.ledgerTool) {
                        if let cached = entry, cached.windowStart == countFrom, cached.sources == sources,
                           capacityAccounts == accounts, let previous = currentCapacityEstimate(for: key, bucket: bucket) {
                            cache[key] = cached
                            next[key] = previous
                        }
                        continue
                    }
                    let canReuse = entry.map { cached in
                        cached.windowStart == countFrom && cached.revision == revision && cached.sources == sources
                            && (cutoff == cached.cutoff || (sources == nil && cutoff >= cached.cutoff
                                && cutoff <= (cached.usage?.nextEventAt ?? .distantPast)))
                    } ?? false
                    if !canReuse {
                        let usage = try? await ledger?.quotaWindowUsage(
                            tool: attribution.ledgerTool,
                            harnesses: attribution.harnesses,
                            modelSubstrings: attribution.modelSubstrings,
                            from: countFrom,
                            to: cutoff,
                            capacitySources: sources, windowStart: windowStart
                        )
                        entry = CapacityUsageEntry(windowStart: countFrom, cutoff: cutoff, revision: revision,
                                                   sources: sources, usage: usage)
                    }
                    cache[key] = entry
                    var estimate = QuotaCapacityEstimator.estimate(
                        tool: quota.tool, bucket: bucket, usage: entry?.usage, privacyMode: privacy,
                        sharedWithOtherAccount: shared, countingStart: counting
                    )
                    estimate.readingAt = quota.queriedAt
                    next[key] = estimate
                }
            }
        }
        if (await ledger?.quotaCapacityRevision() ?? 0) != revision
            || evidenceRevision != quotaService.capacityEvidenceRevision
            || accounts != accountStore.accounts
            || selection != deviceSync.presentation.quota
            || privacy != settingsStore.settings.costData.privacyModeEnabled {
            capacityPending = true
            return
        }
        capacityUsageCache = cache
        productUsageCache = productCache
        for quota in quotas {
            for bucket in quota.buckets {
                let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
                if next[key]?.readingAt == nil { next[key]?.readingAt = quota.queriedAt }
            }
        }
        capacityAccounts = accounts
        if next != capacityEstimates { capacityEstimates = next }
        if nextProducts != productLocalUsage { productLocalUsage = nextProducts }
    }

    func currentCapacityEstimate(for key: SubscriptionHistoryKey, bucket: QuotaBucket,
                                 readingAt: Date? = nil) -> QuotaCapacityEstimate? {
        guard !settingsStore.settings.costData.privacyModeEnabled,
              capacityAccounts == accountStore.accounts,
              let value = capacityEstimates[key], value.matchesWindow(bucket)
        else { return nil }
        if let readingAt {
            guard value.matchesReading(bucket, at: readingAt) else { return nil }
        }
        if let cached = capacityUsageCache[key] {
            guard let reset = bucket.resetAt, reset > Date(),
                  let quota = quotaService.localCachedQuota(for: key.accountId),
                  value.matchesReading(bucket, at: quota.queriedAt),
                  deviceSync.presentation.quota.capacitySources(for: quota) == cached.sources
            else { return nil }
        }
        return value
    }

    /// One bucket's per-product local figures: the window is counted exactly
    /// as the estimate counts it (refills, other accounts, privacy), and the
    /// ledger is asked once per product harness, re-asked only when the
    /// counting start, the reading or the ledger moved.
    private func recomputeProductUsage(
        quota: AccountQuota,
        bucket: QuotaBucket,
        products: [(product: String, harness: Harness)],
        shared: Bool,
        privacy: Bool,
        revision: UInt64,
        into next: inout [QuotaProductUsageKey: QuotaProductLocalUsage],
        cache: inout [QuotaProductUsageKey: CapacityUsageEntry]
    ) async {
        guard !privacy, !shared, let ledger = usageLedger,
              let windowStart = QuotaCapacityEstimator.windowStart(for: bucket)
        else { return }
        if !DemoMode.isEnabled {
            let ready = try? await ledger.quotaCapacityReady(for: quota.tool)
            guard ready == true, await ledger.quotaCapacityScanIsComplete(for: quota.tool) else { return }
        }
        let counting = quotaService.capacityCountingStart(for: quota, bucket: bucket, windowStart: windowStart)
        guard let from = QuotaProductLocalUsage.countingFrom(
            bucket: bucket, privacyMode: privacy, sharedWithOtherAccount: shared, countingStart: counting
        ) else { return }
        let cutoff = QuotaCapacityEstimator.usageQueryEnd(bucket: bucket, readingAt: quota.queriedAt, countingFrom: from)
        for (product, harness) in products {
            let key = QuotaProductUsageKey(accountId: quota.accountId, bucketId: bucket.id, product: product)
            var entry = productUsageCache[key]
            if entry?.windowStart != from || entry?.cutoff != cutoff || entry?.revision != revision {
                let usage = try? await ledger.quotaWindowUsage(
                    tool: harness.ledgerTool,
                    harnesses: [harness],
                    modelSubstrings: nil,
                    from: from,
                    to: cutoff
                )
                entry = CapacityUsageEntry(windowStart: from, cutoff: cutoff, revision: revision, usage: usage)
            }
            cache[key] = entry
            if let local = QuotaProductLocalUsage.make(usage: entry?.usage, countingFrom: from) {
                next[key] = local
            }
        }
    }
}
