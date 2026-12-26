import Foundation

public struct AppSettings: Codable, Equatable, Sendable {
    public var displayMode: DisplayMode
    public var overviewQuotaGranularity: OverviewQuotaGranularity
    public var refreshIntervalSeconds: Int
    public var refreshOnPopoverOpen: Bool
    public var popoverOpenRefreshCooldownSeconds: Int
    public var launchAtLogin: Bool
    /// Set once the first-run setup assistant has been finished or skipped.
    /// Absent from a settings file written before the assistant existed;
    /// `OnboardingGate` tells a fresh install apart from an upgrade so an
    /// existing user is never walked through setup they already did.
    public var hasCompletedOnboarding: Bool
    public var updateChannel: UpdateChannel
    public var menuBarTextEnabled: Bool
    /// Set by "Don't check again" on the alert that reports macOS blocking our
    /// status item. Lives here rather than in `UserDefaults` so it is covered
    /// by the `~/.vibebar/` persistence rule and a reset of that directory.
    public var menuBarBlockAlertSuppressed: Bool
    /// Opt-in: after the watchdog's three-probe confirmation, run the same
    /// narrow allow-list repair exposed in Menu Bar Health.
    public var menuBarAutoRepairEnabled: Bool
    public var mockEnabled: Bool
    public var codexUsageMode: CodexUsageMode
    public var claudeUsageMode: ClaudeUsageMode
    public var chatGPTChat: ChatGPTChatSettings = .init()
    public var geminiUsageMode: GeminiUsageMode
    public var antigravityUsageMode: AntigravityUsageMode
    public var menuBarItems: [MenuBarItemSettings]
    public var miniWindow: MiniWindowSettings
    public var miniCanvasLayouts: [String: MiniCanvasLayout] = [:]
    /// E-ink display roster. Its own top-level key, so a client editing
    /// devices never rewrites `einkCanvasLayouts` (and vice versa).
    public var einkSync: EInkSyncSettings = .default
    /// Custom E-ink slide layouts, keyed by layout ID.
    public var einkCanvasLayouts: [String: EInkCanvasLayout] = [:]
    public var studioCardGroups: [String: [[String]]] = [:]
    /// One density profile controls the entire tabbed popover workspace.
    public var popoverDensity: PopoverDensity
    /// Optional user-visible plan badge overrides. Empty means "Auto".
    public var providerPlanLabels: [ToolType: String]
    public var subscriptionNameFormat: SubscriptionNameFormat
    /// The browsers cookie imports may read, as SweetCookieKit `Browser`
    /// raw values in preference order. `nil` — the default — is every
    /// installed browser. Mirrored into `BrowserCookieImportPreference`.
    public var cookieImportBrowsers: [String]?
    public var grokDesktopHookEnabled = false
    public var grokDesktopHookDrainPending = false
    /// L1 providers shown at all. Hiding one keeps its credentials, refresh
    /// schedule, and history intact; it removes the provider from every
    /// surface that draws it (`DisplayVisibility`).
    public var visibleCoreProviders: Set<ToolType>
    /// User-controlled order for the four core provider families. The same
    /// order drives Settings, the popover switcher, and Overview quota cards.
    /// Missing providers are appended so older settings files automatically
    /// pick up newly introduced core providers.
    public var coreProviderOrder: [ToolType]
    /// Per-misc-provider non-sensitive config (source mode, region,
    /// enterprise host, etc.). Sensitive credentials live in Keychain
    /// (`MiscCredentialStore` / `CookieHeaderCache`), never in this map. The
    /// lossy `init(from:)` strips any sensitive-looking keys on
    /// decode — see `MiscProviderSettings.sanitize`.
    public var miscProviders: [ToolType: MiscProviderSettings]
    /// Misc providers checked in Settings and therefore shown on the Misc
    /// tab. Credentials/config stay saved when a provider is hidden.
    public var visibleMiscProviders: Set<ToolType>
    /// User-controlled display order for misc providers. The same order is
    /// used by Settings and the Misc page; missing providers are appended so
    /// older settings files pick up new integrations automatically.
    public var miscProviderOrder: [ToolType]
    /// User-controlled misc provider instances. Multiple instances may share
    /// one `ToolType`, but each gets independent credentials, cookie slots,
    /// quota cache, and settings.
    public var miscProviderInstances: [MiscProviderInstance]
    public var costData: CostDataSettings

    /// How often the background multi-source pricing catalog checks upstream.
    public var pricingRefreshIntervalSeconds: Int

    /// User-authored rate cards. These are deliberately part of AppSettings so
    /// every visible Settings control round-trips through the normal store.
    public var modelPricingOverrides: [ModelPricingOverride]

    /// Stable `workspace:producer` identifiers for remote machines whose
    /// decrypted usage should join this Core's local cost snapshots.
    ///
    /// Empty by default on purpose: upgrading Vibe Bar must not silently add a
    /// second machine's history to totals the user already understands. The
    /// selection is local Core intent and never leaves this Mac.
    public var remoteCostIncludedMachineIDs: Set<String>

    /// Silently re-import a cookie-sourced misc provider's browser
    /// session when its stored jar has gone stale, instead of leaving
    /// the card on "Needs re-login" until the user clicks Import.
    ///
    /// Off by default, and deliberately so: an existing settings file
    /// must not start doing background Keychain work because it was
    /// opened by a newer build. When it is on, the re-import runs with
    /// `allowKeychainPrompt: false`, so the worst case is that it finds
    /// nothing — it can never surface a password prompt the user didn't
    /// ask for.
    public var miscCookieAutoImportEnabled: Bool

    /// Which signal colors the menu bar's percentages.
    ///
    /// `.forecast` is the product behavior, not an opt-in: a quota at 24%
    /// remaining that the forecast says will comfortably survive until reset is
    /// not a warning, and orange there trains the user to ignore the color.
    /// The setting exists so someone who wants the old raw-threshold reading
    /// can ask for it, which is why an absent key decodes to `.forecast` — the
    /// new behavior — rather than to the pre-forecast thresholds.
    public var menuBarColorBasis: MenuBarColorBasis

    /// How the Skills manager projects a skill from `~/.agents/skills` into an
    /// agent CLI's skills directory.
    ///
    /// `.auto` — symlink, falling back to a copy where linking fails — is the
    /// only value that keeps every app reading the same bytes, so it is both
    /// the default and what an absent key decodes to. The two explicit values
    /// exist for machines where one side of the pair is wrong: a tool that
    /// refuses to follow symlinks needs `.copy`, and a layout already built out
    /// of links stays honest with `.symlink`.
    ///
    /// The list of repositories the discovery browser reads is deliberately
    /// *not* here — that is state the skills UI edits, and it lives in
    /// `~/.vibebar/skills.json` next to the registry it describes.
    public var skillsSyncMethod: SkillSyncMethod

    /// Harnesses a new install, discovery pick, or adoption starts with
    /// selected, in the order the user switched them on.
    ///
    /// Empty by default: getting a skill onto the machine and switching it on
    /// for every agent CLI are two decisions, and only the user can say the
    /// second one should be automatic. Unknown raw values from a newer build
    /// are dropped on decode rather than costing the whole list, and so are
    /// retired harnesses (Hermes, OpenCode) that still decode but that no
    /// toggle row offers: a default the UI cannot untick would keep writing
    /// links into an app directory nobody manages any more.
    public var skillsDefaultApps: [SkillAppTarget] {
        didSet {
            let normalized = Self.normalizedSkillsDefaultApps(skillsDefaultApps)
            if normalized != skillsDefaultApps { skillsDefaultApps = normalized }
        }
    }
    /// Whether the Skills page lists the skills a harness ships in its own
    /// built-in folder (Codex's `.system`, Grok's bundled skills, …) after
    /// the installed ones. On by default so they are discoverable; the
    /// toolbar toggle is for people who only want their own skills listed.
    public var skillsShowBuiltIn: Bool
    /// Opt-in: ask GitHub about upstream changes to repository-backed skills
    /// at most once a day, jittered, while the app is idle. Off by default —
    /// with it off, Skills reaches the network only when the user clicks
    /// Check Updates. It only ever *checks*; updating waits for a click.
    public var skillsPeriodicUpdateCheck: Bool

    /// The local MCP server: whether it listens, and whether agents reaching it
    /// may ask for a quota refresh.
    public var mcpServer: MCPServerSettings

    /// The memory engine: bound vault and its switches (`docs/memory-engine.md`).
    public var memory: MemorySettings = .default

    /// The switches of individual sources, keyed by `DisplayItemID`: only
    /// what the person set, an absent id meaning the catalogue's default.
    /// Ids this build does not know are kept as they are. Nil in a file from
    /// before the key existed (`migrateDisplayItems`).
    public internal(set) var displayItems: [String: Bool]? = [:]

    /// Console billing sources individually enabled on this Mac.
    public var enabledConsoleCredits: Set<ConsoleCreditProvider> = []
    // Preserve opt-ins from builds that know about other console readers.
    private var unrecognizedConsoleCredits: Set<String> = []

    mutating func migrateTypeSafeConsoleCreditOptIn() {
        guard unrecognizedConsoleCredits.remove("typeSafe") != nil else { return }
        guard !miscProviderInstances.contains(where: { $0.tool == .typeSafe && $0.isVisible }) else { return }
        setMiscProviderInstanceVisible(true, forID: ToolType.typeSafe.rawValue)
    }

    /// Countries each provider may be reached through (`ExitRegionGuard`).
    /// Empty by default, which checks nothing.
    public var exitRegionGuard: ExitRegionSettings = .default

    /// Quota alerts — system notifications for thresholds, unused windows,
    /// expiring reset credits and low balances. Off by default. What was
    /// already announced is kept in `~/.vibebar/quota_alert_state.json`, not
    /// here: this group changes only when the user edits it.
    public var quotaAlerts: QuotaAlertSettings = .default

    public var deviceSync: DeviceSyncPreferences = .default

    /// The Workbench Usage page's display choices (used or remaining in its
    /// quota section, cards or table, masked account names). Changed only
    /// from that page's controls.
    public var usagePage: UsagePageSettings = .default

    /// Curves the user switched **off** in the Overview's all-providers quota
    /// history chart, as `"<tool>|<accountId>|<bucketId>"`.
    ///
    /// Hidden rather than visible on purpose: the default is "show everything",
    /// so an empty set is the correct starting state, no migration is needed,
    /// and a quota that only starts being recorded next week shows up on its
    /// own instead of being invisible until the user goes looking for it.
    public var overviewQuotaHistoryHiddenCurveIds: Set<String>

    /// Which measure the cost history charts plot — `"cost"` or `"tokens"`.
    ///
    /// A raw string rather than an enum so the UI owns the vocabulary; an
    /// unrecognized value falls back to cost at the read site. Stored here
    /// (not `@AppStorage`) so it lives in `~/.vibebar/` with the rest of the
    /// documented app state instead of leaking into `UserDefaults`.
    public var costChartMetric: String

    /// Which axis the reset-history comparison lays its bars out on —
    /// ordinal cycle columns, or a real calendar.
    ///
    /// A user-facing control, so it round-trips here rather than living in
    /// `@State` per surface: the Overview, the provider pages and the
    /// Workbench's Resets page all draw the same module, and a reader who
    /// switches one of them means all of them. Written only when the
    /// segmented control is used — never on a refresh tick.
    ///
    /// `.cycle` by default, which is what a settings file written before this
    /// existed decodes to and what the module shipped with.
    public var resetHistoryCompareAxis: ResetHistoryAxis

