import AppKit
import Combine
import Foundation
import SystemConfiguration
import VibeBarCore

@MainActor
final class DeviceSyncModel: ObservableObject, DeviceSyncModeling {
    @Published private(set) var sessionRevision: UInt64 = 0
    @Published private(set) var presentation: DeviceSyncPresentation {
        didSet {
            if presentation.official.account != oldValue.official.account { officialAccountRevision &+= 1 }
            if presentation.isMember != oldValue.isMember ||
                presentation.preferences.syncSessions != oldValue.preferences.syncSessions {
                sessionRevision &+= 1
            }
            if presentation.status != oldValue.status {
                let next = DeviceSyncDevice.list(presentation.status)
                if next != devices { devices = next }
            }
            if presentation.status != oldValue.status || presentation.usage != oldValue.usage {
                let next = DeviceSyncDevice.withUsage(devices, presentation.usage)
                if next != devicesWithUsage { devicesWithUsage = next }
            }
            if presentation.ranges != oldValue.ranges || presentation.library != oldValue.library
                || presentation.operation != oldValue.operation || presentation.status != oldValue.status
                || presentation.sharedUsage != oldValue.sharedUsage
                || presentation.stuckUsageQuestions != oldValue.stuckUsageQuestions
                || presentation.lastManualSync != oldValue.lastManualSync {
                deriveSurfaces(libraryChanged: presentation.library != oldValue.library || presentation.status != oldValue.status)
            }
        }
    }
    /// "What syncs", one row per kind of data, derived once per change.
    @Published private(set) var rangeRows: [DeviceSyncRangeRow] = []
    /// The one-line state; `nil` outside a group.
    @Published private(set) var overall: DeviceSyncOverallStatus?
    /// The shared totals' row, machines and notes; `nil` hides all of them.
    @Published private(set) var sharedSurface: SharedUsageSurface?
    /// The one request about them in flight, its question or its failure.
    @Published private(set) var sharedActivity = SharedUsageActivity()
    private var sharedTask: Task<Void, Never>?
    /// Who counted last, for the notice that they left the group.
    private var lastSharedPublisher: SharedUsageSurface.Label?
    /// Settings › Device Sync shows the shared totals' row when it opens.
    @Published var showsSharedRow = false
    /// Skills by name, with their sync state and what can be done.
    @Published private(set) var skillEntries: [String: DeviceSyncLibraryEntry] = [:]
    @Published private(set) var instructionsEntry: DeviceSyncLibraryEntry?
    @Published private(set) var settingEntries: [DeviceSyncLibrarySetting: DeviceSyncLibraryEntry] = [:]
    @Published private(set) var activityRows: [DeviceSyncActivityRow] = []
    /// The newest received settings change, for the settings card's undo.
    @Published private(set) var lastSettingChange: DeviceSyncActivityRow?
    /// Skills from other devices that wait for a first install.
    @Published private(set) var offeredSkills: [DeviceSyncLibraryEntry] = []
    /// A library decision in flight, and the last one that failed.
    @Published private(set) var libraryBusy: DeviceSyncLibraryItemID?
    @Published private(set) var libraryFailure: DeviceSyncLibraryError?
    /// What waits on the person, grouped by kind of data; `attentionCount`
    /// is the number the summary and the sidebar show.
    @Published private(set) var attentionGroups: [DeviceSyncAttentionGroup] = []
    @Published private(set) var attentionCount = 0
    /// The pending list's sheet in Settings › Device Sync. Set by every way
    /// into it: the sidebar indicator, the summary line, a row's notice.
    @Published var showsAttention = false
    /// A skill the Skills page opens the sync details of when it appears.
    @Published var focusedSkill: String?
    /// The AGENTS.md version whose section review the Instructions page
    /// opens when it appears.
    @Published var focusedInstructions: DeviceSyncLibrarySelection?

    private func deriveSurfaces(libraryChanged: Bool) {
        let rows = DeviceSyncRangeRow.rows(presentation, isSyncing: presentation.operation == .syncing)
        if rows != rangeRows { rangeRows = rows }
        let summary = DeviceSyncOverallStatus(presentation, privacyMode: privacyMode)
        if summary != overall { overall = summary }
        let names = DeviceSyncDevice.names(devices)
        let items = presentation.attentionItems
        let groups = DeviceSyncAttentionGroup.groups(items, names: names)
        if groups != attentionGroups { attentionGroups = groups }
        if items.count != attentionCount { attentionCount = items.count }
        if let publisher = sharedSurface?.publisherLabel { lastSharedPublisher = publisher }
        let shared = SharedUsageSurface(presentation, names: names, lastPublisher: lastSharedPublisher)
        if shared != sharedSurface { sharedSurface = shared }
        if let failed = sharedActivity.failed,
           failed.isMoot(in: presentation.sharedUsage, hasUsage: presentation.preferences.syncUsage) {
            setSharedActivity(.init())
        }
        // Pausing, leaving or stopping hides the surface, and the service
        // has dropped its question by then.
        if shared == nil, usageSummary != nil {
            sharedTask?.cancel()
            sharedTask = nil
            setSharedActivity(.init())
        }
        guard libraryChanged else { return }
        let skills = DeviceSyncLibraryEntry.skills(presentation.library, names: names)
        if skills != skillEntries { skillEntries = skills }
        let offered = skills.values.filter { if case .onlyOn = $0.chip { true } else { false } }
            .sorted { DeviceSyncActivityRow.itemName($0.item) < DeviceSyncActivityRow.itemName($1.item) }
        if offered != offeredSkills { offeredSkills = offered }
        let instructionScope = presentation.library.scopes[.instructions]
        let instructions = instructionScope.flatMap { scope -> DeviceSyncLibraryEntry? in
            guard scope.enabled, let item = scope.items.first(where: { $0.id == .instructions }) else { return nil }
            return DeviceSyncLibraryEntry(item: .instructions, source: item, excluded: false, names: names)
        }
        if instructions != instructionsEntry { instructionsEntry = instructions }
        var settings: [DeviceSyncLibrarySetting: DeviceSyncLibraryEntry] = [:]
        if let scope = presentation.library.scopes[.settings], scope.enabled {
            for item in scope.items {
                guard case let .setting(key) = item.id else { continue }
                settings[key] = DeviceSyncLibraryEntry(item: item.id, source: item, excluded: false, names: names)
            }
        }
        if settings != settingEntries { settingEntries = settings }
        let activity = DeviceSyncActivityRow.rows(presentation.library, names: names)
        if activity != activityRows { activityRows = activity }
        let lastSetting = activity.first { if case .setting = $0.item { true } else { false } }
        if lastSetting != lastSettingChange { lastSettingChange = lastSetting }
    }

    /// Runs one library decision; a failure stays on show until the next one.
    func decide(_ entry: DeviceSyncLibraryEntry, _ choice: DeviceSyncLibraryChoice) {
        guard let action = entry.action(choice) else { return }
        runLibrary(action, item: entry.item)
    }

    func runLibrary(_ action: DeviceSyncLibraryAction, item: DeviceSyncLibraryItemID?) {
        guard libraryBusy == nil else { return }
        libraryBusy = item ?? .instructions
        libraryFailure = nil
        Task { [weak self] in
            do { try await self?.performLibrary(action) }
            catch let error as DeviceSyncLibraryError { self?.libraryFailure = error }
            catch is CancellationError {}
            catch { self?.libraryFailure = .unavailable }
            self?.libraryBusy = nil
        }
    }

    // MARK: - Shared totals

    /// Whether the overview may show the group's totals. The shipping policy
    /// builds no service, so the popover then observes nothing more.
    var offersSharedUsage: Bool {
        usageSummary != nil || (DemoMode.isEnabled && presentation.sharedUsage.available)
    }

    private func setSharedActivity(_ next: SharedUsageActivity) {
        if next != sharedActivity { sharedActivity = next }
    }

    /// Runs one request at a time. Turning the totals off and withdrawing a
    /// machine's history never wait for another request; the service cancels
    /// what it was doing.
    func runShared(_ operation: SharedUsageOperation) {
        guard let usageSummary, sharedSurface != nil, sharedActivity.running != operation else { return }
        switch operation {
        case .disable, .stopSharing: break
        default: guard sharedActivity.running == nil else { return }
        }
        sharedTask?.cancel()
        let prompt: SharedUsagePrompt? = if case .confirm = operation { sharedActivity.prompt } else { nil }
        setSharedActivity(.init(running: operation, prompt: prompt))
        sharedTask = Task { [weak self] in
            // An "on" that has not left yet must not follow an "off".
            guard !Task.isCancelled, let result = await self?.send(operation, to: usageSummary) else { return }
            // The state the request left behind arrives before the busy mark
            // goes, so a switch never flips back in between.
            let state = await usageSummary.state
            guard !Task.isCancelled, let self else { return }
            applySummary(state, refreshIfNeeded: true)
            guard !Task.isCancelled else { return }
            sharedTask = nil
            switch SharedUsageStep(result, for: operation, state: state) {
            case .finished: setSharedActivity(.init())
            case let .ask(prompt): setSharedActivity(.init(prompt: prompt))
            case let .refused(reason):
                // A question that ran out is asked again from the start.
                let again: SharedUsageOperation = if case .confirm = operation { .takeOver } else { operation }
                setSharedActivity(.init(failed: .init(again, reason, wasPublisher: state.isPublisher)))
            }
        }
    }

