import AppKit
import Combine
import Foundation
import SystemConfiguration
import VibeBarCore

@MainActor
final class DeviceSyncModel: ObservableObject, DeviceSyncModeling {
    @Published private(set) var presentation: DeviceSyncPresentation {
        didSet {
            if presentation.status != oldValue.status {
                let next = DeviceSyncDevice.list(presentation.status)
                if next != devices { devices = next }
            }
            if presentation.status != oldValue.status || presentation.usage != oldValue.usage {
                let next = DeviceSyncDevice.withUsage(devices, presentation.usage)
                if next != devicesWithUsage { devicesWithUsage = next }
            }
        }
    }
    /// The group as the views list it, derived once per status change.
    @Published private(set) var devices: [DeviceSyncDevice]
    /// The same without the removed ones whose usage has aged out.
    @Published private(set) var devicesWithUsage: [DeviceSyncDevice]

    private let engine: DeviceSyncEngine?
    private let usage: DeviceSyncUsageService?
    let library: DeviceSyncLibraryService?
    private let selectedProbes: () -> Set<String>
    private let writePreferences: (DeviceSyncPreferences) -> Void
    private let usageChanged: () -> Void
    private var lastReportedCost: DeviceSyncCostContribution = .empty
    private var bootstrapDraft: SyncBootstrapDraft?
    private var recovery: SyncRecoverySession?
    private var operationTask: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var privacyPause: Task<Void, Never>?
    private var observations: Task<Void, Never>?
    private var refreshLoop: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var libraryTask: Task<Void, Never>?
    private var pendingRefresh = false
    private var stopped = false
    private var privacyMode = false
    private var lastPresence: SyncJSON?
    /// The error on show came from the background refresh, which may retract it.
    private var refreshFailed = false
    /// Leaving waits for the running operation, and nothing starts in between.
    private var isLeaving = false

    init(engine: DeviceSyncEngine?, usage: DeviceSyncUsageService?, library: DeviceSyncLibraryService? = nil,
         presentation: DeviceSyncPresentation = .init(),
         selectedProbes: @escaping () -> Set<String> = { [] },
         writePreferences: @escaping (DeviceSyncPreferences) -> Void = { _ in },
         usageChanged: @escaping () -> Void = {}) {
        self.engine = engine
        self.usage = usage
        self.library = library
        self.presentation = presentation
        let devices = DeviceSyncDevice.list(presentation.status)
        self.devices = devices
        devicesWithUsage = DeviceSyncDevice.withUsage(devices, presentation.usage)
        self.selectedProbes = selectedProbes
        self.writePreferences = writePreferences
        self.usageChanged = usageChanged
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

    func startWhenConfigured() {
        guard let engine, !privacyMode, !stopped, startup == nil, refreshLoop == nil else { return }
        startup = Task { [weak self] in
            defer { self?.startup = nil }
            guard await engine.hasStoredState(), !Task.isCancelled, let self else { return }
            do {
                _ = try await engine.start()
                try Task.checkCancellation()
                let state = await engine.snapshot
                if state.local == .notConfigured { await engine.stop(); return }
                presentation.verification = try? await engine.pendingJoinVerification()
                activate(engine)
            } catch {
                if !Task.isCancelled {
                    presentation.status = await engine.snapshot
                    presentation.error = DeviceSyncFailure(error)
                }
            }
        }
    }

    func apply(preferences: DeviceSyncPreferences, privacyMode: Bool) {
        let previousPrivacy = self.privacyMode
        self.privacyMode = privacyMode
        if preferences != presentation.preferences {
            let costScopeChanged = preferences.excludedCostDevices != presentation.preferences.excludedCostDevices
            presentation.preferences = preferences
            if costScopeChanged { usageChanged() }
            requestRefresh()
        }
        guard previousPrivacy != privacyMode else { return }
        if privacyMode {
            let prior = privacyPause
            privacyPause = Task { [weak self] in
                await prior?.value
                await self?.pause()
            }
        } else {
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
        guard let engine, !privacyMode, !stopped else { presentation.error = .disabled; return }
        guard operationTask == nil, !isLeaving else { return }
        presentation.operation = action.operation
        presentation.error = nil
        refreshFailed = false
        operationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                presentation.operation = nil
                operationTask = nil
            }
            do { try await run(action, engine: engine) }
            catch is CancellationError {}
            catch { if !Task.isCancelled { presentation.error = DeviceSyncFailure(error) } }
        }
    }

    func cancelOperation() { operationTask?.cancel() }

    func closeFlow() {
        guard !DemoMode.isEnabled else { return }
        operationTask?.cancel()
        bootstrapDraft = nil
        recovery = nil
        var next = presentation
        next.bootstrap = nil
        next.invitation = nil
        next.joinRequest = nil
        next.recoveryDevices = nil
        next.error = nil
        if next != presentation { presentation = next }
    }