    /// Per-page card arrangement chosen in Settings → Layout, keyed by
    /// `PageLayoutPageID` raw value (`"overview"`, `"detail:claude"`, …).
    ///
    /// Intent only — column order and width split. The cards' measured heights
    /// are render-time telemetry and stay in `~/.vibebar/layout.json`
    /// (`PageLayoutStore`), for the same reason mini-window geometry does: a
    /// settings write fans out to every Combine subscriber, and measurement
    /// churns on every popover resize.
    ///
    /// Empty by default, which is exactly "no page has been customized" — a
    /// settings file written before the layout editor existed decodes to the
    /// built-in arrangement with no migration.
    public var pageLayouts: [PageLayoutPageID: StoredPageLayout]

    /// One-time layout repairs already applied, by identifier.
    ///
    /// A shipped default position only moves cards on pages nobody arranged —
    /// `PageLayoutResolver` keeps a saved config's own placements — so moving a
    /// card for existing users needs a migration, and a migration that ran
    /// every launch would undo a user who dragged the card back. Recording the
    /// identifiers here makes each one exactly once-per-Mac. See
    /// `PageLayoutDefaultsMigration`.
    ///
    /// Empty by default: a settings file written before this existed has never
    /// had a migration applied, which is the correct starting state.
    public var appliedLayoutMigrations: Set<String>

    /// Named arrangements the user saved for a page, keyed the same way as
    /// `pageLayouts`. Applying one writes it back into `pageLayouts`; the
    /// preset itself is never the live layout.
    ///
    /// Empty by default and normalized on the way in — unnamed presets are
    /// dropped, names are trimmed and length-capped, and a page keeps at most
    /// `maximumPresetsPerPage` of them, so a settings file cannot grow without
    /// bound behind a menu that only shows a handful.
    public var pageLayoutPresets: [PageLayoutPageID: [StoredPageLayoutPreset]]

    /// Which language the app renders in.
    ///
    /// `.system` follows macOS and is the default. The explicit cases
    /// exist because Vibe Bar sits next to terminals and consoles people
    /// deliberately keep in one language, and sending someone to the
    /// system-wide control to change only this app is a worse answer.
    /// `AppEnvironment` mirrors it into `AppLocalization.languageOverride`, which is
    /// what every `L10n` lookup reads.
    public var language: AppLanguage

    /// Terminal the Sessions page hands a resume command to.
    ///
    /// `.terminal` by default because Terminal.app is the one terminal every
    /// Mac has. The first launch still costs an Automation approval, and a
    /// refusal is not an error state — the line is copied instead.
    public var preferredTerminal: PreferredTerminal

    /// Whether the session index stores message excerpts as well as metadata.
    ///
    /// On by default: full-text search over what was actually said is the
    /// reason the index exists, and everything it holds is a copy of the
    /// user's own session logs sitting under `~/.vibebar/`. Turning it off
    /// drops the stored bodies on the next pass and leaves title / project /
    /// id search working.
    public var sessionBodyIndexingEnabled: Bool
    /// The optional model-calling layer (`ModelGateway`). Its own top-level
    /// key; off, empty and permitting nothing by default. Never holds a key.
    public var modelEndpoints: ModelEndpointSettings = .default

    /// How many named arrangements one page may keep. Generous relative to the
    /// handful a menu stays usable with.
    public static let maximumPresetsPerPage = 20

    public static let `default` = AppSettings(
        displayMode: .remaining,
        refreshIntervalSeconds: SyncQuotaPresentation.defaultRefreshIntervalSeconds,
        refreshOnPopoverOpen: false,
        popoverOpenRefreshCooldownSeconds: 60,
        launchAtLogin: false,
        hasCompletedOnboarding: false,
        updateChannel: .main,
        menuBarTextEnabled: true,
        menuBarBlockAlertSuppressed: false,
        menuBarAutoRepairEnabled: false,
        mockEnabled: false,
        codexUsageMode: .auto,
        claudeUsageMode: .auto,
        geminiUsageMode: .webOnly,
        antigravityUsageMode: .auto,
        menuBarItems: Self.defaultMenuBarItems,
        miniWindow: Self.defaultMiniWindow,
        popoverDensity: .regular,
        providerPlanLabels: Self.defaultProviderPlanLabels,
        visibleCoreProviders: Self.defaultVisibleCoreProviders,
        coreProviderOrder: Self.defaultCoreProviderOrder,
        miscProviders: Self.defaultMiscProviders,
        visibleMiscProviders: Self.defaultVisibleMiscProviders,
        miscProviderOrder: Self.defaultMiscProviderOrder,
        miscProviderInstances: Self.defaultMiscProviderInstances,
        costData: .default,
        pricingRefreshIntervalSeconds: 6 * 60 * 60,
        modelPricingOverrides: [],
        remoteCostIncludedMachineIDs: []
    )

    public static let pricingRefreshIntervalOptions: [Int] = [
        60 * 60,
        6 * 60 * 60,
        12 * 60 * 60,
        24 * 60 * 60,
    ]

    /// Quota refresh cadences the Settings picker offers, fastest first.
    ///
    /// Lives here rather than in the picker because the history charts have to
    /// know the slowest cadence a user can pick: a sample that is merely late
    /// must not be mistaken for coverage that stopped.
    public static let refreshIntervalOptions: [Int] = [60, 180, 300, 600, 1_800]

    /// Longest gap between two scheduled refreshes the user can configure.
    public static var slowestRefreshIntervalSeconds: Int {
        refreshIntervalOptions.max() ?? 1_800
    }

    public static let defaultMenuBarItems: [MenuBarItemSettings] = [
        MenuBarItemSettings(
            kind: .compact,
            isVisible: true,
            layout: .iconOnly,
            selectedFieldIds: [
                "codex.five_hour",
                "codex.weekly",
                "claude.five_hour",
                "claude.weekly"
            ],
            customLabels: [:]
        ),
    ]

    public static let defaultMiniWindow = MiniWindowSettings(
        selectedFieldIds: MenuBarFieldCatalog.allFields.map(\.id),
        compactSelectedFieldIds: MenuBarFieldCatalog.allFields.map(\.id),
        customLabels: [:]
    )

    public static let defaultProviderPlanLabels: [ToolType: String] = [:]

    /// Nothing is on until the user turns it on. There are too many
    /// companies and plans for a fresh install to show them all: onboarding
    /// asks which ones the user has, and a company a later build adds starts
    /// hidden too.
    public static var defaultVisibleCoreProviders: Set<ToolType> { [] }

    /// What a settings file from before the visibility switch existed meant:
    /// every company was shown. Only a file with no `visibleCoreProviders` key
    /// at all decodes to this.
    static var legacyVisibleCoreProviders: Set<ToolType> {
        Set(ToolType.coreProviderRepresentatives)
    }

    public static var defaultCoreProviderOrder: [ToolType] {
        ToolType.coreProviderRepresentatives
    }

    /// Default `MiscProviderSettings` for every misc-page provider. Source
    /// selection is intentionally automatic and not exposed in the UI;
    /// region / enterprise host remain as provider-specific knobs.
    /// Linked partial-primary tools (`.gemini`, `.antigravity`, `.cursor`) are
    /// excluded — they live on the Google AI / SpaceXSI company surfaces instead.
    public static var defaultMiscProviders: [ToolType: MiscProviderSettings] {
        var out: [ToolType: MiscProviderSettings] = [:]
        for tool in ToolType.miscPageProviders {
            out[tool] = .default
        }
        return out
    }

    /// Off until ticked, like the companies — see `defaultVisibleCoreProviders`.
    public static var defaultVisibleMiscProviders: Set<ToolType> { [] }

    /// A file from before misc visibility existed showed every misc provider.
    static var legacyVisibleMiscProviders: Set<ToolType> {
        Set(ToolType.miscPageProviders)
    }

    public static var defaultMiscProviderOrder: [ToolType] {
        ToolType.miscPageProviders
    }

    public static var defaultMiscProviderInstances: [MiscProviderInstance] {
        ToolType.miscPageProviders.map { .defaultInstance(for: $0, isVisible: false) }
    }

    public init(
        displayMode: DisplayMode,
        overviewQuotaGranularity: OverviewQuotaGranularity = .company,
        refreshIntervalSeconds: Int,
        refreshOnPopoverOpen: Bool = false,
        popoverOpenRefreshCooldownSeconds: Int = 60,
        launchAtLogin: Bool,
        hasCompletedOnboarding: Bool = false,
        updateChannel: UpdateChannel = .main,
        menuBarTextEnabled: Bool,
        menuBarBlockAlertSuppressed: Bool = false,
        menuBarAutoRepairEnabled: Bool = false,
        mockEnabled: Bool,
        codexUsageMode: CodexUsageMode = .auto,
        claudeUsageMode: ClaudeUsageMode = .auto,
        geminiUsageMode: GeminiUsageMode = .webOnly,
        antigravityUsageMode: AntigravityUsageMode = .auto,
        menuBarItems: [MenuBarItemSettings] = AppSettings.defaultMenuBarItems,
        miniWindow: MiniWindowSettings = AppSettings.defaultMiniWindow,
        popoverDensity: PopoverDensity = .regular,
        providerPlanLabels: [ToolType: String] = AppSettings.defaultProviderPlanLabels,
        subscriptionNameFormat: SubscriptionNameFormat = .full,
        cookieImportBrowsers: [String]? = nil,
        visibleCoreProviders: Set<ToolType> = AppSettings.defaultVisibleCoreProviders,
        coreProviderOrder: [ToolType] = AppSettings.defaultCoreProviderOrder,
        miscProviders: [ToolType: MiscProviderSettings] = AppSettings.defaultMiscProviders,
        visibleMiscProviders: Set<ToolType> = AppSettings.defaultVisibleMiscProviders,
        miscProviderOrder: [ToolType] = AppSettings.defaultMiscProviderOrder,
        miscProviderInstances: [MiscProviderInstance]? = nil,
        costData: CostDataSettings = .default,
        pricingRefreshIntervalSeconds: Int = 6 * 60 * 60,
        modelPricingOverrides: [ModelPricingOverride] = [],
        remoteCostIncludedMachineIDs: Set<String> = [],
        overviewQuotaHistoryHiddenCurveIds: Set<String> = [],
        costChartMetric: String = "cost",
        pageLayouts: [PageLayoutPageID: StoredPageLayout] = [:],
        resetHistoryCompareAxis: ResetHistoryAxis = .cycle,
        appliedLayoutMigrations: Set<String> = [],
        pageLayoutPresets: [PageLayoutPageID: [StoredPageLayoutPreset]] = [:],
        miscCookieAutoImportEnabled: Bool = false,
        menuBarColorBasis: MenuBarColorBasis = .forecast,
        language: AppLanguage = .system,
        preferredTerminal: PreferredTerminal = .terminal,
        sessionBodyIndexingEnabled: Bool = true,
        skillsSyncMethod: SkillSyncMethod = .auto,
        skillsDefaultApps: [SkillAppTarget] = [],
        skillsShowBuiltIn: Bool = true,
        skillsPeriodicUpdateCheck: Bool = false,
        mcpServer: MCPServerSettings = .default,
        quotaAlerts: QuotaAlertSettings = .default
    ) {
        self.displayMode = displayMode
        self.overviewQuotaGranularity = overviewQuotaGranularity
        self.refreshIntervalSeconds = refreshIntervalSeconds
        self.refreshOnPopoverOpen = refreshOnPopoverOpen
        self.popoverOpenRefreshCooldownSeconds = max(60, popoverOpenRefreshCooldownSeconds)
        self.launchAtLogin = launchAtLogin
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.updateChannel = updateChannel
        self.menuBarTextEnabled = menuBarTextEnabled
        self.menuBarBlockAlertSuppressed = menuBarBlockAlertSuppressed
        self.menuBarAutoRepairEnabled = menuBarAutoRepairEnabled
        self.mockEnabled = false
        self.codexUsageMode = codexUsageMode
        self.claudeUsageMode = claudeUsageMode
        self.geminiUsageMode = geminiUsageMode
        self.antigravityUsageMode = antigravityUsageMode
        self.menuBarItems = Self.normalizedMenuBarItems(menuBarItems)
        self.miniWindow = miniWindow
        self.popoverDensity = popoverDensity
        self.providerPlanLabels = Self.normalizedProviderPlanLabels(providerPlanLabels)
        self.subscriptionNameFormat = subscriptionNameFormat
        self.cookieImportBrowsers = Self.normalizedCookieImportBrowsers(cookieImportBrowsers)
        self.visibleCoreProviders = Self.normalizedVisibleCoreProviders(visibleCoreProviders)
        self.coreProviderOrder = Self.normalizedCoreProviderOrder(coreProviderOrder)
        let normalizedLegacyProviders = Self.normalizedMiscProviders(miscProviders)
        let normalizedVisibleProviders = Self.normalizedVisibleMiscProviders(visibleMiscProviders)
        let normalizedProviderOrder = Self.normalizedMiscProviderOrder(miscProviderOrder)
        self.miscProviderInstances = Self.normalizedMiscProviderInstances(
            miscProviderInstances,
            legacyProviders: normalizedLegacyProviders,
            legacyVisible: normalizedVisibleProviders,
            legacyOrder: normalizedProviderOrder
        )
        self.miscProviders = Self.legacyMiscProviders(from: self.miscProviderInstances)
        self.visibleMiscProviders = Self.legacyVisibleMiscProviders(from: self.miscProviderInstances)
        self.miscProviderOrder = Self.legacyMiscProviderOrder(from: self.miscProviderInstances)
        self.costData = costData
        self.pricingRefreshIntervalSeconds = max(15 * 60, pricingRefreshIntervalSeconds)
        self.modelPricingOverrides = modelPricingOverrides
        self.remoteCostIncludedMachineIDs = Set(
            remoteCostIncludedMachineIDs.map { $0.lowercased() }
        )
        self.overviewQuotaHistoryHiddenCurveIds = overviewQuotaHistoryHiddenCurveIds
        self.costChartMetric = costChartMetric
        self.pageLayouts = pageLayouts
        self.resetHistoryCompareAxis = resetHistoryCompareAxis
        self.appliedLayoutMigrations = appliedLayoutMigrations
        self.pageLayoutPresets = Self.normalizedPageLayoutPresets(pageLayoutPresets)
        self.miscCookieAutoImportEnabled = miscCookieAutoImportEnabled
        self.menuBarColorBasis = menuBarColorBasis
        self.language = language
        self.preferredTerminal = preferredTerminal
        self.sessionBodyIndexingEnabled = sessionBodyIndexingEnabled
        self.skillsSyncMethod = skillsSyncMethod
        self.skillsDefaultApps = Self.normalizedSkillsDefaultApps(skillsDefaultApps)
        self.skillsShowBuiltIn = skillsShowBuiltIn
        self.skillsPeriodicUpdateCheck = skillsPeriodicUpdateCheck
        self.mcpServer = mcpServer
        self.quotaAlerts = quotaAlerts
    }