    private func send(_ operation: SharedUsageOperation, to service: UsageSummaryService) async -> SharedUsageResult {
        // A Mac that only follows may read. Taking part is this person's
        // choice, and these requests are it.
        switch operation {
        case .takeOver, .recount, .share:
            guard await service.state.preference != .on else { break }
            let joined = await service.enable()
            guard joined == .completed || joined == .catchingUp, !Task.isCancelled else { return joined }
        default: break
        }
        switch operation {
        case .enable: return await service.enable()
        case .disable: return await service.disable()
        case .takeOver: return await service.takeOver()
        case .recount: return await service.recount()
        case .retry: return await service.retry()
        case let .confirm(id): return await service.confirm(id)
        case let .share(machine):
            return await service.setSharing(workspace: machine.workspace, producer: machine.producer, name: machine.name,
                                            timeZone: TimeZone.current.identifier, enabled: true)
        case let .stopSharing(machine): return await stopSharing(workspace: machine.workspace, producer: machine.producer)
        case let .answer(question, same): return await service.answer(question, sameMachine: same)
        }
    }

    /// Closes the service's question without an answer.
    func cancelSharedPrompt() {
        guard sharedActivity.running == nil, let prompt = sharedActivity.prompt else { return }
        setSharedActivity(.init())
        Task { [usageSummary] in await usageSummary?.cancelConfirmation(prompt.id) }
    }

    /// The group as the views list it, derived once per status change.
    @Published private(set) var devices: [DeviceSyncDevice]
    /// The same without the removed ones whose usage has aged out.
    @Published private(set) var devicesWithUsage: [DeviceSyncDevice]

    private let engine: DeviceSyncEngine?
    private let usage: DeviceSyncUsageService?
    let usageSummary: UsageSummaryService?
    private var summaryUpdates: Task<Void, Never>?
    private var requestedSummary = SharedUsageState.unavailable
    private var costAggregationPending = false
    private var questionClock = SharedUsageQuestionClock()
    private var questionWait: Task<Void, Never>?
    /// This Mac's awake time; a test sets its own.
    var questionTime: () -> Duration = {
        let clock = SuspendingClock(), beginning = clock.now
        return { beginning.duration(to: clock.now) }
    }()
    private var pendingUsageTotals: [String: DeviceUsageTotals]?
    private var lastSummaryRevision: UInt64 = 0
    private let quota: DeviceSyncQuotaService?
    let sessions: DeviceSyncSessionService?
    let transcripts: DeviceSyncTranscriptService?
    private let localSessionIndex: () -> (SessionIndexStore?, UInt64)
    private let localQuota: () -> DeviceSyncQuotaInput
    private let quotaIdentityReady: () -> Bool
    private let resolveQuotaSubjects: (DeviceSyncQuotaService) async -> Void
    /// How this Mac arranges its quota surfaces, published for viewers.
    private let quotaPresentation: () -> SyncQuotaPresentation?
    private let library: DeviceSyncLibraryService?
    private let libraryPreview: (any DeviceSyncLibraryControlling)?
    private let overview: ([ToolType]) -> DeviceSyncCostOverview
    private let previewTranscript: ((String, String, SessionProvider, Duration) async -> DeviceSyncTranscriptResult)?
    private let previewSessions: ((String?, SessionQueryFilter, Int, Int) async throws -> DeviceSyncSessionPage)?
    private let localCost: () -> DeviceSyncLocalCost?
    private let selectedProbes: () -> Set<String>
    private let privacyPauseChanged: (Bool) -> Void
    private let usageConsentChanged: (Bool) -> Void
    private let quotaConsentChanged: (Bool) -> Void
    private let writePreferences: (DeviceSyncPreferences) -> Void
    private let usageChanged: () -> Void
    private let costPaused: () -> Bool
    private let invalidateCost: @MainActor @Sendable () -> Void
    private var usageConsumers = 0
    private var oneShotUsage = false
    private var manualUsage: UUID?
    private let groupComputing: @MainActor @Sendable (Bool) -> Void
    private var nextUsageRefresh: Task<Void, Never>?

    private func scheduleUsageRefresh(_ due: ContinuousClock.Instant?) {
        nextUsageRefresh?.cancel()
        nextUsageRefresh = nil
        guard let due, usageConsumers > 0, !costPaused() else { return }
        nextUsageRefresh = Task { [weak self] in
            do { try await Task.sleep(until: max(due, .now + .milliseconds(250)), clock: .continuous) }
            catch { return }
            guard let self, self.usageConsumers > 0, !self.costPaused() else { return }
            self.requestRefresh()
        }
    }

    func showUsage(_ visible: Bool) {
        usageConsumers = max(0, usageConsumers + (visible ? 1 : -1))
        if visible { demandUsage(oneShot: false) }
        else if usageConsumers == 0 { nextUsageRefresh?.cancel() }
    }

    func demandUsage(force: Bool = false, oneShot: Bool = true) {
        guard !costPaused(), let engine else { return }
        Task { [weak self] in
            guard await engine.readsSharedUsage, let self, !self.costPaused() else { return }
            guard oneShot || self.usageConsumers > 0 else { return }
            if oneShot { self.oneShotUsage = true }
            if force { self.manualUsage = UUID() }
            self.requestRefresh()
        }
    }
    private let forecastActivityChanged: ([ToolType: QuotaActivityContext]) -> Void
    private var lastReportedCost: DeviceSyncCostContribution = .empty
    private var rangeErrors: [DeviceSyncRange: DeviceSyncFailure] = [:]
    private var bootstrapDraft: SyncBootstrapDraft?
    /// The hosted relay. One creation's request id lives from the sheet's
    /// start to its end, and a credential the control plane issued is kept
    /// until the group exists, so a retry never asks for a second one. Both
    /// belong to the sign-in that asked: signing out, or signing in as
    /// someone else or elsewhere, forgets them.
    private let controlPlaneStore: any ControlPlaneCredentialStoring
    private let webAuthenticator: any ControlPlaneWebAuthenticating
    /// Counts every change of the account on show, so a vault read that
    /// started before a sign-in or a sign-out cannot put back what it read.
    private var officialAccountRevision: UInt64 = 0
    private var officialCreation = OfficialRelayCreation() {
        didSet { updateOfficialRegionLock() }
    }

    /// The region menu is a choice only while the region can still change.
    private func updateOfficialRegionLock() {
        let listed = Set(presentation.official.regions.map(\.region.id))
        let fixed = officialCreation.issued != nil || officialCreation.attempt.isBoundElsewhere(listed: listed)
        if presentation.official.regionFixed != fixed { presentation.official.regionFixed = fixed }
    }
    private var recovery: SyncRecoverySession?
    private var operationTask: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var privacyPause: Task<Void, Never>?
    private let quotaConsentChoice = QuotaConsentChoice()
    private var usageWithdrawal: Task<Void, Never>?

    func stopSharing(workspace: UUID, producer: UUID) async -> SharedUsageResult {
        guard let usage else { return .failed("usage_not_member") }
        let result = await usage.stopSharing(workspace: workspace, producer: producer)
        if result == .catchingUp { retryUsageWithdrawals() }
        return result
    }

    private func retryUsageWithdrawals() {
        guard let engine, usageWithdrawal == nil, !stopped else { return }
        usageWithdrawal = Task { [weak self] in
            defer { self?.usageWithdrawal = nil }
            var delay = 5
            while !Task.isCancelled {
                do { try await engine.drainUsageWithdrawals(); return }
                catch {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    delay = min(600, delay * 2)
                }
            }
        }
    }

    private var quotaWithdrawal: Task<Void, Never>?
    private var observations: Task<Void, Never>?
    private var refreshLoop: Task<Void, Never>?
    private var transcriptLoop: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var storedUsage: Task<Void, Never>?
    /// Stored totals are on screen and no refresh has replaced them yet.
    private var showsStoredUsage = false
    /// Tells the cost surfaces to wait for the group's stored totals instead
    /// of showing this Mac's share of them (`beginReadingTotals`).
    private let readingTotals: @MainActor @Sendable (Bool) -> Void
    private var readingLimit: Task<Void, Never>?
    /// Once per launch, and again after a pause: a page that starts syncing
    /// later must not hide figures that are already on show.
    private var hasReadTotals = false
    /// The stored totals are read and only their last step, the cost
    /// service's own, is still to come.
    private var storedCostPending = false
    private var pendingRefresh = false
    private var manualRefreshActive = false
    private var stopped = false
    private var privacyMode = false
    private var lastPresence: SyncJSON?
    /// The error on show came from the background refresh, which may retract it.
    private var refreshFailed = false
    /// Leaving waits for the running operation, and nothing starts in between.
    private var isLeaving = false