    func leave() {
        guard !DemoMode.isEnabled, !isLeaving else { return }
        isLeaving = true
        let running = operationTask
        running?.cancel()
        Task {
            await running?.value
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

    func setExcludedDirectories(_ paths: [String]) {
        var next = presentation.preferences
        next.excludedDirectories = paths
        setPreferences(next)
    }

    private func setPreferences(_ preferences: DeviceSyncPreferences) {
        guard presentation.preferences != preferences else { return }
        let costScopeChanged = preferences.excludedCostDevices != presentation.preferences.excludedCostDevices
        presentation.preferences = preferences
        writePreferences(preferences)
        if costScopeChanged { usageChanged() }
        requestRefresh()
    }

    func stop() async {
        stopped = true
        await privacyPause?.value
        await pause()
    }

    private func pause() async {
        let tasks = [operationTask, startup, observations, refreshLoop, refreshTask, libraryTask]
        for task in tasks { task?.cancel() }
        for task in tasks { await task?.value }
        observations = nil
        refreshLoop = nil
        refreshTask = nil
        pendingRefresh = false
        lastPresence = nil
        libraryTask = nil
        await library?.suspend()
        await usage?.detach()
        await engine?.stop()
        presentation.usage = [:]
        if lastReportedCost != .empty {
            lastReportedCost = .empty
            usageChanged()
        }
    }

    private func run(_ action: DeviceSyncAction, engine: DeviceSyncEngine) async throws {
        switch action {
        case .prepareWorkspace:
            let draft = try await engine.prepareBootstrap()
            try Task.checkCancellation()
            bootstrapDraft = draft
            presentation.bootstrap = DeviceSyncBootstrapInfo(signingPublicKey: draft.signingPublicKey,
                agreementPublicKey: draft.agreementPublicKey, recoveryCode: draft.recoveryCode)
        case let .createWorkspace(credential, origin, confirmed):
            guard let bootstrapDraft else { throw DeviceSyncFailure.invalidInput }
            try await engine.bootstrap(bootstrapDraft, credential: credential, origin: origin, recoverySaved: confirmed,
                                       collections: ["device", "usage", "library"])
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
            libraryTask?.cancel()
            await libraryTask?.value
            await library?.suspend()
            let outcome = try await engine.leave()
            observations?.cancel()
            refreshLoop?.cancel()
            observations = nil
            refreshLoop = nil
            lastPresence = nil
            bootstrapDraft = nil
            recovery = nil
            await usage?.detach()
            presentation = DeviceSyncPresentation(preferences: presentation.preferences)
            presentation.keyRemovalDeferred = outcome == .keyRemovalDeferred
            lastReportedCost = .empty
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
            try await engine.pull()
            try await refresh()
            presentation.lastManualSync = Date()
        }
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

    private func startMember(_ engine: DeviceSyncEngine) async throws {
        _ = try await engine.start()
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
            }
        }
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.requestRefresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func requestRefresh() {
        guard refreshLoop != nil, !privacyMode, !stopped, presentation.operation != .leaving else { return }
        if refreshTask != nil { pendingRefresh = true; return }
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

    func costContribution(excludingMirrorsOf probes: Set<String>) async throws -> DeviceSyncCostContribution {
        guard !privacyMode, !stopped, let usage else { return .empty }
        return try await usage.costContribution(excludingMirrorsOf: probes)
    }

    private func refresh() async throws {
        guard let engine, !privacyMode, !stopped else { return }
        let state = await engine.snapshot
        guard state.details.contains(where: \.isLocal) else { return }
        if let usage {
            try await usage.mergeVisibleUsage()
            let totals = try await usage.deviceTotals()
            let cost = try await usage.costContribution(excludingMirrorsOf: selectedProbes())
            try Task.checkCancellation()
            if presentation.usage != totals { presentation.usage = totals }
            if cost != lastReportedCost {
                lastReportedCost = cost
                usageChanged()
            }
        }
        guard ![.relayUnreachable, .rejected, .revoked, .identityInUse, .conflict, .keysUnavailable].contains(state.local) else { return }
        let sources = await usage?.harnessSourceStates() ?? [:]
        let name = Self.computerName
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let metadata = SyncJSON.object([
            "name": .string(name), "platform": .string("macos"), "app_version": .string(version),
            "time_zone": .string(TimeZone.current.identifier), "sleep": .bool(false),
            "sources": .object(Dictionary(uniqueKeysWithValues: sources.map { (SyncJSONKey($0.key.rawValue), .string($0.value.rawValue)) }))
        ])
        try await usage?.publish(preferences: presentation.preferences)
        if lastPresence != metadata {
            try await engine.sendHeartbeat(metadata)
            lastPresence = metadata
        }
        if libraryTask == nil, let library {
            libraryTask = Task { [weak self] in
                defer { self?.libraryTask = nil }
                try? await library.refresh()
            }
        }
    }
}