    /// Managed harnesses only, first occurrence wins: a hand-edited file
    /// listing a harness twice reads as one selection rather than a list the
    /// UI can only half toggle.
    static func normalizedSkillsDefaultApps(_ apps: [SkillAppTarget]) -> [SkillAppTarget] {
        var seen: Set<SkillAppTarget> = []
        return apps.filter {
            SkillAppTarget.managedHarnesses.contains($0) && seen.insert($0).inserted
        }
    }

    /// Drops unnamed presets, collapses names that differ only by case (the
    /// first wins, which is what "save over the one already in the menu"
    /// produces), and caps each page's list.
    /// Duplicates dropped, order kept; an empty choice is no choice.
    static func normalizedCookieImportBrowsers(_ raw: [String]?) -> [String]? {
        guard let raw else { return nil }
        var seen: Set<String> = []
        let kept = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return kept.isEmpty ? nil : kept
    }

    static func normalizedPageLayoutPresets(
        _ presets: [PageLayoutPageID: [StoredPageLayoutPreset]]
    ) -> [PageLayoutPageID: [StoredPageLayoutPreset]] {
        var result: [PageLayoutPageID: [StoredPageLayoutPreset]] = [:]
        for (page, entries) in presets {
            var seen = Set<String>()
            var kept: [StoredPageLayoutPreset] = []
            for preset in entries where preset.isValid {
                guard seen.insert(preset.name.lowercased()).inserted else { continue }
                kept.append(preset)
                if kept.count == maximumPresetsPerPage { break }
            }
            guard !kept.isEmpty else { continue }
            result[page] = kept
        }
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case displayMode
        case overviewQuotaGranularity
        case refreshIntervalSeconds
        case refreshOnPopoverOpen
        case popoverOpenRefreshCooldownSeconds
        case launchAtLogin
        case hasCompletedOnboarding
        case updateChannel
        case menuBarTextEnabled
        case menuBarBlockAlertSuppressed
        case menuBarAutoRepairEnabled
        case mockEnabled
        case codexUsageMode
        case claudeUsageMode
        case geminiUsageMode
        case chatGPTChat
        case antigravityUsageMode
        case menuBarItems
        case miniWindow
        case miniCanvasLayouts
        case einkSync
        case einkCanvasLayouts
        case studioCardGroups
        case popoverDensities
        case popoverDensity   // legacy single-value form
        case providerPlanLabels
        case subscriptionNameFormat
        case cookieImportBrowsers
        case grokDesktopHookEnabled
        case grokDesktopHookDrainPending
        case visibleCoreProviders
        case coreProviderOrder
        case miscProviders
        case visibleMiscProviders
        case miscProviderOrder
        case miscProviderInstances
        case costData
        case pricingRefreshIntervalSeconds
        case modelPricingOverrides
        case remoteCostIncludedMachineIDs
        case overviewQuotaHistoryHiddenCurveIds
        case costChartMetric
        case pageLayouts
        case resetHistoryCompareAxis
        case appliedLayoutMigrations
        case pageLayoutPresets
        case miscCookieAutoImportEnabled
        case menuBarColorBasis
        case language
        case preferredTerminal
        case sessionBodyIndexingEnabled
        case skillsSyncMethod
        case skillsDefaultApps
        case skillsShowBuiltIn
        case skillsPeriodicUpdateCheck
        case mcpServer
        case memory
        case modelEndpoints
        case enabledConsoleCredits
        case displayItems
        case exitRegionGuard
        case quotaAlerts
        case usagePage
        case deviceSync
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overviewQuotaGranularity = (try? c.decodeIfPresent(OverviewQuotaGranularity.self, forKey: .overviewQuotaGranularity)) ?? .company
        self.displayMode = try c.decodeIfPresent(DisplayMode.self, forKey: .displayMode) ?? Self.default.displayMode
        self.refreshIntervalSeconds = try c.decodeIfPresent(Int.self, forKey: .refreshIntervalSeconds) ?? Self.default.refreshIntervalSeconds
        self.refreshOnPopoverOpen = try c.decodeIfPresent(Bool.self, forKey: .refreshOnPopoverOpen) ?? Self.default.refreshOnPopoverOpen
        self.popoverOpenRefreshCooldownSeconds = max(
            60,
            try c.decodeIfPresent(Int.self, forKey: .popoverOpenRefreshCooldownSeconds)
                ?? Self.default.popoverOpenRefreshCooldownSeconds
        )
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? Self.default.launchAtLogin
        // Missing means "never recorded", not "not done": whether that is a
        // fresh install or an upgrade is `OnboardingGate`'s call at launch.
        self.hasCompletedOnboarding =
            try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding)
            ?? Self.default.hasCompletedOnboarding
        self.updateChannel =
            (try? c.decodeIfPresent(UpdateChannel.self, forKey: .updateChannel))
            ?? Self.default.updateChannel
        grokDesktopHookEnabled = try c.decodeIfPresent(Bool.self, forKey: .grokDesktopHookEnabled) ?? false
        grokDesktopHookDrainPending = try c.decodeIfPresent(Bool.self, forKey: .grokDesktopHookDrainPending) ?? false
        self.menuBarTextEnabled = try c.decodeIfPresent(Bool.self, forKey: .menuBarTextEnabled) ?? Self.default.menuBarTextEnabled
        self.menuBarBlockAlertSuppressed = try c.decodeIfPresent(Bool.self, forKey: .menuBarBlockAlertSuppressed)
            ?? Self.default.menuBarBlockAlertSuppressed
        self.menuBarAutoRepairEnabled = try c.decodeIfPresent(Bool.self, forKey: .menuBarAutoRepairEnabled)
            ?? Self.default.menuBarAutoRepairEnabled
        self.mockEnabled = false
        self.codexUsageMode = try c.decodeIfPresent(CodexUsageMode.self, forKey: .codexUsageMode) ?? Self.default.codexUsageMode
        self.claudeUsageMode = try c.decodeIfPresent(ClaudeUsageMode.self, forKey: .claudeUsageMode) ?? Self.default.claudeUsageMode
        // `try?` (not `try`) so legacy raw values from older builds —
        // e.g. the v1 `.oauthThenWeb` / `.webThenOAuth` Gemini cases —
        // fall back to `.auto` instead of failing the whole AppSettings
        // decode. Same robustness for AntigravityUsageMode.
        self.chatGPTChat = ((try? c.decodeIfPresent(ChatGPTChatSettings.self, forKey: .chatGPTChat)) ?? .init()).sanitized
        self.geminiUsageMode = (try? c.decodeIfPresent(GeminiUsageMode.self, forKey: .geminiUsageMode)) ?? Self.default.geminiUsageMode
        self.antigravityUsageMode = (try? c.decodeIfPresent(AntigravityUsageMode.self, forKey: .antigravityUsageMode)) ?? Self.default.antigravityUsageMode

        // Gemini support was removed; old persisted configs may contain
        // {"kind":"gemini",...} entries that no longer match a known case.
        // Decode each element through a lossy wrapper that silently drops
        // unknown kinds rather than failing the whole array.
        let lossyItems = try c.decodeIfPresent([LossyMenuBarItem].self, forKey: .menuBarItems)
        let decodedItems = lossyItems?.compactMap(\.value) ?? Self.defaultMenuBarItems
        self.menuBarItems = Self.normalizedMenuBarItems(decodedItems)
        self.miniWindow = try c.decodeIfPresent(MiniWindowSettings.self, forKey: .miniWindow) ?? Self.defaultMiniWindow
        self.miniCanvasLayouts = try c.decodeIfPresent([String: MiniCanvasLayout].self, forKey: .miniCanvasLayouts) ?? [:]
        self.einkSync = ((try? c.decodeIfPresent(EInkSyncSettings.self, forKey: .einkSync)) ?? .default)?.sanitized ?? .default
        self.einkCanvasLayouts = ((try? c.decodeIfPresent([String: EInkCanvasLayout].self, forKey: .einkCanvasLayouts)) ?? [:])?
            .mapValues { $0.normalized() } ?? [:]
        self.studioCardGroups = (try c.decodeIfPresent([String: [[String]]].self, forKey: .studioCardGroups) ?? [:]).mapValues(StudioCardGroups.normalized)

        if let density = try c.decodeIfPresent(PopoverDensity.self, forKey: .popoverDensity) {
            self.popoverDensity = density
        } else if let legacy = try c.decodeIfPresent([String: PopoverDensity].self, forKey: .popoverDensities) {
            // The retired standalone Codex / Claude / Status popovers once
            // persisted independent values. Only the Overview value belongs
            // to the current tabbed workspace.
            self.popoverDensity = legacy[MenuBarItemKind.compact.rawValue] ?? .regular
        } else {
            self.popoverDensity = .regular
        }