    init(engine: DeviceSyncEngine?, usage: DeviceSyncUsageService?, library: DeviceSyncLibraryService? = nil,
         presentation: DeviceSyncPresentation = .init(),
         quota: DeviceSyncQuotaService? = nil,
         sessions: DeviceSyncSessionService? = nil,
         transcripts: DeviceSyncTranscriptService? = nil,
         localSessionIndex: @escaping () -> (SessionIndexStore?, UInt64) = { (nil, 0) },
         overview: @escaping ([ToolType]) -> DeviceSyncCostOverview = { _ in .init(total: .empty, byDevice: [:]) },
         libraryPreview: (any DeviceSyncLibraryControlling)? = nil,
         previewTranscript: ((String, String, SessionProvider, Duration) async -> DeviceSyncTranscriptResult)? = nil,
         previewSessions: ((String?, SessionQueryFilter, Int, Int) async throws -> DeviceSyncSessionPage)? = nil,
         localQuota: @escaping () -> DeviceSyncQuotaInput = { .init() },
         quotaIdentityReady: @escaping () -> Bool = { true },
         resolveQuotaSubjects: @escaping (DeviceSyncQuotaService) async -> Void = { _ in },
         quotaPresentation: @escaping () -> SyncQuotaPresentation? = { nil },
         localCost: @escaping () -> DeviceSyncLocalCost? = { nil },
         selectedProbes: @escaping () -> Set<String> = { [] },
         privacyPauseChanged: @escaping (Bool) -> Void = { _ in },
         usageConsentChanged: @escaping (Bool) -> Void = { _ in },
         quotaConsentChanged: @escaping (Bool) -> Void = { _ in },
         writePreferences: @escaping (DeviceSyncPreferences) -> Void = { _ in },
         usageChanged: @escaping () -> Void = {},
         costPaused: @escaping () -> Bool = { false },
         groupComputing: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
         readingTotals: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
         invalidateCost: @escaping @MainActor @Sendable () -> Void = {},
         forecastActivityChanged: @escaping ([ToolType: QuotaActivityContext]) -> Void = { _ in },
         controlPlaneStore: any ControlPlaneCredentialStoring = ControlPlaneCredentialStore(),
         webAuthenticator: any ControlPlaneWebAuthenticating = ControlPlaneWebAuthenticator(),
         sharedActivity: SharedUsageActivity = .init()) {
        self.engine = engine
        self.controlPlaneStore = controlPlaneStore
        self.webAuthenticator = webAuthenticator
        self.usage = usage
        self.usageSummary = usage?.summary
        self.quota = quota
        self.sessions = sessions
        self.transcripts = transcripts
        self.localSessionIndex = localSessionIndex
        self.localQuota = localQuota
        self.quotaIdentityReady = quotaIdentityReady
        self.resolveQuotaSubjects = resolveQuotaSubjects
        self.quotaPresentation = quotaPresentation
        self.library = library
        self.libraryPreview = libraryPreview
        self.overview = overview
        self.previewSessions = previewSessions
        self.previewTranscript = previewTranscript
        self.presentation = presentation
        let devices = DeviceSyncDevice.list(presentation.status)
        self.devices = devices
        devicesWithUsage = DeviceSyncDevice.withUsage(devices, presentation.usage)
        self.localCost = localCost
        self.selectedProbes = selectedProbes
        self.privacyPauseChanged = privacyPauseChanged
        self.usageConsentChanged = usageConsentChanged
        self.quotaConsentChanged = quotaConsentChanged
        self.writePreferences = writePreferences
        self.usageChanged = usageChanged
        self.costPaused = costPaused
        self.groupComputing = groupComputing
        self.readingTotals = readingTotals
        self.invalidateCost = invalidateCost
        self.forecastActivityChanged = forecastActivityChanged
        if let usageSummary {
            summaryUpdates = Task { [weak self] in
                for await state in await usageSummary.updates() {
                    guard let self, !self.stopped else { return }
                    self.applySummary(state, refreshIfNeeded: true)
                }
            }
        }
        deriveSurfaces(libraryChanged: true)
        self.sharedActivity = sharedActivity
    }

    private func applySummary(_ value: SharedUsageState, refreshIfNeeded: Bool) {
        guard value.revision >= lastSummaryRevision else { return }
        lastSummaryRevision = value.revision
        guard !privacyMode, !costPaused(), !stopped else {
            if presentation.sharedUsage != .unavailable { presentation.sharedUsage = .unavailable }
            return
        }
        // Leaving is provisional. Keep the last visible state until
        // teardown succeeds and reject late snapshots from either source.
        guard !isLeaving, presentation.operation != .leaving else { return }
        let prior = requestedSummary
        requestedSummary = value
        // The service describes the next read. Keep the visible label
        // attached to the numbers until cost aggregation commits them.
        let visible = value.retainingAppliedView(presentation.sharedUsage)
        show(visible)
        if refreshIfNeeded && (prior.basis != value.basis || prior.enabled != value.enabled || prior.generatedAt != value.generatedAt ||
            prior.machines != value.machines || prior.publisher != value.publisher) {
            requestRefresh()
        }
    }

    /// Shows a state, with the questions that have waited too long for data
    /// by then, and comes back when the next one has.
    func show(_ shared: SharedUsageState) {
        let now = questionTime()
        let (stuck, next) = questionClock.stuck(in: shared, now: now)
        var updated = presentation
        updated.sharedUsage = shared
        updated.stuckUsageQuestions = stuck
        if updated != presentation { presentation = updated }
        questionWait?.cancel()
        questionWait = next.map { next in
            Task { [weak self] in
                try? await Task.sleep(for: next - now, clock: .suspending)
                guard !Task.isCancelled, let self, !stopped else { return }
                show(presentation.sharedUsage)
            }
        }
    }

    func didApplyUsageCost(_ contribution: DeviceSyncCostContribution) {
        costAggregationPending = false
        if storedCostPending { endReadingTotals() }
        guard usageSummary != nil, presentation.isMember, !privacyMode, !costPaused(), !stopped, !isLeaving else { return }
        var updated = presentation
        updated.sharedUsage = updated.sharedUsage.applying(contribution)
        if contribution == lastReportedCost, let pendingUsageTotals {
            updated.usage = pendingUsageTotals
            self.pendingUsageTotals = nil
        }
        if updated != presentation { presentation = updated }
    }