        subscriptionNameFormat = (try? c.decodeIfPresent(SubscriptionNameFormat.self, forKey: .subscriptionNameFormat)) ?? .full
        cookieImportBrowsers = Self.normalizedCookieImportBrowsers(
            try? c.decodeIfPresent([String].self, forKey: .cookieImportBrowsers)
        )

        if let labels = try c.decodeIfPresent([String: String].self, forKey: .providerPlanLabels) {
            var map: [ToolType: String] = [:]
            for (raw, value) in labels {
                if let tool = ToolType(rawValue: raw) { map[tool] = value }
            }
            self.providerPlanLabels = Self.normalizedProviderPlanLabels(map)
        } else {
            self.providerPlanLabels = Self.defaultProviderPlanLabels
        }

        if let rawVisible = try c.decodeIfPresent([String].self, forKey: .visibleCoreProviders) {
            // A company this build added is in neither list, so it starts
            // hidden — the same as on a fresh install. The order normalizer
            // still appends it, so it is there to turn on.
            let decoded = Set(rawVisible.compactMap(ToolType.init(rawValue:)))
            self.visibleCoreProviders = Self.normalizedVisibleCoreProviders(decoded)
        } else {
            self.visibleCoreProviders = Self.legacyVisibleCoreProviders
        }

        if let rawOrder = try c.decodeIfPresent([String].self, forKey: .coreProviderOrder) {
            self.coreProviderOrder = Self.normalizedCoreProviderOrder(
                rawOrder.compactMap(ToolType.init(rawValue:))
            )
        } else {
            self.coreProviderOrder = Self.defaultCoreProviderOrder
        }

        // Misc providers: lossy decode keyed by ToolType raw value.
        // Unknown ToolType keys (typo, removed provider) are silently
        // dropped. `MiscProviderSettings`' own decoder rejects fields
        // whose names look like secrets — together they keep
        // settings.json minimal and credential-free. Partial-primary
        // linked providers (`.gemini`, `.antigravity`, `.cursor`) are also dropped here:
        // Gemini/Antigravity use top-level UsageMode fields; Cursor uses its
        // local-app/session resolver. Legacy Misc entries are stale either way.
        let decodedLegacyProviders: [ToolType: MiscProviderSettings]
        if let raw = try c.decodeIfPresent([String: MiscProviderSettings].self, forKey: .miscProviders) {
            var map: [ToolType: MiscProviderSettings] = [:]
            for (key, value) in raw {
                if let tool = ToolType(rawValue: key), tool.isMiscPageProvider { map[tool] = value }
            }
            decodedLegacyProviders = Self.normalizedMiscProviders(map)
        } else {
            decodedLegacyProviders = Self.defaultMiscProviders
        }

        let decodedLegacyVisible: Set<ToolType>
        if let rawVisible = try c.decodeIfPresent([String].self, forKey: .visibleMiscProviders) {
            var set: Set<ToolType> = []
            for raw in rawVisible {
                if let tool = ToolType(rawValue: raw), tool.isMiscPageProvider { set.insert(tool) }
            }
            decodedLegacyVisible = Self.normalizedVisibleMiscProviders(set)
        } else {
            decodedLegacyVisible = Self.legacyVisibleMiscProviders
        }

        let decodedLegacyOrder: [ToolType]
        if let rawOrder = try c.decodeIfPresent([String].self, forKey: .miscProviderOrder) {
            let order = rawOrder.compactMap { raw -> ToolType? in
                guard let tool = ToolType(rawValue: raw), tool.isMiscPageProvider else { return nil }
                return tool
            }
            decodedLegacyOrder = Self.normalizedMiscProviderOrder(order)
        } else {
            decodedLegacyOrder = Self.defaultMiscProviderOrder
        }

        let decodedInstances = try c.decodeIfPresent([MiscProviderInstance].self, forKey: .miscProviderInstances)
        self.miscProviderInstances = Self.normalizedMiscProviderInstances(
            decodedInstances,
            legacyProviders: decodedLegacyProviders,
            legacyVisible: decodedLegacyVisible,
            legacyOrder: decodedLegacyOrder
        )
        self.miscProviders = Self.legacyMiscProviders(from: self.miscProviderInstances)
        self.visibleMiscProviders = Self.legacyVisibleMiscProviders(from: self.miscProviderInstances)
        self.miscProviderOrder = Self.legacyMiscProviderOrder(from: self.miscProviderInstances)

        self.costData = try c.decodeIfPresent(CostDataSettings.self, forKey: .costData) ?? .default
        self.pricingRefreshIntervalSeconds = max(
            15 * 60,
            try c.decodeIfPresent(Int.self, forKey: .pricingRefreshIntervalSeconds)
                ?? Self.default.pricingRefreshIntervalSeconds
        )
        self.modelPricingOverrides =
            (try? c.decodeIfPresent([ModelPricingOverride].self, forKey: .modelPricingOverrides)) ?? []
        self.remoteCostIncludedMachineIDs = Set(
            (try c.decodeIfPresent(Set<String>.self, forKey: .remoteCostIncludedMachineIDs) ?? [])
                .map { $0.lowercased() }
        )
        self.overviewQuotaHistoryHiddenCurveIds =
            try c.decodeIfPresent(Set<String>.self, forKey: .overviewQuotaHistoryHiddenCurveIds) ?? []
        self.costChartMetric =
            try c.decodeIfPresent(String.self, forKey: .costChartMetric) ?? "cost"
        // `try?` rather than `try`: a layout map mangled by hand should cost
        // the user their card arrangement, not every other setting in the file.
        self.pageLayouts =
            (try? c.decodeIfPresent([PageLayoutPageID: StoredPageLayout].self, forKey: .pageLayouts)) ?? [:]
        // Absent means a file written before the axis toggle existed, which
        // must decode to the layout that shipped — an upgrade cannot silently
        // re-lay-out a module the user was reading yesterday.
        // `try?` for the same reason `pageLayouts` uses it: an axis a newer
        // build wrote, or a hand-edited file, should cost the reader their
        // choice of layout — not every other setting in the file.
        self.resetHistoryCompareAxis =
            (try? c.decodeIfPresent(ResetHistoryAxis.self, forKey: .resetHistoryCompareAxis)) ?? .cycle
        // Absent means "no layout migration has run on this Mac", which is
        // what a file written before they existed should decode to: the
        // migrations are then applied once, on this launch.
        self.appliedLayoutMigrations =
            try c.decodeIfPresent(Set<String>.self, forKey: .appliedLayoutMigrations) ?? []
        // Same `try?` reasoning: a mangled preset list costs the user their
        // saved arrangements, not the rest of the file.
        self.pageLayoutPresets = Self.normalizedPageLayoutPresets(
            (try? c.decodeIfPresent(
                [PageLayoutPageID: [StoredPageLayoutPreset]].self,
                forKey: .pageLayoutPresets
            )) ?? [:]
        )
        if let overview = self.pageLayouts[.overview] {
            self.pageLayouts[.overview] = OverviewQuotaPartition.combiningChatGPT(in: overview)
        }
        if let presets = self.pageLayoutPresets[.overview] {
            self.pageLayoutPresets[.overview] = presets.map {
                StoredPageLayoutPreset(name: $0.name, layout: OverviewQuotaPartition.combiningChatGPT(in: $0.layout))
            }
        }
        if let groups = self.studioCardGroups[PageLayoutPageID.overview.rawValue] {
            self.studioCardGroups[PageLayoutPageID.overview.rawValue] = StudioCardGroups.normalized(
                OverviewQuotaPartition.combiningChatGPT(in: groups.map { $0.map(PageLayoutModuleID.init(rawValue:)) })
                    .map { $0.map(\.rawValue) }
            )
        }
        // Absent key means "settings written before auto re-import
        // existed", which must decode to off — an upgrade cannot start
        // reading browser cookie stores in the background on its own.
        self.miscCookieAutoImportEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .miscCookieAutoImportEnabled)
            ?? Self.default.miscCookieAutoImportEnabled
        // An absent key deliberately means `.forecast`, unlike most fields
        // added here: forecast coloring is the intended menu-bar behavior, so
        // an existing settings file has to pick it up on upgrade. `try?` keeps
        // an unknown raw value from failing the whole file.
        self.menuBarColorBasis =
            (try? c.decodeIfPresent(MenuBarColorBasis.self, forKey: .menuBarColorBasis))
            ?? Self.default.menuBarColorBasis
        // Absent from every settings file written before this existed, and
        // `.system` is the right answer for all of them: an upgrade must not
        // silently pin someone to English because that is what they had been
        // seeing. `try?` for the same reason as the values around it — a raw
        // value from a downgraded or hand-edited file costs this one
        // preference, not the rest of the settings.
        self.language =
            (try? c.decodeIfPresent(AppLanguage.self, forKey: .language))
            ?? Self.default.language
        self.preferredTerminal =
            (try? c.decodeIfPresent(PreferredTerminal.self, forKey: .preferredTerminal))
            ?? Self.default.preferredTerminal
        self.sessionBodyIndexingEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .sessionBodyIndexingEnabled)
            ?? Self.default.sessionBodyIndexingEnabled
        // `.auto` is the only value that keeps the app dirs pointing at one
        // copy of a skill, so both an absent key and an unrecognized one land
        // there rather than costing the user the rest of the file.
        self.skillsSyncMethod =
            (try? c.decodeIfPresent(SkillSyncMethod.self, forKey: .skillsSyncMethod))
            ?? Self.default.skillsSyncMethod
        // Raw strings first: one harness this build does not know must not
        // turn the rest of the selection into a decode failure.
        self.skillsDefaultApps = Self.normalizedSkillsDefaultApps(
            ((try? c.decodeIfPresent([String].self, forKey: .skillsDefaultApps)) ?? nil)?
                .compactMap(SkillAppTarget.init(rawValue:))
                ?? Self.default.skillsDefaultApps
        )
        self.skillsShowBuiltIn =
            (try? c.decodeIfPresent(Bool.self, forKey: .skillsShowBuiltIn))
            ?? Self.default.skillsShowBuiltIn
        self.skillsPeriodicUpdateCheck =
            (try? c.decodeIfPresent(Bool.self, forKey: .skillsPeriodicUpdateCheck))
            ?? Self.default.skillsPeriodicUpdateCheck
        // A settings file written before the MCP server existed enables it,
        // which is the point: the one-line client setup only works if the
        // socket is already there when the agent first looks.
        self.mcpServer =
            (try? c.decodeIfPresent(MCPServerSettings.self, forKey: .mcpServer))
            ?? Self.default.mcpServer
        self.memory = (try? c.decodeIfPresent(MemorySettings.self, forKey: .memory)) ?? .default
        self.modelEndpoints =
            (try? c.decodeIfPresent(ModelEndpointSettings.self, forKey: .modelEndpoints))
            ?? .default
        let enabledConsoleCredits = (try? c.decode([String].self, forKey: .enabledConsoleCredits)) ?? []
        self.enabledConsoleCredits = Set(enabledConsoleCredits.compactMap(ConsoleCreditProvider.init(rawValue:)))
        self.unrecognizedConsoleCredits = Set(enabledConsoleCredits).subtracting(self.enabledConsoleCredits.map(\.rawValue))
        // Lossy per entry, so one unreadable switch costs only itself.
        self.displayItems = (try? c.decodeIfPresent([String: LossyDisplaySwitch].self, forKey: .displayItems))?
            .compactMapValues(\.value)
        self.exitRegionGuard =
            (try? c.decodeIfPresent(ExitRegionSettings.self, forKey: .exitRegionGuard)) ?? .default
        // Absent (every file written before alerts existed) is "off".
        self.quotaAlerts =
            (try? c.decodeIfPresent(QuotaAlertSettings.self, forKey: .quotaAlerts))
            ?? Self.default.quotaAlerts
        self.deviceSync = (try? c.decodeIfPresent(DeviceSyncPreferences.self, forKey: .deviceSync)) ?? .default
        self.usagePage =
            (try? c.decodeIfPresent(UsagePageSettings.self, forKey: .usagePage))
            ?? .default
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(displayMode, forKey: .displayMode)
        try c.encode(overviewQuotaGranularity, forKey: .overviewQuotaGranularity)
        try c.encode(refreshIntervalSeconds, forKey: .refreshIntervalSeconds)
        try c.encode(refreshOnPopoverOpen, forKey: .refreshOnPopoverOpen)
        try c.encode(popoverOpenRefreshCooldownSeconds, forKey: .popoverOpenRefreshCooldownSeconds)
        try c.encode(launchAtLogin, forKey: .launchAtLogin)
        try c.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
        try c.encode(updateChannel, forKey: .updateChannel)
        try c.encode(grokDesktopHookEnabled, forKey: .grokDesktopHookEnabled)
        try c.encode(grokDesktopHookDrainPending, forKey: .grokDesktopHookDrainPending)
        try c.encode(menuBarTextEnabled, forKey: .menuBarTextEnabled)
        try c.encode(menuBarBlockAlertSuppressed, forKey: .menuBarBlockAlertSuppressed)
        try c.encode(menuBarAutoRepairEnabled, forKey: .menuBarAutoRepairEnabled)
        try c.encode(mockEnabled, forKey: .mockEnabled)
        try c.encode(codexUsageMode, forKey: .codexUsageMode)
        try c.encode(claudeUsageMode, forKey: .claudeUsageMode)
        try c.encode(geminiUsageMode, forKey: .geminiUsageMode)
        try c.encode(chatGPTChat.sanitized, forKey: .chatGPTChat)
        try c.encode(antigravityUsageMode, forKey: .antigravityUsageMode)
        try c.encode(menuBarItems, forKey: .menuBarItems)
        try c.encode(miniWindow, forKey: .miniWindow)
        try c.encode(miniCanvasLayouts, forKey: .miniCanvasLayouts)
        try c.encode(einkSync.sanitized, forKey: .einkSync)
        try c.encode(einkCanvasLayouts, forKey: .einkCanvasLayouts)
        try c.encode(studioCardGroups, forKey: .studioCardGroups)
        try c.encode(popoverDensity, forKey: .popoverDensity)
        let planLabels = Dictionary(uniqueKeysWithValues: providerPlanLabels.map { ($0.key.rawValue, $0.value) })
        try c.encode(planLabels, forKey: .providerPlanLabels)
        try c.encode(subscriptionNameFormat, forKey: .subscriptionNameFormat)
        try c.encodeIfPresent(cookieImportBrowsers, forKey: .cookieImportBrowsers)
        let normalizedVisibleCore = Self.normalizedVisibleCoreProviders(visibleCoreProviders)
        let visibleCoreRaw = ToolType.coreProviderRepresentatives
            .filter { normalizedVisibleCore.contains($0) }
            .map(\.rawValue)
        try c.encode(visibleCoreRaw, forKey: .visibleCoreProviders)
        try c.encode(coreProviderOrder.map(\.rawValue), forKey: .coreProviderOrder)
        let miscRaw = Dictionary(uniqueKeysWithValues: miscProviders.map { ($0.key.rawValue, $0.value) })
        try c.encode(miscRaw, forKey: .miscProviders)
        let visibleRaw = ToolType.miscPageProviders
            .filter { visibleMiscProviders.contains($0) }
            .map(\.rawValue)
        try c.encode(visibleRaw, forKey: .visibleMiscProviders)
        try c.encode(miscProviderOrder.map(\.rawValue), forKey: .miscProviderOrder)
        try c.encode(miscProviderInstances, forKey: .miscProviderInstances)
        try c.encode(costData, forKey: .costData)
        try c.encode(pricingRefreshIntervalSeconds, forKey: .pricingRefreshIntervalSeconds)
        try c.encode(modelPricingOverrides, forKey: .modelPricingOverrides)
        try c.encode(
            Set(remoteCostIncludedMachineIDs.map { $0.lowercased() }),
            forKey: .remoteCostIncludedMachineIDs
        )
        try c.encode(overviewQuotaHistoryHiddenCurveIds, forKey: .overviewQuotaHistoryHiddenCurveIds)
        try c.encode(costChartMetric, forKey: .costChartMetric)
        try c.encode(pageLayouts, forKey: .pageLayouts)
        try c.encode(resetHistoryCompareAxis, forKey: .resetHistoryCompareAxis)
        try c.encode(appliedLayoutMigrations, forKey: .appliedLayoutMigrations)
        try c.encode(pageLayoutPresets, forKey: .pageLayoutPresets)
        try c.encode(miscCookieAutoImportEnabled, forKey: .miscCookieAutoImportEnabled)
        try c.encode(menuBarColorBasis, forKey: .menuBarColorBasis)
        try c.encode(language, forKey: .language)
        try c.encode(preferredTerminal, forKey: .preferredTerminal)
        try c.encode(sessionBodyIndexingEnabled, forKey: .sessionBodyIndexingEnabled)
        try c.encode(skillsSyncMethod, forKey: .skillsSyncMethod)
        try c.encode(skillsDefaultApps, forKey: .skillsDefaultApps)
        try c.encode(skillsShowBuiltIn, forKey: .skillsShowBuiltIn)
        try c.encode(skillsPeriodicUpdateCheck, forKey: .skillsPeriodicUpdateCheck)
        try c.encode(mcpServer, forKey: .mcpServer)
        try c.encode(memory, forKey: .memory)
        try c.encode(modelEndpoints.sanitized, forKey: .modelEndpoints)
        try c.encode(unrecognizedConsoleCredits.union(enabledConsoleCredits.map(\.rawValue)).sorted(), forKey: .enabledConsoleCredits)
        try c.encodeIfPresent(displayItems, forKey: .displayItems)
        try c.encode(exitRegionGuard, forKey: .exitRegionGuard)
        try c.encode(quotaAlerts, forKey: .quotaAlerts)
        try c.encode(usagePage, forKey: .usagePage)
        try c.encode(deviceSync, forKey: .deviceSync)
    }

    public func menuBarItem(_ kind: MenuBarItemKind) -> MenuBarItemSettings {
        Self.normalizedMenuBarItems(menuBarItems).first { $0.kind == kind }
            ?? Self.defaultMenuBarItems.first { $0.kind == kind }!
    }

    public mutating func setMenuBarItem(_ item: MenuBarItemSettings) {
        var normalized = Self.normalizedMenuBarItems(menuBarItems)
        if let index = normalized.firstIndex(where: { $0.kind == item.kind }) {
            normalized[index] = item
        } else {
            normalized.append(item)
        }
        menuBarItems = Self.normalizedMenuBarItems(normalized)
    }

    public func planBadgeLabel(
        for tool: ToolType,
        quotaPlan: String? = nil,
        accountPlan: String? = nil
    ) -> String? {
        if let override = Self.normalizedProviderPlanLabels(providerPlanLabels)[tool] {
            return override
        }
        return detectedPlanLabel(for: tool, quotaPlan: quotaPlan, accountPlan: accountPlan)
    }

    /// The badge the account itself gives, whatever the person typed over it.
    public func detectedPlanLabel(
        for tool: ToolType, quotaPlan: String? = nil, accountPlan: String? = nil
    ) -> String? {
        if let label = ProviderPlanDisplay.displayName(for: tool, rawPlan: quotaPlan, format: subscriptionNameFormat) {
            return label
        }
        return ProviderPlanDisplay.displayName(for: tool, rawPlan: accountPlan, format: subscriptionNameFormat)
    }

    public mutating func setProviderPlanLabel(_ label: String?, for tool: ToolType) {
        var labels = providerPlanLabels
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            labels.removeValue(forKey: tool)
        } else {
            labels[tool] = trimmed
        }
        providerPlanLabels = Self.normalizedProviderPlanLabels(labels)
    }

    public func isCoreProviderVisible(_ tool: ToolType) -> Bool {
        guard let representative = tool.coreProviderRepresentative else { return false }
        return Self.normalizedVisibleCoreProviders(visibleCoreProviders).contains(representative)
    }

    public mutating func setCoreProviderVisible(_ visible: Bool, for tool: ToolType) {
        guard let representative = tool.coreProviderRepresentative else { return }
        if visible {
            visibleCoreProviders.insert(representative)
        } else {
            visibleCoreProviders.remove(representative)
        }
        visibleCoreProviders = Self.normalizedVisibleCoreProviders(visibleCoreProviders)
        forgetSavedLayouts(of: representative)
    }

    public var orderedCoreProviders: [ToolType] {
        Self.normalizedCoreProviderOrder(coreProviderOrder)
    }

    public var visibleCoreProviderList: [ToolType] {
        orderedCoreProviders.filter(isCoreProviderVisible)
    }

    public mutating func moveCoreProvider(_ tool: ToolType, before target: ToolType) {
        let source = tool.coreProviderRepresentative
        let destination = target.coreProviderRepresentative
        guard let source, let destination, source != destination else { return }
        var order = orderedCoreProviders
        guard let from = order.firstIndex(of: source),
              let targetIndex = order.firstIndex(of: destination) else { return }
        let item = order.remove(at: from)
        let adjustedTarget = from < targetIndex ? targetIndex - 1 : targetIndex
        order.insert(item, at: adjustedTarget)
        coreProviderOrder = Self.normalizedCoreProviderOrder(order)
    }

    public mutating func moveCoreProviderToEnd(_ tool: ToolType) {
        guard let representative = tool.coreProviderRepresentative else { return }
        var order = orderedCoreProviders
        guard let from = order.firstIndex(of: representative) else { return }
        order.append(order.remove(at: from))
        coreProviderOrder = Self.normalizedCoreProviderOrder(order)
    }

    private static func normalizedMenuBarItems(_ items: [MenuBarItemSettings]) -> [MenuBarItemSettings] {
        [
            items.first { $0.kind == .compact }.map(migratedMenuBarItem)
                ?? defaultMenuBarItems[0]
        ]
    }

    private static func normalizedProviderPlanLabels(_ labels: [ToolType: String]) -> [ToolType: String] {
        var out: [ToolType: String] = [:]
        for (tool, label) in labels {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if let cleaned = VisibleSecretRedactor.dropIfSensitive(trimmed) {
                out[tool] = cleaned
            }
        }
        return out
    }

    private static func normalizedVisibleCoreProviders(_ providers: Set<ToolType>) -> Set<ToolType> {
        Set(providers.compactMap(\.coreProviderRepresentative))
    }

    private static func normalizedCoreProviderOrder(_ order: [ToolType]) -> [ToolType] {
        var seen = Set<ToolType>()
        var normalized: [ToolType] = []
        for tool in order {
            guard let representative = tool.coreProviderRepresentative,
                  seen.insert(representative).inserted else { continue }
            normalized.append(representative)
        }
        for tool in ToolType.coreProviderRepresentatives where seen.insert(tool).inserted {
            normalized.append(tool)
        }
        return normalized
    }

    /// Fill in defaults for any misc-page provider missing from the
    /// incoming map, and drop entries for non-misc-page tools
    /// (including partial-primary providers).
    private static func normalizedMiscProviders(_ map: [ToolType: MiscProviderSettings]) -> [ToolType: MiscProviderSettings] {
        var out: [ToolType: MiscProviderSettings] = [:]
        for tool in ToolType.miscPageProviders {
            out[tool] = (map[tool] ?? .default).automaticSourceSelection
        }
        return out
    }

    private static func normalizedVisibleMiscProviders(_ providers: Set<ToolType>) -> Set<ToolType> {
        Set(providers.filter(\.isMiscPageProvider))
    }

    private static func normalizedMiscProviderOrder(_ order: [ToolType]) -> [ToolType] {
        var seen: Set<ToolType> = []
        var out: [ToolType] = []
        for tool in order where tool.isMiscPageProvider && seen.insert(tool).inserted {
            out.append(tool)
        }
        for tool in ToolType.miscPageProviders where seen.insert(tool).inserted {
            out.append(tool)
        }
        return out
    }

    private static func normalizedMiscProviderInstances(
        _ instances: [MiscProviderInstance]?,
        legacyProviders: [ToolType: MiscProviderSettings],
        legacyVisible: Set<ToolType>,
        legacyOrder: [ToolType]
    ) -> [MiscProviderInstance] {
        var seenIDs: Set<String> = []
        var out: [MiscProviderInstance] = []

        if let instances, !instances.isEmpty {
            for raw in instances {
                // Linked partial-primary providers (`.gemini`, `.antigravity`, `.cursor`)
                // are silently dropped: their linked provider surfaces own
                // source selection now.
                guard raw.tool.isMiscPageProvider else { continue }
                let trimmedID = raw.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedID.isEmpty, seenIDs.insert(trimmedID).inserted else { continue }
                out.append(MiscProviderInstance(
                    id: trimmedID,
                    tool: raw.tool,
                    settings: raw.settings,
                    isVisible: raw.isVisible,
                    displayName: raw.displayName
                ))
            }
        } else {
            for tool in legacyOrder {
                out.append(.defaultInstance(
                    for: tool,
                    settings: legacyProviders[tool] ?? .default,
                    isVisible: legacyVisible.contains(tool)
                ))
                seenIDs.insert(tool.rawValue)
            }
        }

        for tool in ToolType.miscPageProviders where !seenIDs.contains(tool.rawValue) {
            out.append(.defaultInstance(
                for: tool,
                settings: legacyProviders[tool] ?? .default,
                isVisible: legacyVisible.contains(tool)
            ))
            seenIDs.insert(tool.rawValue)
        }
        return out
    }

    private static func legacyMiscProviders(from instances: [MiscProviderInstance]) -> [ToolType: MiscProviderSettings] {
        var out: [ToolType: MiscProviderSettings] = [:]
        for tool in ToolType.miscPageProviders {
            let preferred = instances.first { $0.tool == tool && $0.isDefault }
                ?? instances.first { $0.tool == tool }
            out[tool] = preferred?.settings ?? .default
        }
        return out
    }

    private static func legacyVisibleMiscProviders(from instances: [MiscProviderInstance]) -> Set<ToolType> {
        Set(instances.filter(\.isVisible).map(\.tool))
    }

    private static func legacyMiscProviderOrder(from instances: [MiscProviderInstance]) -> [ToolType] {
        var seen: Set<ToolType> = []
        var out: [ToolType] = []
        for instance in instances where seen.insert(instance.tool).inserted {
            out.append(instance.tool)
        }
        for tool in ToolType.miscPageProviders where seen.insert(tool).inserted {
            out.append(tool)
        }
        return out
    }

    private mutating func syncLegacyMiscProviderFields() {
        miscProviderInstances = Self.normalizedMiscProviderInstances(
            miscProviderInstances,
            legacyProviders: miscProviders,
            legacyVisible: visibleMiscProviders,
            legacyOrder: miscProviderOrder
        )
        miscProviders = Self.legacyMiscProviders(from: miscProviderInstances)
        visibleMiscProviders = Self.legacyVisibleMiscProviders(from: miscProviderInstances)
        miscProviderOrder = Self.legacyMiscProviderOrder(from: miscProviderInstances)
    }

    public func miscProvider(_ tool: ToolType) -> MiscProviderSettings {
        precondition(tool.isMisc, "miscProvider lookup requested for primary tool: \(tool)")
        return miscProviderInstance(id: tool.rawValue)?.settings
            ?? miscProviders[tool]
            ?? .default
    }

    public mutating func setMiscProvider(_ settings: MiscProviderSettings, for tool: ToolType) {
        precondition(tool.isMisc, "setMiscProvider lookup requested for primary tool: \(tool)")
        setMiscProviderInstanceSettings(settings, forID: tool.rawValue)
    }

    public func isMiscProviderVisible(_ tool: ToolType) -> Bool {
        precondition(tool.isMisc, "visibility lookup requested for primary tool: \(tool)")
        return Self.normalizedVisibleMiscProviders(visibleMiscProviders).contains(tool)
    }

    public var visibleMiscProviderList: [ToolType] {
        visibleMiscProviderInstances.map(\.tool)
    }

    public mutating func setMiscProviderVisible(_ visible: Bool, for tool: ToolType) {
        precondition(tool.isMisc, "visibility update requested for primary tool: \(tool)")
        setMiscProviderInstanceVisible(visible, forID: tool.rawValue)
    }

    public func miscProviderOrderIndex(_ tool: ToolType) -> Int? {
        precondition(tool.isMisc, "order lookup requested for primary tool: \(tool)")
        return Self.normalizedMiscProviderOrder(miscProviderOrder).firstIndex(of: tool)
    }

    public mutating func moveMiscProvider(_ tool: ToolType, offset: Int) {
        precondition(tool.isMisc, "order update requested for primary tool: \(tool)")
        var order = miscProviderInstances
        guard let from = order.firstIndex(where: { $0.id == tool.rawValue }) else { return }
        let to = max(0, min(order.count - 1, from + offset))
        guard from != to else { return }
        let item = order.remove(at: from)
        order.insert(item, at: to)
        miscProviderInstances = order
        syncLegacyMiscProviderFields()
    }

    public var visibleMiscProviderInstances: [MiscProviderInstance] {
        miscProviderInstances.filter(\.isVisible)
    }

    public func miscProviderInstance(id: String) -> MiscProviderInstance? {
        miscProviderInstances.first { $0.id == id }
    }

    public func miscProviderSettings(forInstanceID id: String) -> MiscProviderSettings {
        miscProviderInstance(id: id)?.settings ?? .default
    }

    public mutating func setMiscProviderInstanceSettings(_ settings: MiscProviderSettings, forID id: String) {
        guard let index = miscProviderInstances.firstIndex(where: { $0.id == id }) else { return }
        miscProviderInstances[index].settings = settings.automaticSourceSelection
        syncLegacyMiscProviderFields()
    }

    public mutating func setMiscProviderInstanceVisible(_ visible: Bool, forID id: String) {
        guard let index = miscProviderInstances.firstIndex(where: { $0.id == id }) else { return }
        miscProviderInstances[index].isVisible = visible
        syncLegacyMiscProviderFields()
    }

    public mutating func setMiscProviderInstanceDisplayName(_ displayName: String?, forID id: String) {
        guard let index = miscProviderInstances.firstIndex(where: { $0.id == id }) else { return }
        miscProviderInstances[index].displayName = MiscProviderInstance.normalizedDisplayName(displayName)
        syncLegacyMiscProviderFields()
    }

    @discardableResult
    public mutating func cloneMiscProviderInstance(id: String) -> MiscProviderInstance? {
        guard let index = miscProviderInstances.firstIndex(where: { $0.id == id }) else { return nil }
        let original = miscProviderInstances[index]
        let existingIDs = Set(miscProviderInstances.map(\.id))
        var cloneID: String
        repeat {
            cloneID = "\(original.tool.rawValue)-\(UUID().uuidString.lowercased())"
        } while existingIDs.contains(cloneID)

        let clone = MiscProviderInstance(
            id: cloneID,
            tool: original.tool,
            settings: original.settings,
            isVisible: true
        )
        miscProviderInstances.insert(clone, at: miscProviderInstances.index(after: index))
        syncLegacyMiscProviderFields()
        return clone
    }

    @discardableResult
    public mutating func removeMiscProviderInstance(id: String) -> MiscProviderInstance? {
        guard let index = miscProviderInstances.firstIndex(where: { $0.id == id }) else { return nil }
        let instance = miscProviderInstances[index]
        guard !instance.isDefault else { return nil }
        miscProviderInstances.remove(at: index)
        syncLegacyMiscProviderFields()
        return instance
    }

    public mutating func moveMiscProviderInstance(id: String, before targetID: String) {
        guard id != targetID,
              let from = miscProviderInstances.firstIndex(where: { $0.id == id }),
              let target = miscProviderInstances.firstIndex(where: { $0.id == targetID })
        else { return }
        let item = miscProviderInstances.remove(at: from)
        let adjustedTarget = from < target ? target - 1 : target
        miscProviderInstances.insert(item, at: adjustedTarget)
        syncLegacyMiscProviderFields()
    }

    public mutating func moveMiscProviderInstanceToEnd(id: String) {
        guard let from = miscProviderInstances.firstIndex(where: { $0.id == id }) else { return }
        let item = miscProviderInstances.remove(at: from)
        miscProviderInstances.append(item)
        syncLegacyMiscProviderFields()
    }

    public mutating func moveMiscProviderInstance(fromOffsets offsets: IndexSet, toOffset: Int) {
        let sortedOffsets = offsets.sorted()
        guard !sortedOffsets.isEmpty else { return }
        let moving = sortedOffsets.compactMap { index -> MiscProviderInstance? in
            guard miscProviderInstances.indices.contains(index) else { return nil }
            return miscProviderInstances[index]
        }
        guard moving.count == sortedOffsets.count else { return }

        var remaining = miscProviderInstances.enumerated()
            .filter { !offsets.contains($0.offset) }
            .map(\.element)
        var destination = toOffset
        for offset in sortedOffsets where offset < toOffset {
            destination -= 1
        }
        destination = max(0, min(destination, remaining.count))
        remaining.insert(contentsOf: moving, at: destination)
        miscProviderInstances = remaining
        syncLegacyMiscProviderFields()
    }

    private static func migratedMenuBarItem(_ item: MenuBarItemSettings) -> MenuBarItemSettings {
        var migrated = item
        migrated.selectedFieldIds = MenuBarFieldCatalog.migratedFieldIds(migrated.selectedFieldIds)
        migrated.customLabels = MenuBarFieldCatalog.migratedCustomLabels(migrated.customLabels)

        guard migrated.kind == .compact else { return migrated }
        let oldDefaultFieldIds = [
            "codex.five_hour",
            "codex.weekly",
            "claude.five_hour",
            "claude.weekly"
        ]
        let oldDefaultLabels = [
            "codex.five_hour": "O5h",
            "codex.weekly": "Owk",
            "claude.five_hour": "C5h",
            "claude.weekly": "Cwk"
        ]
        // All three parts of the signature, the retired title flag included:
        // this replaces the whole item, so something that merely *looks* like
        // the old default must not match it.
        if migrated.legacyShowsTitle == true,
           migrated.selectedFieldIds == oldDefaultFieldIds,
           migrated.customLabels == oldDefaultLabels {
            return defaultMenuBarItems.first { $0.kind == .compact }!
        }
        return migrated
    }
}