    /// The name in System Settings. Not `Host.current()`, which may wait on
    /// name resolution, and this model lives on the main actor.
    static let computerName: String = {
        if DemoMode.isEnabled { return "Studio Mac" }
        let raw = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        let scalars = raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }
        let name = String(String(String.UnicodeScalarView(scalars)).prefix(60))
        return name.isEmpty ? "Mac" : name
    }()

    var isRunning: Bool { startup != nil || refreshLoop != nil || operationTask != nil }

    func syncPageOpened() {
        guard !privacyMode, !stopped, !isLeaving, presentation.operation != .leaving else { return }
        startWhenConfigured()
        if refreshLoop != nil { Task { await engine?.poke() } }
    }

    func hasQuotaWorkspaceMembership() async -> Bool {
        await engine?.hasQuotaWorkspaceMembership == true
    }

    func startWhenConfigured() {
        guard let engine, !privacyMode, !stopped, startup == nil, refreshLoop == nil else { return }
        beginReadingTotals()
        startup = Task { [weak self] in
            defer {
                self?.startup = nil
                if self?.storedCostPending == false { self?.endReadingTotals() }
            }
            guard await engine.hasStoredState(), await !engine.pollingTerminated, !Task.isCancelled, let self else { return }
            do {
                // A creation stored before the last launch ended, or before
                // its sheet closed, is finished by the loop started here
                // with the keys it was made with. A vault that cannot be
                // read now is `start()`'s to report, not this question's.
                if case let .finish(group) = DeviceSyncFirstMacStart(unfinished: (try? await engine.unfinishedBootstrap()) ?? nil) {
                    presentation.finishing = group
                }
                try Task.checkCancellation()
                guard !privacyMode, !stopped, !isLeaving, presentation.operation != .leaving else { return }
                await showStoredUsage(engine)
                if !storedCostPending { endReadingTotals() }
                try Task.checkCancellation()
                guard !privacyMode, !stopped, !isLeaving, presentation.operation != .leaving else { return }
                _ = try await engine.start()
                try Task.checkCancellation()
                let state = await engine.snapshot
                if state.local == .notConfigured, presentation.finishing == nil { await engine.stop(); return }
                let verification = try? await engine.pendingJoinVerification()
                try Task.checkCancellation()
                presentation.verification = verification
                activate(engine)
                retryUsageWithdrawals()
                await settleFinishing(engine)
            } catch {
                guard !Task.isCancelled else { return }
                let verification = try? await engine.pendingJoinVerification()
                if !Task.isCancelled {
                    let status = await engine.snapshot
                    guard !Task.isCancelled else { return }
                    presentation.recordStartupFailure(error, status: status, verification: verification)
                    updateStoredUsage(ended: true)
                }
            }
        }
    }

    /// Reading the stored totals takes seconds on a large group. It ends when
    /// they are on show, when there are none, when they cannot be read, and in
    /// any case after the limit: figures never stay hidden for good.
    private func beginReadingTotals() {
        guard !hasReadTotals, readingLimit == nil, usage != nil, usageSummary != nil,
              presentation.preferences.syncUsage, !costPaused() else { return }
        hasReadTotals = true
        readingTotals(true)
        readingLimit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            self?.endReadingTotals()
        }
    }

    private func endReadingTotals() {
        storedCostPending = false
        guard let readingLimit else { return }
        readingLimit.cancel()
        self.readingLimit = nil
        readingTotals(false)
    }

    /// The group's last totals, from this Mac's own database. Everything after
    /// this waits for the relay, and until then the Overview would show this
    /// Mac's share of the group as if it were all of it.
    private func showStoredUsage(_ engine: DeviceSyncEngine) async {
        guard let usage, let usageSummary, presentation.preferences.syncUsage, !costPaused() else { return }
        // `start()` reports whatever keeps the membership from being read.
        guard (try? await engine.restoreFromDisk()) != nil, await usageSummary.restoreReading() else { return }
        let status = await engine.snapshot
        let shared = await usageSummary.state
        guard !Task.isCancelled, !privacyMode, !stopped, !isLeaving else { return }
        if presentation.status != status { presentation.status = status }
        applySummary(shared, refreshIfNeeded: false)
        showsStoredUsage = true
        do {
            try await usage.mergeVisibleUsage(preferences: presentation.preferences, demand: false)
            try await reportUsage(usage)
            storedCostPending = costAggregationPending
        } catch { /* The first refresh reads again and reports for itself. */ }
    }

    /// The refresh loop starts only once `start()` returns, which can take as
    /// long as the relay does. What the person switches off, or a start that
    /// ends for good, must reach the stored totals before that.
    private func updateStoredUsage(ended: Bool = false) {
        guard showsStoredUsage, refreshLoop == nil, let usage else { return }
        if ended { showsStoredUsage = false }
        let prior = storedUsage
        storedUsage = Task { [weak self] in
            await prior?.value
            guard let self, !Task.isCancelled, !privacyMode, !stopped else { return }
            do {
                if ended || !presentation.preferences.syncUsage {
                    await usage.detach(usageSyncOff: !ended && !costPaused())
                } else {
                    try await usage.mergeVisibleUsage(preferences: presentation.preferences, demand: false)
                }
                try Task.checkCancellation()
                try await reportUsage(usage)
            } catch { /* As above. */ }
        }
    }

    func apply(preferences: DeviceSyncPreferences, privacyMode: Bool) {
        let previousPrivacy = self.privacyMode
        self.privacyMode = privacyMode
        if privacyMode || !preferences.syncUsage { endReadingTotals() }
        privacyPauseChanged(privacyMode)
        if previousPrivacy != privacyMode { sessionRevision &+= 1 }
        defer { if previousPrivacy != privacyMode { deriveSurfaces(libraryChanged: false) } }
        if preferences != presentation.preferences {
            let previousPreferences = presentation.preferences
            let costScopeChanged = preferences.excludedCostDevices != presentation.preferences.excludedCostDevices
                || preferences.excludedLegacyDevices != presentation.preferences.excludedLegacyDevices
            usageConsentChanged(preferences.syncUsage)
            quotaConsentChanged(preferences.includeQuotaAmounts)
            presentation.preferences = preferences
            if previousPreferences.quotaAmountsConsent != preferences.quotaAmountsConsent {
                _ = quotaConsentChoice.begin()
            }
            if previousPreferences.includeQuotaAmounts && !preferences.includeQuotaAmounts
                || privacyMode && previousPreferences.syncQuota && !preferences.syncQuota {
                scheduleQuotaWithdrawal(force: true)
            }
            if !preferences.syncQuota { presentation.quota = .init() }
            if !preferences.syncUsage || !preferences.syncQuota { forecastActivityChanged([:]) }
            for range in presentation.ranges.keys {
                presentation.ranges[range]?.enabled = preferences.isEnabled(range)
            }
            if preferences.shareTranscripts != previousPreferences.shareTranscripts
                || preferences.prepushTranscripts != previousPreferences.prepushTranscripts
                || preferences.excludedDirectories != previousPreferences.excludedDirectories {
                scheduleTranscripts()
            }
            if costScopeChanged || previousPreferences.syncUsage != preferences.syncUsage { usageChanged() }
            if previousPreferences.syncUsage != preferences.syncUsage || previousPreferences.syncQuota != preferences.syncQuota
                || previousPreferences.quotaAmountsConsent != preferences.quotaAmountsConsent
                || previousPreferences.syncSessions != preferences.syncSessions
                || previousPreferences.library != preferences.library
                || previousPreferences.shareTranscripts != preferences.shareTranscripts
                || previousPreferences.excludedDirectories != preferences.excludedDirectories {
                refreshTask?.cancel()
                if presentation.operation == .syncing { operationTask?.cancel() }
            }
            requestRefresh()
        }
        guard previousPrivacy != privacyMode else { return }
        if privacyMode {
            presentation.sharedUsage = .unavailable
            presentation.quota = .init()
            forecastActivityChanged([:])
            updateLibrary(.init())
            let prior = privacyPause
            privacyPause = Task { [weak self] in
                await prior?.value
                await self?.pause()
                // Finish a withdrawal interrupted before this paused launch.
                self?.retryUsageWithdrawals()
                self?.scheduleQuotaWithdrawal(force: false)
            }
        } else {
            quotaWithdrawal?.cancel()
            Task { [weak self] in
                guard let self else { return }
                await privacyPause?.value
                startWhenConfigured()
            }
        }
    }

    func perform(_ action: DeviceSyncAction) {
        // A demo shows the states it was given; it starts nothing.
        guard !DemoMode.isEnabled else { return }
        // Signing out needs no engine: the token is forgotten here even
        // when syncing is paused or stopped. It waits its turn only behind
        // an operation already running, when its buttons are disabled.
        if case let .officialSignOut(controlPlane) = action { signOutOfficial(controlPlane); return }
        guard let engine, !privacyMode, !stopped else { presentation.error = .disabled; return }
        guard operationTask == nil, !isLeaving else { return }
        presentation.operation = action.operation
        presentation.error = nil
        presentation.official.failure = nil
        refreshFailed = false
        operationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                presentation.operation = nil
                operationTask = nil
                if case .leave = action, usageSummary != nil, presentation.isMember { requestRefresh() }
            }
            do { try await run(action, engine: engine) }
            catch is CancellationError {}
            catch ControlPlaneError.signInCancelled {}
            catch let error as ControlPlaneError { if !Task.isCancelled { presentation.official.failure = error } }
            catch { if !Task.isCancelled { presentation.error = DeviceSyncFailure(error) } }
        }
    }

    func cancelOperation() { operationTask?.cancel() }

    func closeFlow() {
        guard !DemoMode.isEnabled else { return }
        operationTask?.cancel()
        bootstrapDraft = nil
        recovery = nil
        officialCreation.forget()
        var next = presentation
        next.bootstrap = nil
        next.official = DeviceSyncOfficialState(account: next.official.account)
        next.invitation = nil
        next.joinRequest = nil
        // A pending join also displays its check number on the Settings
        // resume card. Completion and abandoning the join clear it.
        if next.isMember { next.verification = nil }
        next.recoveryDevices = nil
        next.error = nil
        if next != presentation { presentation = next }
    }

    func leave() {
        guard !DemoMode.isEnabled, !isLeaving else { return }
        isLeaving = true
        let starting = startup
        starting?.cancel()
        let running = operationTask
        running?.cancel()
        Task {
            await running?.value
            await starting?.value
            isLeaving = false
            perform(.leave)
        }
    }

    func abandonEnrollment() {
        guard !presentation.isMember else { return }
        leave()
    }

    func setDevice(_ id: String, includedInCostTotal: Bool) {
        var next = presentation.preferences
        if includedInCostTotal { next.excludedCostDevices.remove(id) }
        else { next.excludedCostDevices.insert(id) }
        setPreferences(next)
    }

    func setDevice(_ id: String, includeLegacyHistory: Bool) {
        var next = presentation.preferences
        if includeLegacyHistory { next.excludedLegacyDevices.remove(id) }
        else { next.excludedLegacyDevices.insert(id) }
        setPreferences(next)
    }

    func setExcludedDirectories(_ paths: [String]) {
        var next = presentation.preferences
        next.excludedDirectories = paths
        setPreferences(next)
    }

    func setRange(_ range: DeviceSyncRange, enabled: Bool) {
        var next = presentation.preferences
        next.setEnabled(enabled, for: range)
        setPreferences(next)
    }

    func setPrepushTranscripts(_ enabled: Bool) {
        var next = presentation.preferences
        next.prepushTranscripts = enabled
        setPreferences(next)
    }

    var quotaAmountsConsent: QuotaAmountsConsent { presentation.preferences.quotaAmountsConsent }

    var shouldPromptForQuotaAmounts: Bool {
        let localPublisher = presentation.status.details.contains { $0.isLocal && $0.role == .full && $0.state != .revoked }
        return presentation.preferences.shouldPromptForQuotaAmounts(isSyncingQuota: localPublisher, privacyMode: privacyMode)
    }

    func agreeToQuotaAmounts() async {
        let choice = quotaConsentChoice.begin()
        await quotaConsentChoice.agree(choice, after: quotaWithdrawal) {
            guard !stopped else { return }
            var next = presentation.preferences
            next.quotaAmountsConsent = .agreed
            setPreferences(next)
        }
    }

    func declineQuotaAmounts() {
        _ = quotaConsentChoice.begin()
        var next = presentation.preferences
        next.quotaAmountsConsent = .declined
        setPreferences(next)
    }

    private func scheduleQuotaWithdrawal(force: Bool) {
        guard let engine, !stopped else { return }
        let prior = quotaWithdrawal
        prior?.cancel()
        let pause = privacyPause
        quotaWithdrawal = Task { [weak self] in
            await prior?.value
            if force { await pause?.value }
            guard let self, !stopped, !Task.isCancelled else { return }
            do {
                if privacyMode {
                    try await engine.retryPausedQuotaWithdrawal(force: force)
                } else if force {
                    try await engine.withdrawQuotaAmounts(force: force)
                }
                try Task.checkCancellation()
                requestRefresh()
            } catch is CancellationError {
                return
            } catch {
                rangeErrors[.quota] = DeviceSyncFailure(error)
            }
            if !privacyMode, !stopped, !Task.isCancelled { await engine.poke() }
        }
    }

    private func setPreferences(_ preferences: DeviceSyncPreferences) {
        guard presentation.preferences != preferences else { return }
        apply(preferences: preferences, privacyMode: privacyMode)
        writePreferences(preferences)
    }

    func stop() async {
        presentation.sharedUsage = .unavailable
        summaryUpdates?.cancel()
        stopped = true
        endReadingTotals()
        quotaWithdrawal?.cancel()
        usageWithdrawal?.cancel()
        await usageWithdrawal?.value
        await quotaWithdrawal?.value
        await privacyPause?.value
        await pause()
    }

    private func pause() async {
        endReadingTotals()
        hasReadTotals = false
        presentation.sharedUsage = .unavailable
        pendingUsageTotals = nil
        costAggregationPending = false
        requestedSummary = .unavailable
        await usageSummary?.suspend()
        await engine?.closeUsageAuthorityReads()
        let tasks = [operationTask, startup, observations, refreshLoop, refreshTask, transcriptLoop, storedUsage]
        for task in tasks { task?.cancel() }
        for task in tasks { await task?.value }
        storedUsage = nil
        showsStoredUsage = false
        observations = nil
        refreshLoop = nil
        transcriptLoop = nil
        refreshTask = nil
        pendingRefresh = false
        lastPresence = nil
        await library?.suspend()
        await quota?.detach()
        await sessions?.detach()
        await transcripts?.detach()
        await usage?.detach()
        await engine?.stop()
        presentation.usage = [:]
        presentation.quota = .init()
        forecastActivityChanged([:])
        updateLibrary(.init())
        rangeErrors = [:]
        presentation.ranges = DeviceSyncPresentation(preferences: presentation.preferences).ranges
        if lastReportedCost != .empty {
            lastReportedCost = .empty
            usageChanged()
        }
    }

    private func run(_ action: DeviceSyncAction, engine: DeviceSyncEngine) async throws {
        switch action {
        case .prepareWorkspace:
            // A creation already stored is finished, never made again: no
            // new keys, no second request, no other recovery key to save.
            if case let .finish(group) = DeviceSyncFirstMacStart(unfinished: try await engine.unfinishedBootstrap()) {
                beginFinishing(group)
                return
            }
            let draft = try await engine.prepareBootstrap()
            try Task.checkCancellation()
            bootstrapDraft = draft
            officialCreation.forget()
            presentation.bootstrap = DeviceSyncBootstrapInfo(signingPublicKey: draft.signingPublicKey,
                agreementPublicKey: draft.agreementPublicKey, recoveryCode: draft.recoveryCode)
        case let .createWorkspace(credential, origin, confirmed):
            guard let bootstrapDraft else { throw DeviceSyncFailure.invalidInput }
            do {
                try await engine.bootstrap(bootstrapDraft, credential: credential, origin: origin, recoverySaved: confirmed,
                                           collections: DeviceSyncEngine.currentCollections.union(["device", "usage"]))
            } catch {
                let creating = DeviceSyncFinishingGroup(group: credential.workspace, relay: origin.url.absoluteString)
                if await finishStoredCreation(engine, creating: creating) { return }
                throw error
            }
            self.bootstrapDraft = nil
            presentation.bootstrap = nil
            try await startMember(engine)
        case .invite:
            presentation.joinRequest = nil
            let invitation = try await engine.announcePairing()
            try Task.checkCancellation()
            presentation.invitation = invitation
        case .resumeInvitation:
            let invitation = try await engine.resumePairingAnnouncement()
            try Task.checkCancellation()
            presentation.invitation = invitation
        case let .waitForJoiner(invitation):
            let request = try await awaitingRelay { try await engine.pairingRequest(code: invitation) }
            try Task.checkCancellation()
            presentation.joinRequest = request
        case let .approve(invitation, verification):
            guard verification.utf8.count == 6, verification.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw DeviceSyncFailure.invalidInput
            }
            _ = try await engine.approvePairing(code: invitation, matchingCheck: verification)
            presentation.joinRequest = nil
            presentation.invitation = nil
        case let .join(invitation, name):
            presentation.verification = try await engine.join(code: invitation, name: name)
        case .waitForApproval:
            if !(await engine.snapshot.details.contains(where: \.isLocal)) {
                try await awaitingRelay { try await engine.completeJoin() }
            }
            presentation.verification = nil
            try await startMember(engine)
        case let .remove(device):
            try await engine.revoke(device: device)
            try await engine.pull()
            requestRefresh()
        case .leave:
            refreshTask?.cancel()
            await refreshTask?.value
            transcriptLoop?.cancel()
            await transcriptLoop?.value
            transcriptLoop = nil
            await transcripts?.detach()
            await library?.suspend()
            // The roster of the group being left went out: whatever request
            // id is still kept for it has done its work. A group left before
            // that keeps it, so it is re-issued under the same id.
            if let group = await Task(operation: { (try? await engine.publishedGroup()) ?? nil }).value {
                await forgetOfficialCreation(of: group)
            }
            let outcome = try await engine.leave()
            observations?.cancel()
            refreshLoop?.cancel()
            observations = nil
            refreshLoop = nil
            lastPresence = nil
            bootstrapDraft = nil
            recovery = nil
            await quota?.detach()
            await sessions?.detach()
            await usage?.detach()
            endReadingTotals()
            // The sign-in is not the group's: leaving keeps it on show.
            var next = DeviceSyncPresentation(preferences: presentation.preferences)
            next.official = DeviceSyncOfficialState(account: presentation.official.account)
            presentation = next
            forecastActivityChanged([:])
            presentation.keyRemovalDeferred = outcome == .keyRemovalDeferred
            pendingUsageTotals = nil
            costAggregationPending = false
            requestedSummary = .unavailable
            lastReportedCost = .empty
            rangeErrors = [:]
            usageChanged()
        case let .prepareRecovery(code, workspace, origin):
            let result = try await engine.prepareRecovery(code: code, workspace: workspace, origin: origin)
            try Task.checkCancellation()
            recovery = result
            presentation.recoveryDevices = result.activeDevices
        case let .recover(keeping):
            guard let recovery else { throw DeviceSyncFailure.invalidInput }
            try await engine.completeRecovery(recovery, keeping: keeping)
            self.recovery = nil
            presentation.recoveryDevices = nil
            try await startMember(engine)
        case .syncNow:
            guard await !engine.pollingTerminated else { return }
            startWhenConfigured()
            await startup?.value
            try Task.checkCancellation()
            guard await !engine.pollingTerminated, refreshLoop != nil else { return }
            try await engine.pull()
            // Reserve the next refresh before waiting. A pending tick
            // must not start another merge between the wait and the pull's
            // forced projection. Keep the ordinary gate-off path unchanged.
            let exclusive = await engine.readsSharedUsage
            if exclusive { manualRefreshActive = true }
            defer {
                if exclusive {
                    manualRefreshActive = false
                    if pendingRefresh {
                        pendingRefresh = false
                        if !isLeaving { requestRefresh() }
                    }
                }
            }
            if exclusive {
                if let running = refreshTask {
                    // Cancellation ends the manual wait immediately. The
                    // existing refresh still owns its own teardown.
                    let (completion, signal) = AsyncStream<Void>.makeStream()
                    Task {
                        await running.value
                        signal.finish()
                    }
                    _ = await completion.first { _ in true }
                }
                try Task.checkCancellation()
                guard refreshLoop != nil, !privacyMode, !stopped, !isLeaving else { return }
                oneShotUsage = true
                manualUsage = UUID()
            }
            try await refresh()
            presentation.lastManualSync = Date()
        case let .officialSignIn(controlPlane):
            let account = officialAccount(controlPlane)
            let session = try await account.signIn(using: webAuthenticator)
            try Task.checkCancellation()
            presentation.official.account = session.handle
            // Another account or control plane starts this creation afresh;
            // the same account resumes what it left unfinished there.
            officialCreation.bind(to: .init(origin: controlPlane, session: session), restoring: session.pendingCreation)
            // The web sheet is closed; what is left is listing and timing.
            presentation.operation = .loadingRegions
            let previous = presentation.preferences.controlPlaneOrigin
            if controlPlane != previous {
                var next = presentation.preferences
                next.controlPlane = controlPlane == .default ? nil : controlPlane.text
                setPreferences(next)
                // Nothing reads the previous control plane's token any more.
                // Delete it here first, awaited — local and quick — so a
                // sign-in made there later never meets a deletion still on
                // its way; then revoke the token it held there (best effort,
                // never in Privacy Mode), not awaited, so an unreachable old
                // control plane cannot hold up the regions of the new one,
                // and without touching the vault again.
                let replaced = officialAccount(previous)
                let token = await Task.detached { try? replaced.forgetLocally() }.value
                if !privacyMode, let token { Task.detached { await replaced.revoke(token) } }
            }
            try await loadRegions(account.client)
        case .officialSignOut:
            // Handled before the engine guard in `perform`.
            break
        case let .officialRegions(controlPlane):
            // A kept sign-in resumes the creation it left unfinished, so the
            // region lock shows before anything is sent.
            _ = await bindOfficialCreation(controlPlane)
            try Task.checkCancellation()
            try await loadRegions(officialAccount(controlPlane).client)
        case let .officialCreate(controlPlane, region, saved, restart):
            try await createOnOfficialRelay(controlPlane, region: region, recoverySaved: saved, restart: restart, engine: engine)
        }
    }

    func selectOfficialRegion(_ id: String) {
        guard presentation.official.regions.contains(where: { $0.region.id == id }),
              presentation.official.selectedRegion != id else { return }
        presentation.official.selectedRegion = id
    }

    private func officialAccount(_ origin: ControlPlaneOrigin) -> ControlPlaneAccount {
        ControlPlaneAccount(client: ControlPlaneClient(origin: origin), store: controlPlaneStore)
    }

    /// Reads the sign-in kept for `controlPlane` off the main actor and ties
    /// the creation to it, resuming the attempt it left unfinished there.
    private func bindOfficialCreation(_ controlPlane: ControlPlaneOrigin) async -> ControlPlaneSession? {
        let store = controlPlaneStore
        guard let session = await Task.detached(operation: { try? store.read(controlPlane) }).value else { return nil }
        officialCreation.bind(to: .init(origin: controlPlane, session: session), restoring: session.pendingCreation)
        return session
    }

    /// Keeps the unfinished attempt's later state (a bound node, the
    /// server's retry deadline) in the control plane's vault entry, off the
    /// main actor; nil removes it. Best effort: the id itself was kept before
    /// it was first sent (`OfficialRelayProvisioner.provision(keeping:in:…)`),
    /// so a vault that refuses here only loses the newer detail.
    private func recordOfficialCreation(_ pending: OfficialRelayPendingCreation?, stored: inout OfficialRelayPendingCreation?,
                                        account: ControlPlaneAccount, token: String) async {
        guard pending != stored else { return }
        let written = await Task.detached { (try? account.recordPendingCreation(pending, token: token)) ?? false }.value
        if written { stored = pending }
    }

    /// Deletes the vault entry; revokes it on the control plane only outside
    /// Privacy Mode. The account stays on show when the vault kept the
    /// token, with the generic failure. The Keychain calls run off the main
    /// actor.
    private func signOutOfficial(_ controlPlane: ControlPlaneOrigin) {
        guard operationTask == nil, !isLeaving else { return }
        presentation.operation = .signingOut
        presentation.official.failure = nil
        let account = officialAccount(controlPlane)
        let revoke = !privacyMode
        operationTask = Task { [weak self] in
            let deleted = await Task.detached { () -> Bool in
                do { try await account.signOut(revoke: revoke); return true } catch { return false }
            }.value
            guard let self else { return }
            // Nothing issued for this sign-in outlives it.
            officialCreation.forget()
            if deleted { presentation.official = DeviceSyncOfficialState() }
            else { presentation.official.failure = .keychain }
            presentation.operation = nil
            operationTask = nil
        }
    }

    /// Reads which account is signed in, off the main actor; the vault is
    /// local, nothing goes over the network.
    func refreshOfficialAccount() {
        guard !DemoMode.isEnabled else { return }
        let store = controlPlaneStore
        let origin = presentation.preferences.controlPlaneOrigin
        let revision = officialAccountRevision
        Task { [weak self] in
            let handle = await Task.detached { try? store.read(origin)?.handle }.value
            guard let self, officialAccountRevision == revision, presentation.official.account != handle else { return }
            presentation.official.account = handle
        }
    }

    /// Lists the regions, then times each relay in parallel off the main
    /// actor, keeping a region the person already picked.
    private func loadRegions(_ client: ControlPlaneClient) async throws {
        let regions = try await client.regions()
        try Task.checkCancellation()
        guard !regions.isEmpty else { throw ControlPlaneError.noRegions }
        presentation.official.regions = regions.map { RelayRegionTiming(region: $0, latency: nil) }
        presentation.official.measuring = true
        defer { presentation.official.measuring = false }
        let timings = await RelayRegionLatency.measure(regions)
        try Task.checkCancellation()
        presentation.official.regions = timings
        if let bound = officialCreation.attempt.boundRegion, timings.contains(where: { $0.region.id == bound }) {
            // A resumed id the server bound to a listed node goes there.
            presentation.official.selectedRegion = bound
        } else if presentation.official.selectedRegion.map({ id in !timings.contains { $0.region.id == id } }) ?? true {
            presentation.official.selectedRegion = RelayRegionLatency.preferred(timings)?.id
        }
        updateOfficialRegionLock()
    }

    private func createOnOfficialRelay(_ controlPlane: ControlPlaneOrigin, region: String?, recoverySaved: Bool,
                                       restart: DeviceSyncOfficialRestart?, engine: DeviceSyncEngine) async throws {
        guard let bootstrapDraft else { throw DeviceSyncFailure.invalidInput }
        // The recovery key is confirmed before anything is created anywhere.
        guard recoverySaved else { throw DeviceSyncFailure.recoveryNotConfirmed }
        presentation.official.decision = nil
        let account = officialAccount(controlPlane)
        // What an earlier sign-in started is not this one's to continue; the
        // same sign-in resumes what a closed sheet left.
        guard let session = await bindOfficialCreation(controlPlane) else {
            presentation.official.account = nil
            throw ControlPlaneError.unauthorized
        }
        try Task.checkCancellation()
        var stored = session.pendingCreation
        if officialCreation.issued == nil {
            var attempt = officialCreation.attempt
            switch restart {
            case .newAttempt: attempt.startNewAttempt()
            case .anotherGroup: attempt.startNewAttempt(createNew: true)
            case nil: attempt.resumeManually()
            }
            // The id outlives a closed sheet: kept before it is first sent,
            // replaced by a new attempt's. Not kept means not sent.
            officialCreation.attempt = attempt
            let keeping = officialCreation.pending
            let listed = Set(presentation.official.regions.map(\.region.id))
            // A Retry pressed before the server's Retry-After waits for it;
            // the sheet says until when, and Cancel stops the wait.
            let early = attempt.wait()
            if early > .zero {
                presentation.official.waitingUntil = Date().addingTimeInterval(early / .seconds(1))
            }
            // The line about waiting goes when the wait does, not when the
            // request that follows it returns.
            let waitShown = Task { [weak self] in
                guard early > .zero, (try? await Task.sleep(for: early)) != nil else { return }
                self?.presentation.official.waitingUntil = nil
            }
            defer { waitShown.cancel(); presentation.official.waitingUntil = nil }
            let outcome: OfficialRelayProvisionOutcome
            do {
                outcome = try await OfficialRelayProvisioner(client: account.client).provision(
                    keeping: keeping, in: account,
                    token: session.token, signing: bootstrapDraft.signingPublicKey,
                    agreement: bootstrapDraft.agreementPublicKey,
                    region: attempt.region(for: region, listed: listed), attempt: &attempt)
            } catch ControlPlaneError.unauthorized {
                // The vault no longer holds this sign-in: nothing was sent.
                officialCreation.attempt = attempt
                presentation.official.account = nil
                throw ControlPlaneError.unauthorized
            } catch {
                // A refused vault write (`.keychain`) sent nothing either;
                // the attempt stays, so Create tries the write again.
                officialCreation.attempt = attempt
                throw error
            }
            stored = keeping
            officialCreation.attempt = attempt
            // A node the server bound the id to is kept with it.
            await recordOfficialCreation(officialCreation.pending, stored: &stored, account: account, token: session.token)
            try Task.checkCancellation()
            switch outcome {
            case let .provisioned(value):
                officialCreation.issued = value
                // The group goes into the record beside its id, so a
                // creation the engine finishes later (after a relaunch or a
                // closed sheet) still clears the id once it is a member.
                await recordOfficialCreation(officialCreation.pending, stored: &stored, account: account, token: session.token)
            case .needsSignIn:
                await Task.detached { account.forget() }.value
                presentation.official.account = nil
                throw ControlPlaneError.unauthorized
            case .confirmNewAttempt:
                presentation.official.decision = .newAttempt
                throw ControlPlaneError.pendingReconciliation
            case let .workspaceExists(list):
                presentation.official.decision = .workspaceExists
                throw ControlPlaneError.workspaceExists(list)
            case let .failed(error):
                switch error {
                case let .regionMismatch(id) where listed.contains(id):
                    // The id is bound to the region the server names: choose
                    // it, and Create Group sends the same id there. An
                    // unlisted one is sent without a region instead.
                    presentation.official.selectedRegion = id
                case .unknownRegion:
                    // The list changed under the sheet: read it again.
                    do { try await loadRegions(account.client) }
                    catch is CancellationError { throw CancellationError() }
                    catch {}
                default: break
                }
                throw error
            }
        }
        guard let issued = officialCreation.issued else { return }
        // A group the relay's operator paused before its roster went out is
        // not an error: the credential and the roster stay stored, and the
        // engine finishes it by itself once the group is resumed.
        let result: SyncBootstrapOutcome
        do {
            result = try await engine.bootstrapAndStart(
                bootstrapDraft, credential: issued.credential, origin: issued.relay, recoverySaved: recoverySaved,
                collections: DeviceSyncEngine.currentCollections.union(["device", "usage"]))
        } catch {
            // Stored, then the roster could not go out (an ordinary network
            // failure), or it went out and only the catch-up after it
            // failed: the engine finishes it, so nothing asks again.
            let creating = DeviceSyncFinishingGroup(group: issued.credential.workspace,
                                                    relay: issued.relay.url.absoluteString)
            if await finishStoredCreation(engine, creating: creating) { return }
            throw error
        }
        // The roster is published: the id has done its work. A paused group
        // keeps it until its roster goes out, so a group left before then
        // is re-issued under the same id rather than made again; it is
        // cleared once this Mac is a member (`settleFinishing`).
        if result == .created {
            await recordOfficialCreation(nil, stored: &stored, account: account, token: session.token)
        } else {
            presentation.finishing = DeviceSyncFinishingGroup(group: issued.credential.workspace,
                                                              relay: issued.relay.url.absoluteString)
        }
        officialCreation.forget()
        self.bootstrapDraft = nil
        presentation.official.created = DeviceSyncCreatedGroup(group: issued.credential.workspace,
                                                               relay: issued.relay.url.absoluteString,
                                                               paused: result == .suspended)
        presentation.bootstrap = nil
        try await startMember(engine)
    }

    private func awaitingRelay<Value>(_ operation: () async throws -> Value) async throws -> Value {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(600))
        while clock.now < deadline {
            try Task.checkCancellation()
            do { return try await operation() }
            catch SyncRelayError.notFound {}
            catch SyncRelayError.joinMissing {}
            try await clock.sleep(for: .seconds(2))
        }
        throw DeviceSyncFailure.invitationExpired
    }

    /// After the creation of `creating` failed: when its credential and
    /// signed roster were stored before it did, or the roster even went out
    /// and only the catch-up after it failed, the sheet shows the group
    /// being finished and the engine's loop finishes it by itself. Asked
    /// outside the operation's cancellation, so a sheet closing at that
    /// moment cannot leave the stored creation idle. Returns whether it
    /// took over.
    private func finishStoredCreation(_ engine: DeviceSyncEngine, creating: DeviceSyncFinishingGroup) async -> Bool {
        let (unfinished, published) = await Task {
            ((try? await engine.unfinishedBootstrap()) ?? nil, (try? await engine.publishedGroup()) ?? nil)
        }.value
        guard case let .finish(group) = DeviceSyncFirstMacStart(unfinished: unfinished, published: published,
                                                                creating: creating) else { return false }
        beginFinishing(group)
        return true
    }

    /// Nothing of the sheet's own draft is needed any more: the engine holds
    /// the keys, the credential and the signed roster. Its loop runs outside
    /// any sheet operation (`startWhenConfigured`), so closing the sheet does
    /// not stop it.
    private func beginFinishing(_ group: DeviceSyncFinishingGroup) {
        presentation.finishing = group
        bootstrapDraft = nil
        presentation.bootstrap = nil
        officialCreation.forget()
        startWhenConfigured()
    }

    /// The engine published the stored roster: this Mac is a member of the
    /// group it was finishing. The request id a hosted-relay creation kept
    /// for that group has done its work and is cleared, off the main actor.
    /// A group still paused stays paused in the sheet all the same: that is
    /// `DeviceSyncCreatedOutcome`'s to say, from the engine's state.
    private func settleFinishing(_ engine: DeviceSyncEngine) async {
        guard let group = presentation.finishing, await engine.membership() != nil else { return }
        let state = await engine.snapshot
        guard state.details.contains(where: \.isLocal), presentation.finishing == group else { return }
        presentation.status = state
        presentation.finishing = nil
        await forgetOfficialCreation(of: group.group)
    }

    /// Removes the hosted-relay request id kept for `group`, whose roster
    /// this Mac published, off the main actor. Best effort; asked again
    /// before leaving that group, so an id whose removal failed here cannot
    /// be resumed by the next creation.
    private func forgetOfficialCreation(of group: String) async {
        let account = officialAccount(presentation.preferences.controlPlaneOrigin)
        await Task.detached { try? account.forgetCreation(of: group) }.value
    }

    private func startMember(_ engine: DeviceSyncEngine) async throws {
        _ = try await engine.start()
        // Before the operation ends, so a sheet deciding between "ready"
        // and "paused" reads the engine's state, not the one before it.
        presentation.status = await engine.snapshot
        activate(engine)
        requestRefresh()
    }

    private func activate(_ engine: DeviceSyncEngine) {
        guard observations == nil, !privacyMode, !stopped else { return }
        observations = Task { [weak self] in
            for await state in await engine.states() {
                guard let self, !Task.isCancelled else { return }
                if presentation.status != state {
                    presentation.status = state
                    requestRefresh()
                }
                if presentation.finishing != nil { await settleFinishing(engine) }
            }
        }
        showsStoredUsage = false
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.requestRefresh()
                let pendingBackfill = await self?.usage?.hasPendingLegacyBackfill() ?? false
                try? await Task.sleep(for: .seconds(pendingBackfill ? 2 : 60))
            }
        }
        scheduleTranscripts()
    }

    private func scheduleTranscripts() {
        guard let transcripts, !privacyMode, !stopped, refreshLoop != nil else { return }
        let prior = transcriptLoop
        prior?.cancel()
        transcriptLoop = Task { [weak self] in
            await prior?.value
            guard !Task.isCancelled else { return }
            for await event in await transcripts.synchronizationEvents() {
                guard !Task.isCancelled else { return }
                guard let self, !privacyMode, !stopped else { return }
                let (index, generation) = localSessionIndex()
                do {
                    try await transcripts.synchronize(index: index, generation: generation,
                                                       preferences: presentation.preferences, event: event)
                    rangeErrors[.transcripts] = nil
                } catch is CancellationError { return }
                catch {
                    rangeErrors[.transcripts] = DeviceSyncFailure(error)
                }
            }
        }
    }

    var canReadSyncedTranscripts: Bool { !privacyMode && !stopped && transcriptLoop != nil }

    func requestRefresh() {
        updateStoredUsage()
        guard refreshLoop != nil, !privacyMode, !stopped, !isLeaving, presentation.operation != .leaving else { return }
        if refreshTask != nil || manualRefreshActive { pendingRefresh = true; return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await refresh()
                if refreshFailed {
                    refreshFailed = false
                    presentation.error = nil
                }
            }
            catch is CancellationError {}
            catch {
                if presentation.operation == nil {
                    presentation.error = DeviceSyncFailure(error)
                    refreshFailed = true
                }
            }
            refreshTask = nil
            if pendingRefresh {
                pendingRefresh = false
                requestRefresh()
            }
        }
    }

    func querySessions(text: String?, filter: SessionQueryFilter, offset: Int, limit: Int) async throws -> DeviceSyncSessionPage {
        try await querySessions(text: text, filter: filter, offset: offset, limit: limit, order: nil)
    }

    func querySessions(text: String?, filter: SessionQueryFilter, offset: Int, limit: Int,
                       order: SessionSummaryOrder?) async throws -> DeviceSyncSessionPage {
        if let previewSessions { return try await previewSessions(text, filter, offset, limit) }
        guard canReadSyncedSessions, let sessions else {
            return .init(rows: [], totalCount: 0, offset: offset, hasMore: false)
        }
        let (index, generation) = localSessionIndex()
        let page = try await sessions.query(index: index, generation: generation, text: text, filter: filter,
                                            offset: offset, limit: limit, order: order)
        guard canReadSyncedSessions else { throw CancellationError() }
        return page
    }

    func remoteTranscript(sessionID: String, device: String, provider: SessionProvider,
                          waitUpTo: Duration) async -> DeviceSyncTranscriptResult {
        if let previewTranscript { return await previewTranscript(sessionID, device, provider, waitUpTo) }
        guard canReadSyncedTranscripts, let transcripts else { return .unavailable }
        let summary = try? await sessions?.remoteSummary(sessionID: sessionID, provider: provider, device: device)
        guard canReadSyncedTranscripts else { return .unavailable }
        let result = await transcripts.remoteTranscript(sessionID: sessionID, device: device,
                                                        waitUpTo: waitUpTo, provider: provider, summary: summary)
        return canReadSyncedTranscripts ? result : .unavailable
    }

    func costOverview(tools: [ToolType]) -> DeviceSyncCostOverview {
        privacyMode || stopped ? .init(total: .empty, byDevice: [:]) : overview(tools)
    }

    func performLibrary(_ action: DeviceSyncLibraryAction) async throws {
        if case let .preferences(value) = action {
            var next = presentation.preferences
            next.library = value
            setPreferences(next)
            return
        }
        if let libraryPreview {
            try await libraryPreview.perform(action)
            return
        }
        guard !privacyMode, !stopped, !isLeaving, presentation.operation != .leaving,
              let library else { throw DeviceSyncLibraryError.unavailable }
        try await library.perform(action, preferences: presentation.preferences.library)
        guard !privacyMode, !stopped, !isLeaving else { return }
        updateLibrary(await library.status)
    }

    private func updateLibrary(_ status: DeviceSyncLibraryStatus) {
        var next = presentation
        next.updateLibrary(status)
        if next != presentation { presentation = next }
    }

    func costContribution(excludingMirrorsOf probes: Set<String>) async throws -> DeviceSyncCostContribution {
        guard !privacyMode, !stopped, presentation.preferences.syncUsage, let usage else { return .empty }
        // Apply the exact cost snapshot paired with the pending device rows.
        if pendingUsageTotals != nil, probes == selectedProbes() { return lastReportedCost }
        return try await usage.costContribution(excludingMirrorsOf: probes)
    }

    var canReadSyncedSessions: Bool {
        !privacyMode && !stopped && refreshLoop != nil && presentation.preferences.syncSessions
    }

    private func runRange(_ range: DeviceSyncRange, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            rangeErrors[range] = nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            rangeErrors[range] = DeviceSyncFailure(error)
        }
    }

    private func reportUsage(_ usage: DeviceSyncUsageService) async throws {
        let totals = try await usage.deviceTotals()
        let cost = try await usage.costContribution(excludingMirrorsOf: selectedProbes())
        scheduleUsageRefresh(cost.nextSelectionRefresh)
        try Task.checkCancellation()
        if usageSummary != nil && (cost != lastReportedCost || pendingUsageTotals != nil) {
            pendingUsageTotals = totals
        } else if presentation.usage != totals { presentation.usage = totals }
        if cost != lastReportedCost || (pendingUsageTotals != nil && !costAggregationPending) {
            costAggregationPending = usageSummary != nil
            lastReportedCost = cost
            usageChanged()
        }
    }

    private func refresh() async throws {
        await storedUsage?.value
        guard let engine, !privacyMode, !stopped else { return }
        // A deduplicated stream will not repeat an update filtered while
        // paused. Replay the actor's value without scheduling another pass.
        if let usageSummary {
            applySummary(await usageSummary.state, refreshIfNeeded: false)
            try Task.checkCancellation()
            guard !privacyMode, !stopped, !isLeaving else { return }
        }
        let state = await engine.snapshot
        guard state.details.contains(where: \.isLocal) else { return }
        let writable = ![.relayUnreachable, .rejected, .revoked, .identityInUse, .conflict, .keysUnavailable, .suspended]
            .contains(state.local)
        if writable {
            try await engine.ensureCurrentCollections()
            try Task.checkCancellation()
            guard !privacyMode, !stopped else { return }
        }
        if let quota {
            try await runRange(.quota) {
                let enabled = presentation.preferences.syncQuota
                let ready = !enabled || quotaIdentityReady()
                if enabled, ready, writable {
                    await resolveQuotaSubjects(quota)
                    try Task.checkCancellation()
                    guard !privacyMode, !stopped, presentation.preferences.syncQuota == enabled else { return }
                }
                let input = enabled ? localQuota() : .init()
                let selection = try await quota.read(local: input.accounts, enabled: enabled)
                try Task.checkCancellation()
                if !privacyMode, presentation.preferences.syncQuota == enabled, presentation.quota != selection {
                    presentation.quota = selection
                }
                if writable {
                    try await quota.publish(local: input.accounts, enabled: enabled, presentation: quotaPresentation(),
                                            sharedPool: input.sharedPool, identityReady: ready)
                    try Task.checkCancellation()
                    try await quota.publishForecast(local: input.accounts, enabled: enabled, identityReady: ready)
                }
            }
        }
        if let sessions {
            try await runRange(.sessions) {
                if try await sessions.indexRemote(enabled: presentation.preferences.syncSessions) {
                    sessionRevision &+= 1
                }
                if writable {
                    let (index, generation) = localSessionIndex()
                    try await sessions.publish(index: index, generation: generation, preferences: presentation.preferences,
                                               shareTranscripts: presentation.preferences.shareTranscripts)
                }
            }
        }
        if let usage {
            // A withdrawal can be latched on the summary service immediately
            // before disable cancels its timer. Continue draining independently.
            if writable, usageSummary != nil { retryUsageWithdrawals() }
            let forced = manualUsage != nil
            try await runRange(.usage) {
                if presentation.preferences.syncUsage {
                    let ticket = manualUsage
                    let active = usageConsumers > 0 || oneShotUsage
                    let force = active && ticket != nil && !costPaused()
                    // One override per attempt. A new click during the await
                    // installs a new ticket, even if this merge throws.
                    manualUsage = nil
                    oneShotUsage = false
                    try await usage.mergeVisibleUsage(preferences: presentation.preferences,
                        demand: active && !costPaused(), force: force, computing: groupComputing,
                        onReplay: { [weak self] in self?.requestRefresh() },
                        onInvalidation: { @MainActor [weak self] in
                            self?.presentation.usage = [:]
                            self?.pendingUsageTotals = nil
                            self?.costAggregationPending = false
                            self?.lastReportedCost = .empty
                            self?.invalidateCost()
                        })
                }
                else { await usage.detach(usageSyncOff: !costPaused()) }
                try await reportUsage(usage)
                if presentation.preferences.syncQuota && presentation.preferences.syncUsage {
                    do {
                        let activity = try await usage.quotaForecastActivity()
                        try Task.checkCancellation()
                        forecastActivityChanged(activity)
                    } catch let error as SyncProtocolError where error.isUnreadableUsageHistory {
                        // The group's totals wait for a new publication, or
                        // part of their history is gone. That is no failure
                        // to sync, and stopping here would keep this Mac's
                        // own part, the publication among it, from going out.
                    }
                }
                if writable { try await usage.publish(preferences: presentation.preferences, localCost: localCost()) }
                if presentation.preferences.syncUsage && !costPaused() { await usageSummary?.signal() }
            }
            if forced && rangeErrors[.usage] != nil { await usageSummary?.reportRefreshFailure() }
        }
        if let library, writable {
            do { try await library.refresh(preferences: presentation.preferences.library) }
            catch is CancellationError { throw CancellationError() }
            catch { /* The service includes the issue in its status. */ }
            try Task.checkCancellation()
            updateLibrary(await library.status)
        }
        var ranges = try await engine.rangeStatus(preferences: presentation.preferences,
            registered: Set(presentation.preferences.additionalRanges.keys.map(DeviceSyncRange.init(rawValue:))))
        let pendingRequests = await transcripts?.hasPendingPublication() ?? false
        let pendingQuotas = await quota?.hasPendingPublication() ?? false
        let pendingUsage = await usage?.hasPendingPublication() ?? false
        try Task.checkCancellation()
        if pendingRequests { ranges[.transcripts]?.hasPendingPublication = true }
        if pendingQuotas { ranges[.quota]?.hasPendingPublication = true }
        if pendingUsage { ranges[.usage]?.hasPendingPublication = true }
        for range in ranges.keys {
            ranges[range]?.enabled = presentation.preferences.isEnabled(range)
            ranges[range]?.lastError = rangeErrors[range]
        }
        for scope in DeviceSyncLibraryScope.allCases { ranges[scope.range] = presentation.ranges[scope.range] }
        if ranges != presentation.ranges { presentation.ranges = ranges }
        guard writable else { return }
        let sources = await usage?.harnessSourceStates() ?? [:]
        try Task.checkCancellation()
        guard !privacyMode, !stopped else { return }
        let name = Self.computerName
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let metadata = SyncJSON.object([
            "name": .string(name), "platform": .string("macos"), "app_version": .string(version),
            "time_zone": .string(TimeZone.current.identifier), "sleep": .bool(false),
            "sources": .object(Dictionary(uniqueKeysWithValues: sources.map { (SyncJSONKey($0.key.rawValue), .string($0.value.rawValue)) }))
        ])
        if lastPresence != metadata {
            try await engine.sendHeartbeat(metadata)
            lastPresence = metadata
        }
    }
}