/// Tolerant wrapper used when decoding the persisted `menuBarItems` array.
/// Unknown `kind` values (e.g. legacy "gemini" entries after Gemini support
/// was removed) decode to `nil` instead of throwing, so loading old settings
/// doesn't lose every other entry alongside the bad one.
private struct LossyMenuBarItem: Decodable {
    let value: MenuBarItemSettings?

    init(from decoder: Decoder) throws {
        if let item = try? MenuBarItemSettings(from: decoder) {
            self.value = item
        } else {
            self.value = nil
        }
    }
}

/// One floating mini window: its own display mode and its own ordered field
/// selection. The order of `fieldIds` *is* the arrangement — the layouts walk
/// it front to back, so dragging a field up in Settings moves its gauge left
/// (or up) in the panel.
public struct MiniWindowConfig: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var displayMode: MiniWindowDisplayMode
    public var fieldIds: [String]
    /// Whether this window was open last time the app quit; restored on launch.
    public var wasOpen: Bool
    /// Per-window overrides for field labels. Empty by default — a window
    /// inherits the shared `MiniWindowSettings.customLabels`, and an entry
    /// here wins over the shared name for this window only.
    public var customLabels: [String: String]
    /// Per-window overrides for SubProvider / quota-group labels, same
    /// inheritance: window entry → shared `groupLabels` → catalog default.
    public var groupLabels: [String: String]
    /// Density of the strip layout — the one mode whose whole point is its
    /// footprint, so it gets the menu-bar-style choice of three.
    public var stripDensity: MiniStripDensity
    /// Per-style label overrides: display-mode rawValue → field id → label.
    /// A style entry wins over the window's own label, which wins over the
    /// shared one — a tile can carry the terse name while the ledger keeps
    /// the full one.
    public var modeCustomLabels: [String: [String: String]]
    /// Same per-style inheritance for SubProvider / quota-group labels.
    public var modeGroupLabels: [String: [String: String]]
    /// The display modes a double-click cycles through, in this order.
    /// Empty means the built-in styles; a custom canvas is opt-in.
    public var cycleModes: [MiniWindowDisplayMode]

    /// The id every pre-multi-window settings blob migrates onto. It must be
    /// deterministic: the migration runs on every decode until something
    /// rewrites the settings file, and a fresh UUID per launch would orphan
    /// the window's saved geometry and open-state each time.
    public static let legacyPrimaryID = UUID(uuidString: "9B1D6A64-11A7-4D6E-8B7A-2F60C7E1A001")!

    public init(
        id: UUID = UUID(),
        name: String,
        displayMode: MiniWindowDisplayMode = .regular,
        fieldIds: [String],
        wasOpen: Bool = false,
        customLabels: [String: String] = [:],
        groupLabels: [String: String] = [:],
        stripDensity: MiniStripDensity = .roomy,
        modeCustomLabels: [String: [String: String]] = [:],
        modeGroupLabels: [String: [String: String]] = [:],
        cycleModes: [MiniWindowDisplayMode] = []
    ) {
        self.id = id
        self.name = name
        self.displayMode = displayMode
        self.fieldIds = fieldIds
        self.wasOpen = wasOpen
        self.customLabels = customLabels
        self.groupLabels = groupLabels
        self.stripDensity = stripDensity
        self.modeCustomLabels = modeCustomLabels
        self.modeGroupLabels = modeGroupLabels
        self.cycleModes = cycleModes
    }

    /// Where a double-click moves next from the current mode. An empty
    /// cycle means the built-in styles; a mode outside its cycle enters at the
    /// cycle's start rather than being stuck.
    public func nextDisplayMode() -> MiniWindowDisplayMode {
        let cycle = cycleModes.isEmpty ? MiniWindowDisplayMode.allCases.filter { $0 != .custom } : cycleModes
        guard let index = cycle.firstIndex(of: displayMode) else {
            return cycle.first ?? displayMode
        }
        return cycle[(index + 1) % cycle.count]
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, displayMode, fieldIds, wasOpen, customLabels, groupLabels, stripDensity
        case modeCustomLabels, modeGroupLabels, cycleModes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Mini"
        // Lossy on purpose: a mode this build doesn't know (added later,
        // or removed) falls back to regular instead of discarding the
        // whole settings blob.
        self.displayMode = (try? c.decodeIfPresent(MiniWindowDisplayMode.self, forKey: .displayMode)) ?? .regular
        let decoded = try c.decodeIfPresent([String].self, forKey: .fieldIds) ?? []
        self.fieldIds = MenuBarFieldCatalog.migratedFieldIds(decoded)
        self.wasOpen = try c.decodeIfPresent(Bool.self, forKey: .wasOpen) ?? false
        self.customLabels = try c.decodeIfPresent([String: String].self, forKey: .customLabels) ?? [:]
        self.groupLabels = try c.decodeIfPresent([String: String].self, forKey: .groupLabels) ?? [:]
        self.stripDensity = (try? c.decodeIfPresent(MiniStripDensity.self, forKey: .stripDensity)) ?? .roomy
        self.modeCustomLabels = try c.decodeIfPresent([String: [String: String]].self, forKey: .modeCustomLabels) ?? [:]
        self.modeGroupLabels = try c.decodeIfPresent([String: [String: String]].self, forKey: .modeGroupLabels) ?? [:]
        // Lossy like displayMode: modes a build doesn't know drop out of the
        // cycle instead of discarding the whole settings blob.
        let cycleRaw = try c.decodeIfPresent([String].self, forKey: .cycleModes) ?? []
        self.cycleModes = cycleRaw.compactMap(MiniWindowDisplayMode.init(rawValue:))
    }
}

/// The strip layout's three footprints, mirroring the menu bar's density
/// choice: one roomy line, a two-line stack, or the narrowest dot + number.
public enum MiniStripDensity: String, Codable, CaseIterable, Identifiable, Sendable {
    case roomy
    case twoLine
    case narrow

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .roomy:   return L10n.Settings.MiniWindow.Density.roomy
        case .twoLine: return L10n.Settings.MiniWindow.Density.twoLines
        case .narrow:  return L10n.Settings.MiniWindow.Density.narrow
        }
    }

    public var detail: String {
        switch self {
        case .roomy:   return L10n.Settings.MiniWindow.Density.roomyDetail
        case .twoLine: return L10n.Settings.MiniWindow.Density.twoLinesDetail
        case .narrow:  return L10n.Settings.MiniWindow.Density.narrowDetail
        }
    }
}

public struct MiniWindowSettings: Codable, Equatable, Sendable {
    public var displayMode: MiniWindowDisplayMode
    /// Fields shown in the regular ring layout.
    public var selectedFieldIds: [String]
    /// Fields shown in the compact vertical-bar layout. Kept separate so the
    /// user can make the tiny mode denser without changing the regular mode.
    public var compactSelectedFieldIds: [String]
    /// The mini windows themselves. Every window has its own mode and its own
    /// ordered field list; `displayMode`/`selectedFieldIds` above are the
    /// pre-multi-window fields, kept for decode migration and re-written from
    /// the first window on encode so a downgrade still shows something sane.
    public var windows: [MiniWindowConfig]
    public var customLabels: [String: String]
    public var groupLabels: [String: String]
    /// Built-in catalog fields the user dismissed while the provider was not
    /// returning them. A hidden field stays out of the settings tree only
    /// while it is absent from the account's current response — the moment
    /// the provider returns it again, it reappears. Discovered fields are
    /// forgotten through the registry instead; this set is for the static
    /// catalog rows that have no registry entry to forget.
    public var hiddenStaleFieldIds: Set<String>
    /// Whether the mini window was open last time the app quit. Restored on
    /// launch so the user doesn't have to re-toggle every session.
    public var wasOpen: Bool
    /// Saved screen position (NSPanel coordinate space). Optional; nil falls
    /// back to the top-right placement on first run.
    public var savedOriginX: Double?
    public var savedOriginY: Double?
    /// Backing-pixel coordinates recorded alongside the point coordinates for
    /// visual debugging and exact future restoration on the same display scale.
    public var savedPixelOriginX: Double?
    public var savedPixelOriginY: Double?
    public var savedScreenScale: Double?

    public init(
        displayMode: MiniWindowDisplayMode = .regular,
        selectedFieldIds: [String],
        compactSelectedFieldIds: [String]? = nil,
        windows: [MiniWindowConfig]? = nil,
        customLabels: [String: String] = [:],
        groupLabels: [String: String] = [:],
        hiddenStaleFieldIds: Set<String> = [],
        wasOpen: Bool = false,
        savedOriginX: Double? = nil,
        savedOriginY: Double? = nil,
        savedPixelOriginX: Double? = nil,
        savedPixelOriginY: Double? = nil,
        savedScreenScale: Double? = nil
    ) {
        self.displayMode = displayMode
        self.selectedFieldIds = selectedFieldIds
        self.compactSelectedFieldIds = compactSelectedFieldIds ?? selectedFieldIds
        self.windows = windows ?? [
            MiniWindowConfig(
                id: MiniWindowConfig.legacyPrimaryID,
                name: MiniWindowSettings.defaultWindowName(index: 0),
                displayMode: displayMode,
                fieldIds: displayMode == .compact
                    ? (compactSelectedFieldIds ?? selectedFieldIds)
                    : selectedFieldIds,
                wasOpen: wasOpen
            )
        ]
        self.customLabels = customLabels
        self.groupLabels = groupLabels
        self.hiddenStaleFieldIds = hiddenStaleFieldIds
        self.wasOpen = wasOpen
        self.savedOriginX = savedOriginX
        self.savedOriginY = savedOriginY
        self.savedPixelOriginX = savedPixelOriginX
        self.savedPixelOriginY = savedPixelOriginY
        self.savedScreenScale = savedScreenScale
    }

    private enum CodingKeys: String, CodingKey {
        case displayMode, selectedFieldIds, compactSelectedFieldIds, windows, customLabels, groupLabels
        case hiddenStaleFieldIds, wasOpen
        case savedOriginX, savedOriginY, savedPixelOriginX, savedPixelOriginY, savedScreenScale
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.displayMode = (try? c.decodeIfPresent(MiniWindowDisplayMode.self, forKey: .displayMode)) ?? .regular
        let decodedSelected = try c.decodeIfPresent([String].self, forKey: .selectedFieldIds) ?? []
        self.selectedFieldIds = MenuBarFieldCatalog.migratedFieldIds(decodedSelected)
        if let decodedCompact = try c.decodeIfPresent([String].self, forKey: .compactSelectedFieldIds) {
            self.compactSelectedFieldIds = MenuBarFieldCatalog.migratedFieldIds(decodedCompact)
        } else {
            self.compactSelectedFieldIds = self.selectedFieldIds
        }
        let decodedLabels = try c.decodeIfPresent([String: String].self, forKey: .customLabels) ?? [:]
        self.customLabels = MenuBarFieldCatalog.migratedCustomLabels(decodedLabels)
        self.groupLabels = try c.decodeIfPresent([String: String].self, forKey: .groupLabels) ?? [:]
        self.hiddenStaleFieldIds = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenStaleFieldIds) ?? []
        self.wasOpen = try c.decodeIfPresent(Bool.self, forKey: .wasOpen) ?? false
        self.savedOriginX = try c.decodeIfPresent(Double.self, forKey: .savedOriginX)
        self.savedOriginY = try c.decodeIfPresent(Double.self, forKey: .savedOriginY)
        self.savedPixelOriginX = try c.decodeIfPresent(Double.self, forKey: .savedPixelOriginX)
        self.savedPixelOriginY = try c.decodeIfPresent(Double.self, forKey: .savedPixelOriginY)
        self.savedScreenScale = try c.decodeIfPresent(Double.self, forKey: .savedScreenScale)
        if let decodedWindows = try c.decodeIfPresent([MiniWindowConfig].self, forKey: .windows),
           !decodedWindows.isEmpty {
            self.windows = decodedWindows
        } else {
            // Pre-multi-window settings: the one window the user had is the
            // active mode with that mode's field list.
            self.windows = [
                MiniWindowConfig(
                    id: MiniWindowConfig.legacyPrimaryID,
                    name: MiniWindowSettings.defaultWindowName(index: 0),
                    displayMode: self.displayMode,
                    fieldIds: self.displayMode == .compact ? self.compactSelectedFieldIds : self.selectedFieldIds,
                    wasOpen: self.wasOpen
                )
            ]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        // Mirror the first window into the legacy single-window fields so a
        // downgraded build still opens with a sensible mini window.
        let first = windows.first
        try c.encode(first?.displayMode ?? displayMode, forKey: .displayMode)
        try c.encode(first?.fieldIds ?? selectedFieldIds, forKey: .selectedFieldIds)
        try c.encode(first?.fieldIds ?? compactSelectedFieldIds, forKey: .compactSelectedFieldIds)
        try c.encode(windows, forKey: .windows)
        try c.encode(customLabels, forKey: .customLabels)
        try c.encode(groupLabels, forKey: .groupLabels)
        try c.encode(hiddenStaleFieldIds, forKey: .hiddenStaleFieldIds)
        try c.encode(first?.wasOpen ?? wasOpen, forKey: .wasOpen)
        try c.encodeIfPresent(savedOriginX, forKey: .savedOriginX)
        try c.encodeIfPresent(savedOriginY, forKey: .savedOriginY)
        try c.encodeIfPresent(savedPixelOriginX, forKey: .savedPixelOriginX)
        try c.encodeIfPresent(savedPixelOriginY, forKey: .savedPixelOriginY)
        try c.encodeIfPresent(savedScreenScale, forKey: .savedScreenScale)
    }

    public static func defaultWindowName(index: Int) -> String {
        index == 0 ? "Mini" : "Mini \(index + 1)"
    }

    public func config(id: UUID) -> MiniWindowConfig? {
        windows.first { $0.id == id }
    }

    public mutating func upsert(_ config: MiniWindowConfig) {
        if let index = windows.firstIndex(where: { $0.id == config.id }) {
            windows[index] = config
        } else {
            windows.append(config)
        }
    }

    public func fieldIds(for mode: MiniWindowDisplayMode) -> [String] {
        switch mode {
        case .regular: return selectedFieldIds
        case .compact: return compactSelectedFieldIds
        default: return selectedFieldIds
        }
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// The custom field label one window shows: its own override first, the
    /// shared name second, nil when neither is set.
    public func resolvedFieldLabel(config: MiniWindowConfig?, fieldId: String) -> String? {
        Self.trimmedNonEmpty(config.flatMap { $0.modeCustomLabels[$0.displayMode.rawValue]?[fieldId] })
            ?? Self.trimmedNonEmpty(config?.customLabels[fieldId])
            ?? Self.trimmedNonEmpty(customLabels[fieldId])
    }

    /// Same inheritance for SubProvider and quota-group labels.
    public func resolvedGroupLabel(config: MiniWindowConfig?, key: String) -> String? {
        Self.trimmedNonEmpty(config.flatMap { $0.modeGroupLabels[$0.displayMode.rawValue]?[key] })
            ?? Self.trimmedNonEmpty(config?.groupLabels[key])
            ?? Self.trimmedNonEmpty(groupLabels[key])
    }

    public mutating func setFieldIds(_ ids: [String], for mode: MiniWindowDisplayMode) {
        switch mode {
        case .regular:
            selectedFieldIds = ids
        case .compact:
            compactSelectedFieldIds = ids
        default:
            selectedFieldIds = ids
        }
    }

    public mutating func toggleDisplayMode() {
        displayMode = displayMode.next
    }
}

public enum MiniWindowDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case regular
    case compact
    case ledger
    case strip
    case tile
    case focus
    case rail
    case custom

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .regular: return L10n.Settings.MiniWindow.Mode.regular
        case .compact: return L10n.Settings.MiniWindow.Mode.compact
        case .ledger:  return L10n.Settings.MiniWindow.Mode.ledger
        case .strip:   return L10n.Settings.MiniWindow.Mode.strip
        case .tile:    return L10n.Settings.MiniWindow.Mode.tiles
        case .focus:   return L10n.Settings.MiniWindow.Mode.focus
        case .rail:    return L10n.Settings.MiniWindow.Mode.rail
        case .custom:  return L10n.MenuBar.Composer.Mode.custom
        }
    }

    public var detail: String {
        switch self {
        case .regular: return L10n.Settings.MiniWindow.Mode.regularDetail
        case .compact: return L10n.Settings.MiniWindow.Mode.compactDetail
        case .ledger:  return L10n.Settings.MiniWindow.Mode.ledgerDetail
        case .strip:   return L10n.Settings.MiniWindow.Mode.stripDetail
        case .tile:    return L10n.Settings.MiniWindow.Mode.tilesDetail
        case .focus:   return L10n.Settings.MiniWindow.Mode.focusDetail
        case .rail:    return L10n.Settings.MiniWindow.Mode.railDetail
        case .custom:  return L10n.Settings.MiniCanvas.detail
        }
    }

    /// The mode a double-click on the panel advances to.
    public var next: MiniWindowDisplayMode {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .regular }
        return all[(index + 1) % all.count]
    }
}

public enum PopoverDensity: String, Codable, CaseIterable, Identifiable, Sendable {
    case compact
    case regular
    case spacious

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .compact:  return L10n.Settings.PopoverDensity.compact
        case .regular:  return L10n.Settings.PopoverDensity.regular
        case .spacious: return L10n.Settings.PopoverDensity.spacious
        }
    }

    public var detail: String {
        switch self {
        case .compact:  return L10n.Settings.PopoverDensity.compactDetail
        case .regular:  return L10n.Settings.PopoverDensity.regularDetail
        case .spacious: return L10n.Settings.PopoverDensity.spaciousDetail
        }
    }
}

public enum ClaudeUsageMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case oauthThenCliThenWeb
    case cliThenWeb
    case webThenCli
    case oauthOnly
    case cliOnly
    case webOnly

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return L10n.Common.auto
        case .oauthThenCliThenWeb: return L10n.Settings.UsageMode.Claude.oauthCodeWeb
        case .cliThenWeb: return L10n.Settings.UsageMode.Claude.codeThenWeb
        case .webThenCli: return L10n.Settings.UsageMode.Claude.webThenCode
        case .oauthOnly: return L10n.Settings.UsageMode.oauthOnly
        case .cliOnly: return L10n.Settings.UsageMode.Claude.codeOnly
        case .webOnly: return L10n.Settings.UsageMode.Claude.webOnly
        }
    }

    public var detail: String {
        switch self {
        case .auto: return L10n.Settings.UsageMode.Claude.autoDetail
        case .oauthThenCliThenWeb: return L10n.Settings.UsageMode.Claude.oauthFirstDetail
        case .cliThenWeb: return L10n.Settings.UsageMode.Claude.codeFirstDetail
        case .webThenCli: return L10n.Settings.UsageMode.Claude.webFirstDetail
        case .oauthOnly: return L10n.Settings.UsageMode.Claude.oauthOnlyDetail
        case .cliOnly: return L10n.Settings.UsageMode.Claude.codeOnlyDetail
        case .webOnly: return L10n.Settings.UsageMode.Claude.webOnlyDetail
        }
    }
}

/// Gemini quota is fetched only from gemini.google.com's Web usage
/// surface. Local Gemini CLI logs still feed historical cost/usage
/// scanning, but the CLI OAuth quota endpoint is intentionally not a
/// live quota source.
public enum GeminiUsageMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case webOnly

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .webOnly: return L10n.Settings.UsageMode.Gemini.webOnly
        }
    }

    public var detail: String {
        switch self {
        case .webOnly: return L10n.Settings.UsageMode.Gemini.webOnlyDetail
        }
    }
}

public enum AntigravityUsageMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case localThenWeb
    case webThenLocal
    case localOnly
    case webOnly

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return L10n.Common.auto
        case .localThenWeb: return L10n.Settings.UsageMode.Antigravity.localThenWeb
        case .webThenLocal: return L10n.Settings.UsageMode.Antigravity.webThenLocal
        case .localOnly: return L10n.Settings.UsageMode.Antigravity.localOnly
        case .webOnly: return L10n.Settings.UsageMode.Antigravity.webOnly
        }
    }

    public var detail: String {
        switch self {
        case .auto: return L10n.Settings.UsageMode.Antigravity.autoDetail
        case .localThenWeb: return L10n.Settings.UsageMode.Antigravity.localFirstDetail
        case .webThenLocal: return L10n.Settings.UsageMode.Antigravity.webFirstDetail
        case .localOnly: return L10n.Settings.UsageMode.Antigravity.localOnlyDetail
        case .webOnly: return L10n.Settings.UsageMode.Antigravity.webOnlyDetail
        }
    }
}

public struct CostDataSettings: Codable, Equatable, Sendable {
    public static let unlimitedRetentionDays = 0
    public static let defaultRetentionDays = unlimitedRetentionDays
    public static let maximumRetentionDays = 365 * 3
    public static let retentionOptions = [unlimitedRetentionDays, 30, 90, 365, 365 * 3]
    public static let `default` = CostDataSettings()

    public var retentionDays: Int
    public var privacyModeEnabled: Bool

    public init(
        retentionDays: Int = Self.defaultRetentionDays,
        privacyModeEnabled: Bool = false
    ) {
        self.retentionDays = Self.normalizedRetentionDays(retentionDays)
        self.privacyModeEnabled = privacyModeEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case retentionDays, privacyModeEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let retentionDays = try c.decodeIfPresent(Int.self, forKey: .retentionDays) ?? Self.defaultRetentionDays
        self.retentionDays = Self.normalizedRetentionDays(retentionDays)
        self.privacyModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .privacyModeEnabled) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.normalizedRetentionDays(retentionDays), forKey: .retentionDays)
        try c.encode(privacyModeEnabled, forKey: .privacyModeEnabled)
    }

    public static func normalizedRetentionDays(_ raw: Int) -> Int {
        if raw <= 0 { return unlimitedRetentionDays }
        return min(max(1, raw), maximumRetentionDays)
    }

    public static func isUnlimitedRetention(_ days: Int) -> Bool {
        normalizedRetentionDays(days) == unlimitedRetentionDays
    }
}

/// The local MCP server's three switches.
///
/// All default to **on**, which is a deliberate choice rather than an
/// oversight. The whole point of the feature is that configuring a client is
/// one line and needs no trip through Settings first, and the exposure is
/// bounded by what the socket already is: a 0600 file inside a 0700 directory,
/// reachable only by processes already running as this user, never bound to a
/// network interface, and present only while the app is running. Turning
/// `enabled` off removes the socket immediately.
public struct MCPServerSettings: Codable, Equatable, Sendable {
    public static let `default` = MCPServerSettings()

    /// Whether the app listens on `~/.vibebar/mcp.sock` at all.
    public var enabled: Bool
    /// Whether `quota.refresh` may actually trigger a provider fetch. With it
    /// off the tool still answers — it reports that refreshing is disabled —
    /// so an agent learns the numbers are cached instead of silently believing
    /// it just refreshed them.
    public var allowRefreshTools: Bool
    /// Whether `skills.install` may write. On by default because it writes
    /// only where the Skills manager already may — `~/.agents/skills/` and the
    /// managed app skills directories — through the same `SkillsService`, and
    /// because the agent asking is one the user already gave a shell.
    public var allowSkillInstall: Bool

    public init(
        enabled: Bool = true,
        allowRefreshTools: Bool = true,
        allowSkillInstall: Bool = true
    ) {
        self.enabled = enabled
        self.allowRefreshTools = allowRefreshTools
        self.allowSkillInstall = allowSkillInstall
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, allowRefreshTools, allowSkillInstall
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? Self.default.enabled
        self.allowRefreshTools =
            try c.decodeIfPresent(Bool.self, forKey: .allowRefreshTools) ?? Self.default.allowRefreshTools
        self.allowSkillInstall =
            try c.decodeIfPresent(Bool.self, forKey: .allowSkillInstall) ?? Self.default.allowSkillInstall
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(allowRefreshTools, forKey: .allowRefreshTools)
        try c.encode(allowSkillInstall, forKey: .allowSkillInstall)
    }
}

private struct LossyDisplaySwitch: Decodable {
    let value: Bool?

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(Bool.self)
    }
}
