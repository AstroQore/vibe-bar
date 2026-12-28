import Foundation

public enum SyncDeviceState: String, Sendable, Equatable {
    case revoked, conflict, incomplete, current, asleep, stale, unknown
    case notConfigured = "not_configured"
    case keysUnavailable = "keys_unavailable"
    case identityInUse = "identity_in_use"
    case relayUnreachable = "relay_unreachable"
    case rejected
    /// The Relay's operator paused the workspace. Nothing is lost: polling
    /// backs off and resumes on its own when the workspace is resumed.
    case suspended = "workspace_suspended"
}

public struct SyncDeviceSnapshot: Sendable, Equatable {
    public let local: SyncDeviceState
    public let devices: [String: SyncDeviceState]
    public let details: [SyncDeviceInfo]

    public init(local: SyncDeviceState, devices: [String: SyncDeviceState] = [:], details: [SyncDeviceInfo] = []) {
        self.local = local
        self.devices = devices
        self.details = details
    }
}

public actor DeviceSyncEngine: DeviceSyncControlling {
    package struct Configuration: Sendable {
        package enum Phase: String, Sendable { case bootstrap, joining, member, recovering }
        package let account: String
        package let workspace: String
        package var device: String?
        package let origin: SyncRelayOrigin
        package let kind: SyncDeviceKind
        package var phase: Phase
        package var genesis: String?

        package var wire: SyncJSON {
            .object(["account": .string(account), "workspace": .string(workspace),
                     "device": device.map(SyncJSON.string) ?? .null, "origin": .string(origin.url.absoluteString),
                     "kind": .string(kind.rawValue), "phase": .string(phase.rawValue),
                     "genesis": genesis.map(SyncJSON.string) ?? .null])
        }

        package init(account: String, workspace: String, device: String?, origin: SyncRelayOrigin,
             kind: SyncDeviceKind, phase: Phase, genesis: String?) {
            self.account = account
            self.workspace = workspace
            self.device = device
            self.origin = origin
            self.kind = kind
            self.phase = phase
            self.genesis = genesis
        }

        package init(_ value: SyncJSON, allowLoopback: Bool) throws {
            try value.shape(["account", "workspace", "device", "origin", "kind", "phase", "genesis"])
            account = try value["account"]!.uuid()
            workspace = try value["workspace"]!.uuid()
            device = value["device"] == .null ? nil : try value["device"]!.uuid()
            origin = try SyncRelayOrigin(value["origin"]!.nonempty(), allowLoopback: allowLoopback)
            guard let kind = SyncDeviceKind(rawValue: value["kind"]!.text ?? ""),
                  let phase = Phase(rawValue: value["phase"]!.text ?? "") else {
                throw SyncProtocolError("invalid_identity")
            }
            self.kind = kind
            self.phase = phase
            genesis = value["genesis"]?.text
        }
    }

    package struct Context: Sendable {
        package var configuration: Configuration
        package var identity: SyncIdentity
        package var pin: SyncRosterPin?
        package let relay: SyncRelayClient
        package var floors: [String: [String: SyncCheckpoint]]

        package var workspace: String { configuration.workspace }
        package var device: String { configuration.device ?? "" }
    }

    package let store: SyncStore
    package let vault: SyncIdentityStore
    package let allowLoopback: Bool
    private let attempts: Int
    private let transport: SyncRelayClient.Transport?
    package let timing: SyncPollTiming
    package let quotaPublicationPolicy: @Sendable () -> SyncQuotaPublicationPolicy
    var settlingQuotaWithdrawal = false
    var checkedLegacyQuota = false
    private let privacyPaused: @Sendable () -> Bool
    @TaskLocal package static var restoringLegacyHead = false
    @TaskLocal package static var usageWithdrawalNetwork = false
    @TaskLocal private static var quotaWithdrawalNetwork = false
    private let disabled: @Sendable () -> Bool
    private let systemEvents: (@Sendable () -> AsyncStream<SyncSystemEvent>)?
    package var context: Context?
    package var usageAuthorityReadsPaused = false
    package var usageClaimRetry: (body: Data, validate: @Sendable () async throws -> Bool)?

    package var publicationPrice: (@Sendable () throws -> UsageSummaryInput.Pricing)?
    package var usagePublicationSuspended: Bool {
        !legacyUsageEnabled || usageAuthorityReadsPaused || stoppedWriting || rosterForked || sleeping
    }
    package let usageSyncAllowed: @Sendable () -> Bool
    package var usageAvailability: UsageSummaryAvailability
    package var usageSummaryScope: (workspace: String, owner: String)?
    // Read authority never grants the ability to sign, replay or forward.
    package var usageFollower: (workspace: String, device: String, publisher: String)?
    package var readsSharedUsage: Bool {
        if legacyUsageEnabled { return true }
        guard let usageFollower, usageSyncAllowed(), let context, !usageAuthorityReadsPaused else { return false }
        return context.workspace == usageFollower.workspace && context.device == usageFollower.device &&
            context.pin?.latest?.devices[usageFollower.publisher]?.active == true &&
            context.pin?.latest?.devices[context.device]?.active == true
    }
    package var legacyUsageEnabled: Bool {
        guard usageAvailability.available, usageSyncAllowed(), let scope = usageSummaryScope, let context else { return false }
        return scope.workspace == context.workspace && scope.owner == context.device
    }
    package var libraryWriterCache: (owner: String, head: Int64?, records: [String: SyncJSON])?

    private struct QueuedOperation {
        package let id: UUID
        package let continuation: CheckedContinuation<Void, Error>
    }

    private enum PollPause: Error { case sleeping }

    private struct Observation {
        package var head: Int64?
        package var freshAt: Duration?
        package let since: Duration
        var sleeping = false
    }

    private var operating = false
    private var operations: [QueuedOperation] = []
    private var loop: Task<Void, Never>?
    private var signals: Task<Void, Never>?
    private var keyCleanup: (id: UUID, task: Task<Void, Never>)?
    private var loopID: UUID?
    private var pollRevision: UInt64 = 0
    private var interruptPoll: (id: UUID, cancel: @Sendable () -> Void)?
    private var skipSlowPoll = false
    private var retry = SyncRetrySchedule()
    private var sleeping = false
    private var networkSatisfied: Bool?
    private var nextPoke: Duration?
    private var trailingPoke: Task<Void, Never>?
    private var lockAttempts = 0
    private var rosterForked = false
    private var sleepHeartbeat: Task<Void, Never>?
    package private(set) var pollingTerminated = false
    private var stoppedWriting = false
    private var observers: [UUID: AsyncStream<SyncDeviceSnapshot>.Continuation] = [:]
    private var awakeSince: Duration?
    private var connectedBefore: Duration = .zero
    private var observed: [String: Observation] = [:]
    private var expiredHeads: [String: Int64] = [:]
    private var heartbeat: SyncJSON?
    private var lastHeartbeat: Duration?
    private var pendingCollectionChanges: Set<String> = []
    private var notifiedJoinAccount: String?
    private var collectionRevisions: [String: UInt64] = [:]
    private var collectionObservers: [UUID: (names: Set<String>, continuation: AsyncStream<Void>.Continuation)] = [:]

    public func collectionRevision(_ name: String) -> UInt64 { collectionRevisions[name, default: 0] }

    public func collectionChanges(in names: Set<String>) -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        collectionObservers[id] = (names, continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeCollectionObserver(id) } }
        return stream
    }

    private func removeCollectionObserver(_ id: UUID) { collectionObservers[id] = nil }

    public private(set) var snapshot = SyncDeviceSnapshot(local: .notConfigured)

    /// `systemEvents` reports reachability and sleep; without it the engine
    /// polls without reacting to either. `disabled` turns every entry point
    /// into a no-op, for a host showing sample data.
    public init(store: SyncStore, vault: SyncIdentityStore, allowLoopback: Bool = false, attempts: Int = 4,
                usageAvailability: UsageSummaryAvailability = .production,
                usageSyncAllowed: @escaping @Sendable () -> Bool = { true },
                transport: SyncRelayClient.Transport? = nil, timing: SyncPollTiming = .live(),
                systemEvents: (@Sendable () -> AsyncStream<SyncSystemEvent>)? = nil,
                disabled: @escaping @Sendable () -> Bool = { false },
                privacyPaused: @escaping @Sendable () -> Bool = { false },
                quotaPublicationPolicy: @escaping @Sendable () -> SyncQuotaPublicationPolicy = { .init() }) {
        self.usageSyncAllowed = usageSyncAllowed
        self.usageAvailability = usageAvailability
        self.disabled = disabled
        self.privacyPaused = privacyPaused
        self.quotaPublicationPolicy = quotaPublicationPolicy
        self.store = store
        self.vault = vault
        self.allowLoopback = allowLoopback
        self.attempts = attempts
        self.transport = transport
        self.timing = timing
        self.systemEvents = systemEvents
    }

    public func devices() -> [SyncDeviceInfo] { snapshot.details }

    public func hasStoredState() async -> Bool {
        guard !disabled() else { return false }
        return await store.exists()
    }

    public func states() -> AsyncStream<SyncDeviceSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: SyncDeviceSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    package func publish(_ state: SyncDeviceState, devices: [String: SyncDeviceState]? = nil,
                 details: [SyncDeviceInfo]? = nil) {
        let rows = (details ?? snapshot.details).map { row in
            row.state(row.isLocal ? state : (devices?[row.id] ?? row.state))
        }
        let value = SyncDeviceSnapshot(local: state, devices: devices ?? snapshot.devices, details: rows)
        guard value != snapshot else { return }
        snapshot = value
        for continuation in observers.values { continuation.yield(value) }
    }

    package func relay(_ origin: SyncRelayOrigin) -> SyncRelayClient {
        .init(origin: origin, attempts: attempts, transport: transport, mayTransport: { [privacyPaused] in
            !privacyPaused() || Self.quotaWithdrawalNetwork || Self.usageWithdrawalNetwork
        })
    }

    package func exclusive<T>(reportFailures: Bool = true, _ body: () async throws -> T) async throws -> T {
        guard !disabled() else { throw SyncStoreError.disabled }
        try await acquireOperation()
        defer { releaseOperation() }
        try Task.checkCancellation()
        do { return try await body() }
        catch {
            if reportFailures { await report(error) }
            throw error
        }
    }

    private func acquireOperation() async throws {
        try Task.checkCancellation()
        if !operating {
            operating = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { operations.append(QueuedOperation(id: id, continuation: continuation)) }
            }
        } onCancel: {
            Task { await self.cancelOperation(id) }
        }
    }

    private func cancelOperation(_ id: UUID) {
        if let index = operations.firstIndex(where: { $0.id == id }) {
            operations.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseOperation() {
        if operations.isEmpty { operating = false }
        else { operations.removeFirst().continuation.resume() }
    }

    private func report(_ error: Error) async {
        switch error {
        case SyncStoreError.identityInUse:
            publish(.incomplete)
        case let error as SyncProtocolError:
            switch error.code {
            case "roster_fork":
                pollingTerminated = true
                rosterForked = true
                endPolling()
                publish(.conflict)
            case "keys_unavailable":
                context = nil
                retry.deferFailure(at: timing.now(), jitter: timing.jitter())
                disconnect()
                invalidatePoll()
                publish(.keysUnavailable)
            case "identity_in_use": publish(.identityInUse)
            case "revoked": publish(.revoked)
            default: break
            }
        case let error as SyncRelayError:
            if error == .unauthorized {
                let wasRejected = retry.restriction(at: timing.now()) == .unauthorized
                retry.deferFailure(at: timing.now(), jitter: timing.jitter(), error: error)
                disconnect()
                invalidatePoll()
                publish(.rejected)
                if !wasRejected {
                    try? await store.setMetadata("rejected_until", .int(timing.wallSeconds() + 601))
                }
            } else if error == .workspaceSuspended {
                // Not a revocation: keep the context, keys, outbox and the
                // running loop, and ask again after a growing delay.
                retry.deferFailure(at: timing.now(), jitter: timing.jitter(), error: error)
                disconnect()
                invalidatePoll()
                publish(.suspended)
            } else if error.isLinkFailure || error.rateLimitDelay != nil {
                retry.deferFailure(at: timing.now(), jitter: timing.jitter(), error: error)
                disconnect()
                invalidatePoll()
                publish(.relayUnreachable)
            }
        default: break
        }
    }

    // Only a change of membership, ownership or local store can fix these.
    // SQLite operational errors and temporarily locked keys can recover in place.
    package static func terminalFailure(_ error: Error) -> Bool {
        switch error {
        case SyncStoreError.disabled, SyncStoreError.schema: return true
        case let failure as SyncProtocolError:
            return ["revoked", "identity_in_use", "roster_fork", "not_configured", "wrong_device"].contains(failure.code)
        default: return false
        }
    }

    private func pollingFailure(_ error: Error) async {
        if snapshot.local != .revoked { await report(error) }
        // A copied identity permanently stops publication, but its feed
        // still carries the roster that can prove revocation.
        let readOnly = stoppedWriting && (error as? SyncProtocolError)?.code == "identity_in_use"
        let expired = context?.configuration.phase == .joining && (error as? SyncRelayError) == .pairingExpired
        if (Self.terminalFailure(error) && !readOnly) || expired || snapshot.local == .revoked {
            pollingTerminated = true
            endPolling()
            return
        }
        if context?.configuration.phase == .joining, let relay = error as? SyncRelayError,
           relay == .notFound || relay == .joinMissing {
            publish(.unknown)
        } else if snapshot.local == .notConfigured {
            // No baseline yet. Unknown with no devices means unfinished recovery.
            publish(.incomplete)
        }
        if case SyncStoreError.identityInUse = error {
            let delays = [1, 2, 4, 8, 60]
            retry.softUntil = timing.now() + .seconds(delays[lockAttempts])
            lockAttempts = min(lockAttempts + 1, delays.count - 1)
            return
        }
        if retry.wait(at: timing.now()) == .zero {
            retry.deferFailure(at: timing.now(), jitter: timing.jitter(), error: error as? SyncRelayError)
        }
    }

    /// A wait the relay imposed that has not passed yet: a suspension, a
    /// rate limit or a rejection.
    package func relayRestriction() -> SyncRelayError? { retry.restriction(at: timing.now()) }

    package func restore() async throws -> Context? {
        if let context { return context }
        if !(try await removeRetiredKeys()) { scheduleKeyCleanup() }
        guard let wire = try await store.metadata("configuration") else { return nil }
        lockAttempts = 0
        let config = try Configuration(wire, allowLoopback: allowLoopback)
        let identity = try await vault.read(config.account)
        let floors = try await store.metadata("floors").map(SyncPairing.floors) ?? [:]
        let pin: SyncRosterPin?
        if let genesis = config.genesis { pin = try await store.pin(genesis: genesis) }
        else { pin = nil }
        stoppedWriting = try await store.metadata("identity_in_use") == .bool(true)
        if retry.restriction(at: timing.now()) == nil,
           let until = try await store.metadata("rejected_until")?.number, until > timing.wallSeconds() {
            retry.reject(until: timing.now() + .seconds(until - timing.wallSeconds()))
        }
        let loaded = Context(configuration: config, identity: identity, pin: pin, relay: relay(config.origin), floors: floors)
        // start() drains the outbox before the Mac service's first refresh.
        if usageAvailability.available, usageSyncAllowed(), config.phase == .member,
           try await store.metadata("usage_local_off") != .bool(true),
           try await store.metadata("usage_enabled/\(loaded.workspace)/\(loaded.device)") == .bool(true) {
            usageSummaryScope = (loaded.workspace, loaded.device)
        }
        context = loaded
        return try await pruneInvitations(loaded)
    }

    package func configure(_ config: Configuration, identity: SyncIdentity,
                   metadata: [(String, SyncJSON?)] = []) async throws -> Context {
        let missing = try await store.metadata("configuration") == nil
        try syncRequire(missing, "already_configured")
        _ = try await removeRetiredKeys()
        try await store.stageNewAccount(config.account)
        do { try await vault.create(identity, account: config.account) }
        catch { throw SyncProtocolError("keys_unavailable") }
        try await store.activateAccount(config.account, metadata: [("configuration", config.wire)] + metadata)
        let context = Context(configuration: config, identity: identity, pin: nil, relay: relay(config.origin), floors: [:])
        self.context = context
        pollingTerminated = false
        return context
    }

    package func saveIdentity(_ current: Context) async throws {
        try await vault.update(current.identity, account: current.configuration.account)
        context = current
    }

    package func member(writing: Bool = false) async throws -> Context {
        guard let current = try await restore(), current.configuration.phase == .member,
              current.pin?.latest != nil else { throw SyncProtocolError("not_configured") }
        if let restriction = retry.restriction(at: timing.now()) { throw restriction }
        if writing {
            try syncRequire(!stoppedWriting, "identity_in_use")
            try syncRequire(current.pin?.forked == false && !rosterForked, "roster_fork")
            try syncRequire(current.pin?.latest?.devices[current.device]?.active == true, "revoked")
        }
        return current
    }

    /// Bring a returning member up from disk alone, without touching the
    /// network, so a host can show what earlier launches verified before it
    /// calls `start()`.
    ///
    /// The same gates as `start()` apply, in the same order: the host's
    /// disabled switch wins (`.notConfigured`, nothing opened); the identity
    /// is read from the vault and the roster pin from the store before
    /// anything else, and a vault that cannot produce the keys fails closed
    /// (`.keysUnavailable` is published and the error thrown). Only then are
    /// the device list and its states computed from verified, visible
    /// records — the reads `devices()` and `SyncViewer` serve — exactly as
    /// `start()` does when its first network request cannot connect. Peer
    /// presence uses the heartbeat timestamp only after a successful feed drain.
    ///
    /// Safe to call before or after `start()`: once the device list is known
    /// it is left alone. A device still joining, or one with no stored
    /// workspace, reports its state and reads nothing.
    @discardableResult
    public func restoreFromDisk() async throws -> SyncDeviceState {
        guard !disabled() else { return .notConfigured }
        return try await exclusive {
            guard let current = try await restore() else {
                publish(.notConfigured, devices: [:], details: [])
                return .notConfigured
            }
            guard current.configuration.phase == .member, current.pin?.latest != nil else { return snapshot.local }
            // The first synchronization establishes its own baseline using
            // the heartbeats available after draining the feed.
            if snapshot.details.isEmpty {
                _ = try await refreshStates(current, revision: pollRevision, observing: false)
            }
            return snapshot.local
        }
    }

    /// Restore locally, then keep attempting synchronization independently
    /// of the result of the first network request.
    @discardableResult
    public func start(automaticPull: Bool = true) async throws -> SyncDeviceState {
        guard !disabled() else { return .notConfigured }
        return try await exclusive(reportFailures: false) {
            if automaticPull, loop != nil { return snapshot.local }
            usageAuthorityReadsPaused = false
            pollingTerminated = false
            do {
                guard try await restore() != nil else {
                    publish(.notConfigured, devices: [:], details: [])
                    return .notConfigured
                }
                if automaticPull { startPolling() }
                _ = try await synchronize()
            } catch is CancellationError {
                endPolling()
                throw CancellationError()
            } catch PollPause.sleeping {
                // Wake will start a new request on the existing loop.
            } catch {
                // Restore already-verified device and usage scope even when
                // the first network request of this launch cannot connect.
                if snapshot.details.isEmpty, let current = context, current.configuration.phase == .member,
                   let relay = error as? SyncRelayError,
                   relay.isLinkFailure || relay == .workspaceSuspended || relay.rateLimitDelay != nil {
                    _ = try? await refreshStates(current, revision: pollRevision, observing: false)
                }
                await pollingFailure(error)
                if pollingTerminated { throw error }
                if automaticPull {
                    startPolling()
                } else {
                    // Preserve the one-shot API: only known offline/wait states
                    // can be returned instead of throwing without a retry loop.
                    let relay = error as? SyncRelayError
                    let waitingForJoin = context?.configuration.phase == .joining
                        && (relay == .notFound || relay == .joinMissing)
                    guard waitingForJoin || relay == .unauthorized || relay == .unavailable || relay == .httpStatus(408)
                            || relay?.minimumWait != nil || (error as? SyncProtocolError)?.code == "keys_unavailable"
                    else { throw error }
                }
            }
            return snapshot.local
        }
    }

    /// Process an owed quota withdrawal without starting polling or
    /// publishing presence. A paused engine releases its store on return.
    public func withdrawQuotaAmounts(force: Bool = true) async throws {
        try await withdrawQuota(requested: quotaWithdrawalRequest(force: force))
    }

    private func quotaWithdrawalRequest(force: Bool) -> SyncQuotaPublication.Intent? {
        guard force else { return nil }
        return quotaPublicationPolicy().quotaEnabled ? .withdrawing : .deleting
    }

    private func withdrawQuota(requested: SyncQuotaPublication.Intent?) async throws {
        guard await hasStoredState() else { return }
        try await exclusive(reportFailures: false) {
            let alreadyOpen = context != nil
            do {
                try await Self.$quotaWithdrawalNetwork.withValue(true) {
                    try await settleQuotaWithdrawal(requested: requested)
                }
            } catch {
                if alreadyOpen { await report(error) }
                else { await closeQuotaWithdrawalSession() }
                throw error
            }
            if !alreadyOpen { await closeQuotaWithdrawalSession() }
        }
    }

    /// Retry only the withdrawal operation, releasing its store between attempts.
    package func retryPausedQuotaWithdrawal(force: Bool) async throws {
        let request = quotaWithdrawalRequest(force: force)
        var delay = Duration.seconds(1)
        while true {
            do {
                // A failed store write may have left no durable intent yet.
                try await withdrawQuota(requested: request)
                return
            } catch {
                try Task.checkCancellation()
                if Self.terminalFailure(error) { throw error }
                let minimum = (error as? SyncRelayError)?.minimumWait ?? .zero
                try await timing.sleep(max(delay, minimum))
                delay = min(delay * 2, .seconds(60))
            }
        }
    }

    package func closePausedUsageWithdrawal() async {
        guard privacyPaused() else { return }
        try? await exclusive(reportFailures: false) {
            if privacyPaused() && usageAuthorityReadsPaused { await closeQuotaWithdrawalSession() }
        }
    }

    private func closeQuotaWithdrawalSession() async {
        keyCleanup?.task.cancel()
        keyCleanup = nil
        context = nil
        checkedLegacyQuota = false
        await store.close()
    }

    public func stop() async {
        usageAuthorityReadsPaused = true
        usageFollower = nil
        usageSummaryScope = nil
        usageClaimRetry = nil
        sleepHeartbeat?.cancel()
        await store.closeUsageReadConnections()
        try? await exclusive {
            endPolling()
            keyCleanup?.task.cancel()
            keyCleanup = nil
            context = nil
            checkedLegacyQuota = false
            disconnect()
            await store.close()
        }
    }

    @discardableResult
    public func leave() async throws -> SyncLeaveResult {
        try await exclusive { try await forgetMembership() }
    }

    package func forgetMembership() async throws -> SyncLeaveResult {
        endPolling()
        context = nil
        disconnect()
        expiredHeads.removeAll()
        heartbeat = nil
        lastHeartbeat = nil
        connectedBefore = .zero
        stoppedWriting = false
        rosterForked = false
        lockAttempts = 0
        pollingTerminated = false
        retry = SyncRetrySchedule()
        try await store.leaveWorkspace()
        publish(.notConfigured, devices: [:], details: [])
        let complete = try await removeRetiredKeys()
        if !complete { scheduleKeyCleanup() }
        await store.close()
        return complete ? .completed : .keyRemovalDeferred
    }

    private func removeRetiredKeys() async throws -> Bool {
        let accounts = try await store.retiredAccounts()
        guard !accounts.isEmpty else { return true }
        try await store.purgeRetiredWAL()
        var allRemoved = true
        for account in accounts {
            do { try await vault.remove(account) }
            catch {
                allRemoved = false
                continue
            }
            try await store.didRemoveRetiredAccount(account)
        }
        return allRemoved
    }

    /// Retry only retired vault entries. This task cannot poll or mutate
    /// any workspace and does not keep the sync store open after leaving.
    private func scheduleKeyCleanup() {
        guard keyCleanup == nil else { return }
        let id = UUID()
        let task = Task { [weak self, timing] in
            var delay = Duration.seconds(30)
            while !Task.isCancelled {
                do { try await timing.sleep(delay) }
                catch { return }
                guard let self else { return }
                let complete = try? await self.retryKeyCleanup(id)
                if complete == true { return }
                delay = min(delay * 2, .seconds(300))
            }
        }
        keyCleanup = (id, task)
    }

    private func retryKeyCleanup(_ id: UUID) async throws -> Bool {
        try await exclusive(reportFailures: false) {
            guard keyCleanup?.id == id else { return true }
            do {
                let complete = try await removeRetiredKeys()
                if context == nil, loopID == nil { await store.close() }
                if complete { keyCleanup = nil }
                return complete
            } catch {
                if context == nil, loopID == nil { await store.close() }
                throw error
            }
        }
    }

    public func pull() async throws {
        try await exclusive {
            _ = try await synchronize()
        }
    }

    /// Wake an existing loop promptly. Server-imposed waits are retained.
    public func poke() {
        if loop != nil {
            let now = timing.now()
            if let deadline = nextPoke, now < deadline {
                if trailingPoke == nil {
                    trailingPoke = Task { [weak self, timing] in
                        let remaining = deadline - timing.now()
                        if remaining > .zero { try? await timing.sleep(remaining) }
                        guard !Task.isCancelled else { return }
                        await self?.finishPoke(deadline)
                    }
                }
                return
            }
            trailingPoke?.cancel()
            trailingPoke = nil
            nextPoke = now + .seconds(2)
        }
        retry.softUntil = nil
        skipSlowPoll = true
        invalidatePoll()
    }

    private func finishPoke(_ deadline: Duration) {
        guard nextPoke == deadline, !Task.isCancelled else { return }
        trailingPoke = nil
        if !sleeping, retry.restriction(at: timing.now()) == nil { poke() }
    }

    private func startPolling() {
        guard loop == nil else { return }
        let id = UUID()
        loopID = id
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce(id)
            }
        }
        if let systemEvents {
            signals = Task { [weak self] in
                for await event in systemEvents() {
                    guard let self else { return }
                    await self.systemEvent(event, loopID: id)
                }
            }
        }
    }

    private func endPolling() {
        loopID = nil
        loop?.cancel()
        loop = nil
        signals?.cancel()
        signals = nil
        sleeping = false
        networkSatisfied = nil
        nextPoke = nil
        trailingPoke?.cancel()
        trailingPoke = nil
        sleepHeartbeat?.cancel()
        sleepHeartbeat = nil
        invalidatePoll()
    }

    private func invalidatePoll() {
        pollRevision &+= 1
        interruptPoll?.cancel()
        interruptPoll = nil
    }

    private func systemEvent(_ event: SyncSystemEvent, loopID: UUID) async {
        guard self.loopID == loopID else { return }
        switch event {
        case let .network(available):
            let previous = networkSatisfied
            networkSatisfied = available
            if previous == true, !available {
                disconnect()
                invalidatePoll()
                if ![.rejected, .keysUnavailable, .conflict, .suspended].contains(snapshot.local) {
                    publish(.relayUnreachable)
                }
            } else if available, previous != true, snapshot.local == .relayUnreachable || (previous == false && awakeSince == nil) {
                poke()
            }
        case .willSleep:
            sleeping = true
            disconnect()
            invalidatePoll()
            if let heartbeat, context?.configuration.phase == .member {
                self.heartbeat = heartbeat.setting("sleep", .bool(true))
                sleepHeartbeat?.cancel()
                sleepHeartbeat = Task { [weak self] in
                    await self?.sendSleepHeartbeat(loopID)
                }
            }
        case .didWake:
            sleepHeartbeat?.cancel()
            sleepHeartbeat = nil
            sleeping = false
            heartbeat = heartbeat?.setting("sleep", .bool(false))
            lastHeartbeat = nil
            disconnect()
            // Even a coalesced wake must release the sleep timer.
            invalidatePoll()
            poke()
        }
    }

    private func sendSleepHeartbeat(_ id: UUID) async {
        try? await exclusive {
            guard sleeping, loopID == id, let heartbeat else { return }
            try await commitHeartbeat(heartbeat)
        }
    }

    private func waitForPoll(_ delay: Duration) async throws {
        let sleeper = Task { [timing] in try await timing.sleep(delay) }
        let id = UUID()
        interruptPoll = (id, { sleeper.cancel() })
        defer { if interruptPoll?.id == id { interruptPoll = nil } }
        try await sleeper.value
    }

    /// Immediate feed requests and writes hold the operation permit.
    /// The idle long poll and retry timer are both interruptible and hold none.
    private func pollOnce(_ id: UUID) async {
        guard loopID == id, !Task.isCancelled else { return }
        guard !disabled() else { endPolling(); return }
        do {
            let delay = retry.wait(at: timing.now())
            if sleeping || delay > .zero {
                try await waitForPoll(sleeping ? .seconds(86_400) : delay)
                return
            }
            if timing.slow(), awakeSince != nil, !skipSlowPoll {
                try await waitForPoll(.seconds(15))
            }
            skipSlowPoll = false
            try Task.checkCancellation()
            let request: (Context, String, UInt64)? = try await exclusive(reportFailures: false) {
                guard loopID == id, !sleeping else { return nil }
                guard retry.wait(at: timing.now()) == .zero else { return nil }
                if awakeSince == nil || context?.configuration.phase != .member {
                    if !(try await synchronize()) { retry.softUntil = timing.now() + .seconds(30) }
                    return nil
                }
                let current = try await pruneInvitations(member())
                return (current, try await store.cursor(), pollRevision)
            }
            guard let (current, cursor, revision) = request else { return }
            guard loopID == id, revision == pollRevision else { return }
            let requestTask = Task {
                try await current.relay.changes(current.workspace, token: current.identity.token, after: cursor)
            }
            let requestID = UUID()
            interruptPoll = (requestID, { requestTask.cancel() })
            let page: SyncFeedPage
            do { page = try await requestTask.value }
            catch {
                if interruptPoll?.id == requestID { interruptPoll = nil }
                guard loopID == id else { return }
                if revision != pollRevision {
                    // Discard stale pages, but retain policy responses for this identity.
                    guard let relay = error as? SyncRelayError,
                          relay == .unauthorized || relay.minimumWait != nil,
                          context?.identity.token == current.identity.token else { return }
                }
                throw error
            }
            if interruptPoll?.id == requestID { interruptPoll = nil }
            try Task.checkCancellation()
            try await exclusive(reportFailures: false) {
                guard loopID == id, revision == pollRevision, !sleeping,
                      try await store.cursor() == cursor, context?.identity.token == current.identity.token else { return }
                let drained = try await consume(page, revision: revision)
                if !drained { try await catchUp() }
                if !stoppedWriting && snapshot.local != .revoked { try await flush() }
                try await sendScheduledHeartbeat()
                retry.recovered(at: timing.now())
            }
        } catch is CancellationError {
            return
        } catch PollPause.sleeping {
            return
        } catch {
            // Serialize failure updates with state mutations as well.
            try? await exclusive(reportFailures: false) {
                guard loopID == id else { return }
                await pollingFailure(error)
            }
        }
    }

    /// Restore interrupted enrollment, then drain before publishing a new
    /// connected baseline. Returns false when recovery awaits user input.
    private func synchronize() async throws -> Bool {
        guard let restored = try await restore() else {
            endPolling()
            publish(.notConfigured, devices: [:], details: [])
            return false
        }
        if restored.pin?.forked == true || rosterForked { throw SyncProtocolError("roster_fork") }
        if let restriction = retry.restriction(at: timing.now()) { throw restriction }
        let current = try await pruneInvitations(restored)
        switch current.configuration.phase {
        case .bootstrap: try await finishBootstrap(current)
        case .joining: _ = try await finishJoin(current)
        case .recovering:
            guard try await store.metadata("control") != nil else {
                publish(.unknown)
                return false
            }
            try await resumeRecovery(current)
        case .member: break
        }
        if let pending = context, pending.identity.pendingToken != nil, !stoppedWriting {
            try await finishTokenRotation(pending)
        }
        // A pending envelope must not prevent the revoked device from
        // reading the feed evidence needed to settle it.
        do {
            try await catchUp()
        } catch SyncRelayError.unauthorized {
            // A relay may close the feed as soon as it revokes the token.
            // Only an applied roster proves revocation and supplies last.
            guard let member = context, member.pin?.latest?.devices[member.device]?.active == false else {
                throw SyncRelayError.unauthorized
            }
            publish(.revoked)
        }
        if snapshot.local == .revoked {
            pollingTerminated = true
            defer { if loop != nil { endPolling() } }
            try await settleRevokedUsageAuthorityEnvelopes()
        } else if !stoppedWriting {
            // Replay an uncertain commit byte-for-byte, then correct sleep
            // presence immediately, before entering another long poll.
            try await flush()
            try await sendScheduledHeartbeat()
        }
        if try await store.metadata("rejected_until") != nil {
            try await store.setMetadata("rejected_until", nil)
        }
        retry.recovered(at: timing.now())
        return true
    }

    package func catchUp() async throws {
        for _ in 0..<10_000 {
            guard !sleeping else { throw PollPause.sleeping }
            let current = try await member()
            let cursor = try await store.cursor()
            let revision = pollRevision
            let page: SyncFeedPage
            do {
                page = try await current.relay.changes(current.workspace, token: current.identity.token, after: cursor, wait: 0)
            } catch let error as SyncRelayError where error == .invalidRequest || error == .invalidResponse {
                _ = try? await store.replayPendingJoinDrain()
                throw error
            } catch let error as SyncProtocolError where error.code != "roster_fork" {
                _ = try? await store.replayPendingJoinDrain()
                throw error
            }
            try Task.checkCancellation()
            guard revision == pollRevision, !sleeping else { continue }
            if try await consume(page, revision: revision) { return }
        }
        throw SyncProtocolError("feed_not_drained")
    }

    @discardableResult
    private func consume(_ page: SyncFeedPage, revision: UInt64) async throws -> Bool {
        var current = try await member()
        let previous = current.pin!
        if !page.drained || !page.changes.isEmpty { await store.clearUsageSummaryDrain() }
        do {
            let applied = try await store.applyReportingChanges(page, workspace: current.workspace, device: current.device,
                pin: previous, floors: current.floors, receivedAt: timing.wallSeconds(), decode: { [identity = current.identity] in try identity.decrypt($0, preserveLegacyRejection: true) })
            current.pin = applied.pin
            noteCollectionChanges(applied.removed)
        } catch let error as SyncProtocolError {
            if error.code == "roster_fork" {
                rosterForked = true
                publish(.conflict)
            } else {
                _ = try? await store.replayPendingJoinDrain()
            }
            throw error
        }
        context = current
        noteCollectionChanges(page.changedCollections)
        let latest = current.pin!.latest!
        if page.changes.contains(where: { $0.kind == .keyPacket || $0.kind == .roster }) {
            try await importPackets(&current, latest: latest)
        } else if page.drained {
            try await importPackets(&current, latest: latest, onlyIfMissing: true)
        }
        let cursor = try await store.cursor()
        let drained = page.drained && !(cursor == "0" && page.next != "0")
        if drained {
            if latest.devices[current.device]?.active != true {
                if !(try await refreshStates(current, revision: revision)) { publish(.revoked) }
                pollingTerminated = true
                endPolling()
                if try await store.metadata(Self.joinDrainCollections) != nil {
                    try await store.finishPendingJoinDrain()
                }
            } else {
                do { try verifyAvailableKeys(current, latest: latest) }
                catch {
                    _ = try? await store.replayPendingJoinDrain()
                    throw error
                }
                let empty = try SyncFeedPage(.object(["changes": .array([]), "next_after": .string(cursor), "drained": .bool(true)]))
                let applied = try await store.applyReportingChanges(empty, workspace: current.workspace, device: current.device,
                    pin: current.pin!, floors: current.floors, receivedAt: timing.wallSeconds(), decode: { [identity = current.identity] in try identity.decrypt($0, preserveLegacyRejection: true) })
                noteCollectionChanges(applied.removed)
                pendingCollectionChanges.formUnion(try await store.rereadUnreadable(
                    local: current.device, decode: { [identity = current.identity] in try identity.decrypt($0, preserveLegacyRejection: true) }))
                let joinChanges = try await store.metadata(Self.joinDrainCollections)
                if let names = joinChanges?.items, !names.isEmpty, notifiedJoinAccount != current.configuration.account {
                    noteCollectionChanges(names.compactMap(\.text))
                    notifiedJoinAccount = current.configuration.account
                }
                flushCollectionChanges()
                if let names = joinChanges?.items, !names.isEmpty {
                    // Record delivery after notifying. An empty marker still
                    // allows completeJoin to resume a failed presence refresh.
                    // If this write fails, memory suppresses replay in this engine;
                    // after a crash before this write, a new engine may deliver once.
                    try await store.setMetadata(Self.joinDrainCollections, .array([]))
                }
                if joinChanges != nil, let reader = latest.devices[current.device],
                   try await store.replayPendingJoinDrain(incompleteFor: reader) {
                    return false
                }
                let refreshed = try await refreshStates(current, revision: revision)
                if refreshed { try await store.recordUsageSummaryDrain(roster: latest) }
                if refreshed, joinChanges != nil {
                    try await store.finishPendingJoinDrain()
                    notifiedJoinAccount = nil
                }
                return refreshed
            }
        }
        return drained
    }

    package func noteCollectionChanges(_ names: some Sequence<String>) {
        pendingCollectionChanges.formUnion(names.filter(SyncRecord.known))
    }

    private func flushCollectionChanges() {
        notifyCollectionChanges(pendingCollectionChanges)
        pendingCollectionChanges.removeAll(keepingCapacity: true)
    }

    func notifyCollectionChanges(_ names: Set<String>) {
        let known = names.filter(SyncRecord.known)
        for name in known { collectionRevisions[name, default: 0] &+= 1 }
        for observer in collectionObservers.values where !observer.names.isDisjoint(with: known) {
            observer.continuation.yield(())
        }
    }

    private func importPackets(_ current: inout Context, latest: SyncRoster, onlyIfMissing: Bool = false) async throws {
        if onlyIfMissing, (try? verifyAvailableKeys(current, latest: latest)) != nil { return }
        let before = current.identity.keys
        for packet in try await store.packets(recipient: current.device) {
            let index = packet.index
            let key = SyncCollectionKey.generation(index.collection, index.generation)
            guard latest.devices[current.device]?.reads(index.collection) == true,
                  current.identity.keys[key] == nil else { continue }
            do { current.identity.keys[key] = try packet.open(current.identity.agreement, roster: latest) }
            catch {
                _ = try? await store.replayPendingJoinDrain()
                throw SyncProtocolError("keys_unavailable")
            }
        }
        if before != current.identity.keys { try await saveIdentity(current) }
    }

    package func verifyAvailableKeys(_ current: Context, latest: SyncRoster) throws {
        for (collection, points) in latest.collections where latest.devices[current.device]?.reads(collection) == true {
            for i in points.indices {
                guard current.identity.keys[.generation(collection, Int64(i + 1))] != nil else {
                    throw SyncProtocolError("keys_unavailable")
                }
            }
        }
    }

    // refreshStates establishes awakeSince only after a drained pull.
    package var usageObservationTime: Duration? {
        guard awakeSince != nil, !sleeping else { return nil }
        return connectedTime
    }

    package var connectedTime: Duration {
        connectedBefore + (awakeSince.map { timing.now() - $0 } ?? .zero)
    }

    private func disconnect() {
        connectedBefore = connectedTime
        awakeSince = nil
        observed.removeAll()
        let states = snapshot.devices.mapValues { state in
            switch state {
            case .current, .asleep, .stale: return SyncDeviceState.unknown
            default: return state
            }
        }
        let local = [.current, .asleep, .stale].contains(snapshot.local) ? .unknown : snapshot.local
        publish(local, devices: states)
    }

    // Test hook for invalidating a presence refresh at a deterministic boundary.
    @TaskLocal package static var beforePresenceRefresh: (@Sendable () async -> Void)?

    /// - Parameter observing: false computes the states from disk without
    ///   recording anything about them: no head is remembered and no
    ///   freshness baseline is set, so the next synchronization classifies
    ///   every device exactly as if this call had not happened.
    private func refreshStates(_ current: Context, revision: UInt64, observing: Bool = true) async throws -> Bool {
        guard revision == pollRevision, !sleeping else { return false }
        if let hook = Self.beforePresenceRefresh { await hook() }
        let baseline = observing && awakeSince == nil
        var nextObserved = observed
        var nextExpiredHeads = expiredHeads
        let latest = current.pin!.latest!
        let streamStates = try await store.streamStates()
        let checkpoints = try await store.checkpoints()
        var states: [String: SyncDeviceState] = [:]
        var details: [SyncDeviceInfo] = []
        let now = timing.now()
        let wallNow = baseline ? Duration.seconds(timing.wallSeconds()) : nil
        for owner in latest.devices.values.sorted(by: { $0.id < $1.id }) {
            let scope = SyncScope(workspace: current.workspace, collection: "device", owner: owner.id)
            let payload = try await store.visible(owner: owner.id, collection: "device").first
            let visibleHead = try await store.head(scope, phase: .visible)?.number
            let maxAge = Duration.seconds(2 * min(payload?["interval"]?.number ?? 600, 3_600))
            let sleep = payload?["sleep"] == .bool(true)
            var observation = nextObserved[owner.id] ?? Observation(head: nil, freshAt: nil, since: now)
            if let wallNow, owner.id != current.device, let at = payload?["at"]?.number {
                let wallAge = wallNow - .seconds(at)
                if wallAge >= .seconds(-60) {
                    // Spend the remaining freshness budget on the monotonic clock.
                    observation.freshAt = now - max(.zero, wallAge)
                    observation.sleeping = sleep
                }
            } else if observing, !baseline, let visibleHead, visibleHead > (observation.head ?? 0) {
                observation.freshAt = now
                observation.sleeping = sleep
            }
            observation.head = visibleHead
            nextObserved[owner.id] = observation

            var expired = now - (observation.freshAt ?? observation.since) > maxAge
            if observing, owner.id != current.device, let visibleHead {
                // Keep the expired watermark across disconnects and wall-clock rollback.
                let previous = nextExpiredHeads[owner.id] ?? 0
                expired = expired || visibleHead <= previous
                if expired { nextExpiredHeads[owner.id] = max(previous, visibleHead) }
            }

            let stream = streamStates[owner.id]?.values.map { $0 } ?? []
            let claimed = payload?["heads"]?.dictionary ?? [:]
            let withheld = claimed.contains { key, value in
                latest.devices[current.device]?.reads(key.text) == true &&
                    (checkpoints[owner.id]?[key.text]?.number ?? 0) < (value.number ?? 0)
            }
            let state: SyncDeviceState
            if !owner.active {
                state = .revoked
            } else if stream.contains("conflict") {
                state = .conflict
            } else if stream.contains("incomplete") || withheld {
                state = .incomplete
            } else if !observing {
                state = .unknown
            } else if expired {
                state = sleep ? .asleep : .stale
            } else if observation.sleeping {
                state = .asleep
            } else {
                state = observation.freshAt == nil ? .unknown : .current
            }
            states[owner.id] = state
            var sources: [String: SyncDeviceSourceState] = [:]
            for (key, value) in payload?["sources"]?.dictionary ?? [:] {
                if let text = value.text, let status = SyncDeviceSourceState(rawValue: text) { sources[key.text] = status }
            }
            let usageScope = SyncScope(workspace: current.workspace, collection: "usage", owner: owner.id)
            let usageHead = try await store.head(usageScope, phase: .visible)?.number
            details.append(SyncDeviceInfo(id: owner.id, name: payload?["name"]?.text, platform: payload?["platform"]?.text,
                version: payload?["app_version"]?.text, at: payload?["at"]?.number, sources: sources,
                isLocal: owner.id == current.device, state: state,
                timeZone: payload?["time_zone"]?.text, usageHead: usageHead, role: owner.role))
        }
        guard revision == pollRevision, !sleeping else { return false }
        if observing {
            observed = nextObserved
            expiredHeads = nextExpiredHeads
            if baseline { awakeSince = now }
        }
        let ownState = states[current.device] ?? .unknown
        let local = stoppedWriting && ownState != .revoked ? SyncDeviceState.identityInUse : ownState
        publish(local, devices: states, details: details)
        return true
    }

    public func visibleRecords(owner: String, collection: String, containing: Data? = nil) async throws -> [SyncJSON] {
        guard !disabled() else { return [] }
        return try await store.visible(owner: owner, collection: collection, containing: containing)
    }

    /// Whether the host's switch has turned every read and write off.
    package func isDisabled() -> Bool { disabled() }

    package var usageReadDisabled: @Sendable () -> Bool { disabled }

    /// A read capped in count and payload size, behind the same switch as
    /// `visibleRecords`: nil, not an empty list, when the host turned it off,
    /// so a caller can tell "nothing published" from "not reading".
    package func visibleRecords(owner: String, collection: String, limit: Int,
                                maximumPayloadBytes: Int, containing: Data? = nil) async throws -> [SyncJSON]? {
        guard !disabled() else { return nil }
        return try await store.visible(owner: owner, collection: collection, limit: limit,
                                       maximumPayloadBytes: maximumPayloadBytes, containing: containing)
    }

    /// One page of an owner's visible records of the given top-level kinds
    /// (`SyncStore.visiblePage`), behind the same switch: nil when the host
    /// turned the engine off.
    package func visibleRecordPage(owner: String, collection: String, kinds: [String], maximumPayloadBytes: Int,
                                   after: SyncStore.VisibleCursor?, limit: Int,
                                   containing: Data? = nil) async throws -> SyncStore.VisiblePage? {
        guard !disabled() else { return nil }
        return try await store.visiblePage(owner: owner, collection: collection, kinds: kinds,
                                           maximumPayloadBytes: maximumPayloadBytes, after: after, limit: limit,
                                           containing: containing)
    }

    /// What a reader compares before and after a paged scan of a collection:
    /// the verified revision and every owner's visible head.
    package struct VisibleMark: Sendable, Equatable {
        package let revision: UInt64
        package let heads: [String: Data]
    }

    /// The collection's `VisibleMark`, behind the same switch: nil when the
    /// host turned the engine off.
    package func visibleMark(_ collection: String) async throws -> VisibleMark? {
        guard !disabled() else { return nil }
        let revision = collectionRevision(collection)
        return VisibleMark(revision: revision, heads: try await store.visibleHeads(collection: collection))
    }

    /// This device's id and whether its roster entry is read-only, once it is a member.
    public func membership() -> (device: String, isViewer: Bool)? {
        guard let current = context, current.configuration.phase == .member,
              let entry = current.pin?.latest?.devices[current.device] else { return nil }
        return (current.device, entry.isViewer)
    }

    public func submit(collection: String, changes: [SyncMutation], reset: Bool = false,
                       complete: Bool = true) async throws {
        try await submit(collection: collection, changes: changes, reset: reset, complete: complete, quotaFallback: nil)
    }

    package func submit(collection: String, changes: [SyncMutation], reset: Bool = false,
                        complete: Bool = true, quotaFallback: SyncJSON?) async throws {
        try await exclusive {
            let current = try await member(writing: true)
            try syncRequire(collection != SyncCollection.usageSummary || complete, "usage_summary_incomplete_commit")
            try await flush(collection)
            if collection == "usage", !reset, try await store.hasBlockingLegacyUsageJournal(
                in: SyncScope(workspace: current.workspace, collection: collection, owner: current.device)) {
                throw SyncProtocolError("legacy_publication_pending")
            }
            let mutations = collection == SyncQuotaPublication.collection ? changes.map { change in
                SyncMutation(identifier: change.identifier, payload: change.payload.map(SyncQuotaPublicationLabels.clean))
            } : changes
            var work = Self.plaintext(mutations, reset: reset, complete: complete)
            if collection == SyncQuotaPublication.collection {
                work = work.setting("transport_attempted", .bool(false)).setting("quota_fallback", quotaFallback)
                if SyncQuotaPublication.containsAmounts(work) && !quotaPublicationPolicy().includesAmounts {
                    throw SyncProtocolError("quota_consent_changed")
                }
            }
            let pending = try await makeCommit(collection, work: work)
            try await store.save(pending)
            try await send(pending)
        }
    }

    package func hasBlockingLegacyUsageJournal() async throws -> Bool {
        let current = try await member(writing: true)
        return try await store.hasBlockingLegacyUsageJournal(
            in: SyncScope(workspace: current.workspace, collection: "usage", owner: current.device))
    }

    package static func plaintext(_ changes: [SyncMutation], reset: Bool, complete: Bool) -> SyncJSON {
        .object(["reset": .bool(reset), "complete": .bool(complete), "changes": .array(changes.map {
            let change = SyncJSON.object(["id": .string($0.identifier), "deleted": .bool($0.payload == nil),
                                          "payload": $0.payload ?? .object([:])])
            // Only 'payload' is sealed for Relay; this field remains in the local outbox.
            return change.setting("local_projects", $0.originalProjects)
        })])
    }

    private static let usageKindsWithIdentifiers = SyncUsageSummary.legacyKinds.union([
        "usage_hour", "usage_legacy", SyncCostAuthority.kind, SyncCostAuthority.coverageKind,
        SyncTokenAuthority.kind, SyncTokenAuthority.coverageKind
    ])

    package enum UsageAuthorityAuthorization {
        case claim(SyncUsageSummary.Claim, validate: () async throws -> Void,
                   sign: @Sendable (isolated SyncStore, @Sendable () throws -> SyncJSON) throws -> SyncJSON)
        case projector(UsageProjectorRunKey)
        case legacyConsent(@Sendable (isolated SyncStore, @Sendable () throws -> SyncJSON) throws -> SyncJSON)
        case decision(SyncJSON, sign: @Sendable (isolated SyncStore, @Sendable () throws -> SyncJSON) throws -> SyncJSON)
        #if DEBUG
        case loopbackFixture
        #endif
    }

    private func authorizeUsageAuthority(_ authorization: UsageAuthorityAuthorization, work: SyncJSON,
                                         prepared: Context) async throws {
        #if DEBUG
        if case .loopbackFixture = authorization {
            try syncRequire(allowLoopback && prepared.configuration.origin.url.host == "127.0.0.1", "usage_claim_requires_loopback")
            return
        }
        #endif
        if case .legacyConsent = authorization { return }
        let changes = work["changes"]?.items ?? []
        try syncRequire(work["complete"] == .bool(true) && work["reset"] == .bool(false), "usage_authority_scope")
        let current = try await member(writing: true)
        try Self.requireFull(current)
        try syncRequire(current.workspace == prepared.workspace && current.device == prepared.device &&
            current.pin?.latest?.hash == prepared.pin?.latest?.hash, "usage_claim_changed")
        let (mark, previous) = try await store.withUsageEvidence { store in
            try (store.usageSummaryReadMark(), store.acceptedUsageSummary(workspace: current.workspace))
        }
        guard let pin = current.pin,
              let controls = try await SyncViewer(engine: self).usageSummaryControls(pin: pin, mark: mark, previous: previous)
        else { throw SyncProtocolError("usage_claim_changed") }
        let evidenceUnchanged = try await store.withUsageEvidence { store in
            let accepted = try store.acceptedUsageSummary(workspace: current.workspace)
            return try store.usageSummaryReadMark() == mark && accepted?.manifest.digest == previous?.manifest.digest &&
                accepted?.owner == previous?.owner
        }
        try syncRequire(evidenceUnchanged, "usage_claim_changed")
        var withdrawing = false
        if case let .decision(payload, _) = authorization {
            withdrawing = payload["kind"] == .string("usage_summary_consent") && payload["action"] == .string("withdraw")
        }
        // Privacy withdrawal is independent of projector authority.
        try syncRequire(withdrawing || !controls.authority.restartConflict, "usage_authority_conflict")
        switch authorization {
        case let .claim(claim, validate, _):
            try await validate()
            let latestMark = try await store.usageSummaryReadMark()
            try syncRequire(latestMark == mark && context?.pin?.latest?.hash == prepared.pin?.latest?.hash,
                            "usage_claim_changed")
            let payloads = changes.compactMap { $0["deleted"] == .bool(false) ? $0["payload"] : nil }
            let claims = payloads.compactMap { try? SyncUsageSummary.Claim($0, owner: current.device) }
            let checkpoints = payloads.compactMap { try? SyncUsageSummary.Checkpoint($0) }
            let requiresCheckpoint = claim.reason == "takeover" || claim.predecessorManifest != nil
            let validCheckpoint = checkpoints.first?.verifies(claim: claim, predecessor: nil,
                                                               omittable: controls.omittable) == true
            try syncRequire(claim.publisher == current.device && claims.count == 1 && claims.first?.digest == claim.digest &&
                claim.previous == controls.authority.current?.digest && claim.rosterVersion == pin.latest?.version &&
                (claim.reason != "initial" || controls.claims.isEmpty) &&
                (requiresCheckpoint ? changes.count == 2 && validCheckpoint : changes.count == 1), "usage_claim_changed")
        case .legacyConsent: break
        case let .decision(payload, _):
            try syncRequire((legacyUsageEnabled || withdrawing) &&
                changes.count == 1 && changes.first?["payload"] == payload &&
                changes.first?["deleted"] == .bool(false), "usage_decision_scope")
            if let handoff = UsageSummaryInput.handoff(payload, owner: current.device) {
                try syncRequire(handoff.sequence == 1 && controls.authority.current?.publisher == current.device &&
                    controls.authority.current?.digest == handoff.authorityClaim, "usage_decision_not_projector")
            } else if let receipt = try? SyncUsageSummary.BindingReceipt(payload, owner: current.device) {
                try syncRequire(controls.authority.current?.publisher == current.device &&
                    controls.authority.current?.digest == receipt.attestedClaim, "usage_decision_not_projector")
            } else {
                try syncRequire(UsageSummaryInput.subjectRevision(payload, owner: current.device) != nil ||
                    (try? SyncUsageSummary.Consent(payload, owner: current.device)) != nil, "usage_decision_payload")
            }
        case let .projector(key):
            try syncRequire(key.workspace == current.workspace && key.device == current.device &&
                controls.authority.current?.digest == key.claimDigest, "usage_projector_superseded")
            for change in changes {
                let id = change["id"]?.text ?? ""
                let payload = change["payload"]
                let kind = payload?["kind"]?.text
                if id == "manifest" || kind == SyncUsageSummary.Kind.manifest.rawValue {
                    try syncRequire(payload?["authority_claim"] == .string(key.claimDigest), "usage_authority_scope")
                } else {
                    try syncRequire(id.hasPrefix("day/") || id.hasPrefix("state/"), "usage_authority_scope")
                    try syncRequire(kind == nil || kind == "usage_summary_day" || kind == "usage_summary_state",
                                    "usage_authority_scope")
                }
            }
        #if DEBUG
        case .loopbackFixture: break
        #endif
        }
    }

    package func makeCommit(_ collection: String, work: SyncJSON,
                            stageRecord: (String) throws -> Void = { _ in },
                            authorizeUsageAuthority authorization: UsageAuthorityAuthorization? = nil,
                            projectionEnvelope: SyncStore.UsageProjectionEnvelope? = nil,
                            publicationMark: SyncStore.UsageSummaryReadMark? = nil) async throws -> SyncStore.Pending {
        try syncRequire(!Self.requiresUsageAuthorityAuthorization(collection, work: work) || authorization != nil,
                        "usage_claim_requires_authorization")
        if case .legacyConsent = authorization { try syncRequire(collection == SyncCollection.usage, "legacy_scope") }
        if collection == SyncCollection.usage, work["changes"]?.items?.contains(where: { change in
            let id = change["id"]?.text ?? ""
            let kind = change["payload"]?["kind"]?.text ?? ""
            return id.hasPrefix("v1/") || id.hasPrefix("v1cov/") || SyncUsageSummary.legacyKinds.contains(kind)
        }) == true {
            switch authorization {
            case .legacyConsent: break
            #if DEBUG
            case .loopbackFixture: break
            #endif
            default: throw SyncProtocolError("legacy_usage_requires_authorization")
            }
        }
        let current = try await member(writing: true)
        let roster = current.pin!.latest!
        _ = try SyncJSON.string(collection).collection()
        guard let keys = roster.collections[collection], let recipient = keys.last,
              roster.devices[current.device]?.writes(collection) == true else { throw SyncProtocolError("write_grant") }
        let scope = SyncScope(workspace: current.workspace, collection: collection, owner: current.device)
        let old = try await store.head(scope, phase: .writer)
        let number = (old?.number ?? 0) + 1
        let reset = work["reset"] == .bool(true)
        var used: Set<Data> = []
        var records: [SyncRecord] = []
        var serializedRecordBytes = 0
        for change in work["changes"]!.items! {
            let id = try change["id"]!.nonempty()
            try stageRecord(id)
            if collection == "device" { try syncRequire(id == "device", "invalid_identifier") }
            let key = try SyncCrypto.recordKey(current.identity.recordSecret, id)
            try syncRequire(used.insert(Data(id.utf8)).inserted, "duplicate_record")
            let payload = change["payload"]!
            if collection == SyncCollection.usageSummary && change["deleted"] != .bool(true)
                || collection == SyncCollection.usage && Self.usageKindsWithIdentifiers.contains(payload["kind"]?.text ?? "") {
                try syncRequire(payload["id"] == .string(id), "invalid_identifier")
            }
            let header = scope.fields.merging(.object(["head": .int(number), "generation": .int(Int64(keys.count)),
                "key": .string(key), "deleted": change["deleted"]!]))
            let compress = try collection == SyncCollection.library || (collection == "transcript" && change["deleted"] != .bool(true)) || payload.encoded().count > 48_000
            let record = try SyncRecord.make(header, recipient: recipient, payload: payload, compress: compress)
            serializedRecordBytes += record.bytes.count + 1
            try syncRequire(serializedRecordBytes < SyncRelayClient.maximum, "commit_size")
            records.append(record)
        }
        let digest = try await store.proposedDigest(scope: scope, records: records, reset: reset)
        let unsigned = scope.fields.merging(.object(["head": .int(number), "base": .int(reset ? number : (old?.base ?? 0)),
            "previous": old.map { .string($0.checkpoint.hash) } ?? .null, "complete": work["complete"]!,
            "count": .int(Int64(digest.count)), "digest": .string(SyncCrypto.b64(digest.digest)),
            "roster": .int(roster.version), "roster_hash": .string(roster.hash)]))
        let projectionWitness: String?
        if case .projector = authorization, publicationMark == nil {
            projectionWitness = try await store.summaryRetryWitness(workspace: scope.workspace, owner: scope.owner)
        } else {
            projectionWitness = nil
        }
        if let authorization { try await authorizeUsageAuthority(authorization, work: work, prepared: current) }
        let sign: @Sendable () throws -> SyncJSON = {
            try SyncCrypto.sign(current.identity.signing, label: SyncHead.label, object: unsigned)
        }
        let signature: SyncJSON
        var localWork = work
        switch authorization {
        case let .claim(claim, _, guardedSign):
            signature = try await store.withUsageEvidence { isolatedStore in try guardedSign(isolatedStore, sign) }
            localWork = work.setting("operation_kind", .string(SyncStore.UsageOperationKind.claim.rawValue))
                .setting("operation_id", .string(claim.digest)).setting("retry_evidence", work["claim_retry_evidence"])
        case let .legacyConsent(guardedSign):
            signature = try await store.withUsageEvidence { isolatedStore in try guardedSign(isolatedStore, sign) }
        case let .decision(payload, guardedSign):
            guard let key = records.first?.key else { throw SyncProtocolError("usage_decision_payload") }
            let signed = try await store.withUsageEvidence { isolatedStore in
                try syncRequire(!isolatedStore.hasUsageDecisionRecord(owner: scope.owner, key: key), "usage_decision_id_used")
                let signature = try guardedSign(isolatedStore, sign)
                return (signature, try isolatedStore.summaryRetryWitness(workspace: scope.workspace, owner: scope.owner))
            }
            signature = signed.0
            let kind: SyncStore.UsageOperationKind
            if payload["kind"] == .string("usage_summary_handoff") || payload["kind"] == .string("usage_summary_binding") {
                kind = .handoffDecision
            }
            else if payload["kind"] == .string("usage_summary_consent") && payload["action"] == .string("withdraw") { kind = .withdrawal }
            else { kind = .subjectDecision }
            localWork = work.setting("operation_kind", .string(kind.rawValue))
                .setting("operation_id", work["operation_id"] ?? payload["id"]).setting("retry_evidence", .string(signed.1))
        case let .projector(key):
            let signed = try await store.withUsageEvidence { isolatedStore in
                let witness: String?
                if let publicationMark {
                    try syncRequire(isolatedStore.usageSummaryReadMark() == publicationMark, "usage_projector_evidence_changed")
                    witness = nil
                } else {
                    witness = try isolatedStore.summaryRetryWitness(workspace: scope.workspace, owner: scope.owner)
                    try syncRequire(witness == projectionWitness, "usage_projector_evidence_changed")
                }
                let closed = try isolatedStore.closedUsageGrants(workspace: scope.workspace)
                if let projectionEnvelope {
                    try syncRequire(projectionEnvelope.claimDigest == key.claimDigest &&
                        closed.isDisjoint(with: projectionEnvelope.consentGenerations.values), "usage_projector_evidence_changed")
                } else {
                    try syncRequire(closed.isEmpty, "usage_projector_evidence_changed")
                }
                return (try sign(), witness)
            }
            signature = signed.0
            let manifest = work["changes"]?.items?.contains { $0["id"] == .string("manifest") } == true
            let kind: SyncStore.UsageOperationKind = manifest ? .projectionManifest : .projectionBatch
            localWork = work.setting("operation_kind", .string(kind.rawValue))
                .setting("operation_id", .string(key.claimDigest + "/" + String(number)))
                .setting("retry_evidence", signed.1.map(SyncJSON.string)).setting("projection", projectionEnvelope?.wire)
                .setting("publication_plan", publicationMark == nil ? nil : .bool(true))
        default:
            signature = try sign()
        }
        let bytes = try SyncJSON.object(["head": unsigned.setting("signature", signature),
                                         "records": .array(records.map(\.wire))]).encoded()
        try syncRequire(bytes.count <= SyncRelayClient.maximum, "commit_size")
        return try SyncStore.Pending(collection: collection, body: bytes, plaintext: localWork.encoded())
    }

    package func summaryExplicitlyDisabled() async throws -> Bool {
        guard let current = context else { return false }
        if !usageAvailability.available || !usageSyncAllowed() { return true }
        if try await store.metadata("usage_local_off") == .bool(true) { return true }
        return try await store.metadata("usage_enabled/\(current.workspace)/\(current.device)") == .bool(false)
    }

    // A lost receipt can mean Relay already has the exact head. Drain first;
    // only retire unsent bytes when the verified chain ends at their parent.
    private func settleDisabledLegacy(_ pending: SyncStore.Pending) async throws {
        let body = try SyncJSON.parse(pending.body)
        let head = try SyncHead(body["head"]!)
        let current = try await member()
        try syncRequire(head.scope.workspace == current.workspace && head.scope.owner == current.device, "legacy_scope")
        try await catchUp()
        let mark = try await store.usageSummaryReadMark()
        let verified = try mark.usage[current.device].map { try SyncHead(SyncJSON.parse($0)) }
        if let verified, verified.number == head.number, verified.checkpoint != head.checkpoint,
           try await store.retiredLegacy(verified) {
            try await store.adoptRetiredLegacy(verified, displacing: pending, at: timing.wallSeconds())
            return
        }
        if verified?.checkpoint == head.checkpoint {
            let records = try body["records"]!.items!.map(SyncRecord.init)
            try await store.acknowledge(pending, head: head, records: records, at: timing.wallSeconds())
        } else {
            guard (verified?.number ?? 0) == head.number - 1,
                  (verified.map { SyncJSON.string($0.checkpoint.hash) } ?? .null) == head.wire["previous"],
                  mark.usageStates[current.device] != "conflict" else { throw SyncProtocolError("legacy_outcome_pending") }
            try await store.discardRefused(pending, reason: .retiredLegacy(head))
        }
    }

    package func flush(_ collection: String? = nil) async throws {
        if !Self.usageWithdrawalNetwork { try await settleQuotaWithdrawal() }
        for pending in try await store.pending(collection) {
            if Self.isLegacyUsagePublication(pending), try await summaryExplicitlyDisabled() {
                try await settleDisabledLegacy(pending)
                continue
            }
            if pending.collection == SyncCollection.usageSummary {
                do { try await settleUsageAuthorityEnvelope(pending) }
                catch {
                    if collection != nil || error is CancellationError { throw error }
                    // A blocked summary collection does not own the
                    // engine's other collections or presence heartbeat.
                    continue
                }
            } else {
                do { try await send(pending) }
                catch let error as SyncProtocolError where pending.collection == "usage" && error.code == "usage_writer_changed" {
                    // The exact retired head was adopted and the displaced
                    // outbox cleared. Only a live producer needs to recompute.
                    continue
                }
            }
        }
    }

    private func settleRevokedUsageAuthorityEnvelopes() async throws {
        for pending in try await store.pending(SyncCollection.usageSummary) {
            try await settleUsageAuthorityEnvelope(pending)
        }
    }

    /// Reconcile transport outcome separately from permission to retry.
    func settleUsageAuthorityEnvelope(_ pending: SyncStore.Pending, allowReplay: Bool = true) async throws {
        let body = try SyncJSON.parse(pending.body)
        let head = try SyncHead(body["head"]!)
        var current = try await member()
        try syncRequire(head.scope.workspace == current.workspace && head.scope.owner == current.device,
                        "usage_authority_scope")
        if current.pin?.latest?.devices[current.device]?.active == true {
            try await catchUp()
            current = try await member()
        }
        let device = current.pin?.latest?.devices[current.device]
        let mark = try await store.usageSummaryReadMark()
        let verified = try mark.summary[head.scope.owner].map { try SyncHead(SyncJSON.parse($0)) }
        let last = device?.active == false ? device?.last?[pending.collection] : nil
        let incomplete = mark.summaryStates[head.scope.owner] == "incomplete" || mark.summaryStates[head.scope.owner] == "conflict"
        let outcome = SyncStore.UsageEnvelopeOutcome.reconcile(expected: head.checkpoint, verified: verified?.checkpoint,
            successorPrevious: verified?.wire["previous"]?.text, last: last, incomplete: incomplete)
        if outcome == .committed {
            if usageClaimRetry?.body == pending.body { usageClaimRetry = nil }
            let records = try body["records"]!.items!.map(SyncRecord.init)
            try await store.acknowledge(pending, head: head, records: records, at: timing.wallSeconds())
            return
        }
        if outcome == .displaced {
            try await store.discardRefused(pending, reason: .displaced(head))
            throw SyncProtocolError("usage_claim_restart_required")
        }
        if outcome == .waitingEvidence { throw SyncProtocolError("usage_authority_outcome_pending") }
        if !allowReplay, try await store.discardUnattemptedRetiredPublication(pending, scope: head.scope) { return }
        let work = try SyncJSON.parse(pending.plaintext)
        let operation = work["operation_kind"]?.text.flatMap(SyncStore.UsageOperationKind.init(rawValue:)) ?? .claim
        let withdrawal = operation == .withdrawal
        if Self.usageWithdrawalNetwork && !withdrawal && allowReplay {
            // Only a drained, intact parent permits retiring unrelated work.
            // Never replay a claim or a batch to free the consent stream.
            guard device?.active == true, current.pin?.forked == false, !rosterForked, !stoppedWriting,
                  (verified?.number ?? 0) == head.number - 1,
                  (verified.map { SyncJSON.string($0.checkpoint.hash) } ?? .null) == head.wire["previous"] else {
                throw SyncProtocolError("usage_authority_outcome_pending")
            }
            if usageClaimRetry?.body == pending.body { usageClaimRetry = nil }
            try await store.discardRefused(pending, reason: .displaced(head))
            return
        }
        guard allowReplay, withdrawal || (legacyUsageEnabled && !usageAuthorityReadsPaused && !Self.usageWithdrawalNetwork) else {
            throw SyncProtocolError("usage_authority_outcome_pending")
        }
        let link = try SyncStore.PublicationEnvelope(work, scope: head.scope)
        if work["retry_invalidated"] == .bool(true) || work["claim_retry_invalidated"] == .bool(true) {
            if let link { try await store.invalidateUsagePublicationRetry(pending, link: link) }
            throw SyncStore.UsageSettlementError.retryInvalidated
        }
        guard withdrawal || legacyUsageEnabled,
              !stoppedWriting, !rosterForked, current.pin?.forked == false,
              (verified?.number ?? 0) == head.number - 1,
              ((verified?.checkpoint.hash).map(SyncJSON.string) ?? .null) == head.wire["previous"] else {
            throw SyncProtocolError("usage_authority_outcome_pending")
        }
        let valid: Bool
        if device?.active != true || device?.kind != .full {
            valid = false
        } else if operation == .withdrawal, let pin = current.pin {
            guard let result = try await mayRetryUsageWithdrawal(work, current: current, pin: pin, mark: mark) else {
                throw SyncProtocolError("usage_authority_outcome_pending")
            }
            valid = result
        } else if let grant = usageClaimRetry, grant.body == pending.body {
            valid = try await grant.validate()
        } else if let evidence = work["claim_retry_evidence"] {
            valid = try await store.validatePersistedClaim(evidence)
        } else if let link {
            switch try await usagePublicationReplayVerdict(link, current: current, mark: mark) {
            case .valid: valid = true
            case .invalid: valid = false
            case .waitingEvidence: throw SyncProtocolError("usage_authority_outcome_pending")
            }
        } else if let projection = work["projection"] {
            guard let matches = try await store.validatePersistedUsageProjection(projection) else {
                throw SyncProtocolError("usage_authority_outcome_pending")
            }
            valid = matches
        } else if let witness = work["retry_evidence"]?.text {
            valid = try await store.summaryRetryWitness(workspace: head.scope.workspace, owner: head.scope.owner) == witness
        } else {
            valid = false
        }
        if outcome.mayRetry(operation: operation, evidenceValid: valid) {
            try await send(pending, publicationMark: link == nil ? nil : mark)
            usageClaimRetry = nil
            try await catchUp()
            return
        }
        if usageClaimRetry?.body == pending.body { usageClaimRetry = nil }
        if let link {
            try await store.invalidateUsagePublicationRetry(pending, link: link)
        } else {
            try await store.updatePending(pending, plaintext: work.setting("retry_invalidated", .bool(true)).encoded())
        }
        throw SyncStore.UsageSettlementError.retryInvalidated
    }

    private func mayRetryUsageWithdrawal(_ work: SyncJSON, current: Context, pin: SyncRosterPin,
                                          mark: SyncStore.UsageSummaryReadMark) async throws -> Bool? {
        guard let payload = work["changes"]?.items?.first?["payload"],
              let record = try? SyncUsageSummary.Consent(payload, owner: current.device), record.action == "withdraw" else { return false }
        guard let roster = pin.latest,
              let controls = try await SyncViewer(engine: self).usageSummaryControls(pin: pin, mark: mark, previous: nil),
              let root = controls.revisions.first(where: { $0.digest == record.root && $0.subject == record.subject && $0.revision == 1 }),
              try await store.usageSummaryReadMark() == mark else { return nil }
        let full = Set(roster.devices.values.filter { $0.kind == .full && !controls.unavailableSummaryOwners.contains($0.id) }.map(\.id))
        let closed = try await store.closedUsageGrants(workspace: current.workspace)
        let grant = SyncUsageSummary.resolveGrant(root: root, records: controls.consents, fullOwners: full, closed: closed)
        return grant.generation == record.grant && grant.verifiedWithdrawals.isEmpty && closed.contains(record.grant)
    }

    package func send(_ initial: SyncStore.Pending, publicationMark: SyncStore.UsageSummaryReadMark? = nil) async throws {
        let policy = quotaPublicationPolicy()
        if !Self.usageWithdrawalNetwork { try await settleQuotaWithdrawal() }
        if initial.collection == SyncQuotaPublication.collection,
           try await store.pending(initial.collection).first?.body != initial.body {
            throw SyncProtocolError("quota_consent_changed")
        }
        try await sendTransport(initial, publicationMark: publicationMark, checkedPolicy: policy)
    }

    @TaskLocal package static var beforeQuotaTransport: (@Sendable () async -> Void)?

    private func checkQuotaSendPolicy(_ checked: SyncQuotaPublicationPolicy, hasAmounts: Bool) throws {
        guard !privacyPaused() || Self.quotaWithdrawalNetwork || Self.usageWithdrawalNetwork else { throw CancellationError() }
        let current = quotaPublicationPolicy()
        if !settlingQuotaWithdrawal && (checked != current || hasAmounts && !current.includesAmounts) {
            throw SyncProtocolError("quota_consent_changed")
        }
    }

    func sendTransport(_ initial: SyncStore.Pending, publicationMark: SyncStore.UsageSummaryReadMark? = nil,
                       checkedPolicy: SyncQuotaPublicationPolicy? = nil) async throws {
        var pending = initial
        var priorPolicy = checkedPolicy ?? quotaPublicationPolicy()
        for _ in 0..<3 {
            let current = try await member(writing: true)
            let body = try SyncJSON.parse(pending.body)
            let head = try SyncHead(body["head"]!)
            let records = try body["records"]!.items!.map(SyncRecord.init)
            let summary = pending.collection == SyncCollection.usageSummary
            let earlierAttempt = summary ? try await store.markUsageTransportAttempt(pending, publicationMark: publicationMark) : false
            let quota = pending.collection == SyncQuotaPublication.collection
            let work = quota ? try SyncJSON.parse(pending.plaintext) : nil
            let hasAmounts = work.map(SyncQuotaPublication.containsAmounts) ?? false
            let unattempted = work?["transport_attempted"] == .bool(false)
            if hasAmounts && !settlingQuotaWithdrawal {
                guard quotaPublicationPolicy().includesAmounts else { throw SyncProtocolError("quota_consent_changed") }
                try await store.armQuotaWithdrawal()
            }
            do {
                // Summary retries must re-enter settlement so a later refusal
                // cannot hide an earlier request whose result is still unknown.
                let envelope = pending
                let policy = priorPolicy
                let legacy = Self.isLegacyUsagePublication(pending)
                let withdrawal = summary && Self.isUsageWithdrawal(pending)
                if Self.usageWithdrawalNetwork && !withdrawal { throw SyncProtocolError("usage_withdrawal_only") }
                let managedUsage = (summary && !withdrawal || legacy && !Self.restoringLegacyHead) && usageAvailability.available
                let receipt = try await current.relay.commits(current.workspace, token: current.identity.token,
                    bytes: envelope.body, retry: !summary && !quota, beforeTransport: { [self] in
                        try Task.checkCancellation()
                        if legacy && !Self.restoringLegacyHead, try await summaryExplicitlyDisabled() {
                            throw SyncProtocolError("legacy_retired")
                        }
                        if managedUsage && usagePublicationSuspended { throw CancellationError() }
                        try checkQuotaSendPolicy(policy, hasAmounts: hasAmounts)
                        if unattempted, let work {
                            _ = try await store.markQuotaTransportAttempt(envelope)
                            do {
                                if let hook = Self.beforeQuotaTransport { await hook() }
                                try Task.checkCancellation()
                                try checkQuotaSendPolicy(policy, hasAmounts: hasAmounts)
                            } catch {
                                try await store.updateQuotaPending(envelope, plaintext: work)
                                throw error
                            }
                        }
                    })
                try receipt.shape(["head", "hash", "duplicate"])
                try syncRequire(receipt["head"] == .int(head.number) &&
                    receipt["hash"] == .string(head.checkpoint.hash) &&
                    receipt["duplicate"]?.boolean != nil, "invalid_receipt")
                try await store.acknowledge(pending, head: head, records: records, at: timing.wallSeconds())
                return
            } catch let error as SyncRelayError {
                switch error {
                case .storagePressure where summary, .staleGeneration where summary, .rosterConflict where summary:
                    let outcome = SyncStore.UsageEnvelopeOutcome.reconcile(expected: head.checkpoint, verified: nil,
                        successorPrevious: nil, last: nil, incomplete: false, refused: !earlierAttempt)
                    if outcome == .definitelyRefused {
                        try await store.discardRefused(pending, reason: error == .storagePressure ? .storage(head) : .definite)
                    }
                    throw error
                case .storagePressure where quota, .staleGeneration where quota, .rosterConflict where quota:
                    try await store.discardRefused(pending, reason:
                        error == .storagePressure && work?["quota_withdrawal"] == .bool(true) ? .quotaStorage : .definite)
                    if error != .storagePressure { try await catchUp() }
                    throw error
                case .storagePressure where Self.isLegacyUsagePublication(pending):
                    try await store.discardRefused(pending)
                    throw error
                case .staleGeneration, .rosterConflict:
                    let work = try SyncJSON.parse(pending.plaintext)
                    try await catchUp()
                    if pending.collection == "usage",
                       work["changes"]?.items?.contains(where: { change in
                           guard let id = change["id"]?.text else { return false }
                           return id.hasPrefix("v1/") || id.hasPrefix("v1cov/")
                       }) == true {
                        // A refused envelope may not be re-signed here. Any
                        // replacement must go through the Mac sharing gate.
                        try await store.discardRefused(pending)
                        throw error
                    }
                    priorPolicy = quotaPublicationPolicy()
                    try await settleQuotaWithdrawal()
                    pending = try await makeCommit(pending.collection, work: work)
                    try await store.save(pending)
                case let .headConflict(wire):
                    if let wire {
                        let conflicting = try SyncHead(wire)
                        if (try? conflicting.verify(pin: current.pin!, scope: head.scope)) == nil { try await catchUp() }
                        let updated = try await member(writing: true)
                        try conflicting.verify(pin: updated.pin!, scope: head.scope)
                        if conflicting.checkpoint == head.checkpoint {
                            try await store.acknowledge(pending, head: head, records: records, at: timing.wallSeconds())
                            return
                        }
                        if pending.collection == "usage", conflicting.number == head.number,
                           try await store.retiredLegacy(conflicting) {
                            try await catchUp()
                            try await store.adoptRetiredLegacy(conflicting, displacing: pending, at: timing.wallSeconds())
                            throw SyncProtocolError("usage_writer_changed")
                        }
                        if summary, conflicting.number == head.number {
                            try await store.discardRefused(pending, reason: .displaced(head))
                            throw SyncProtocolError("usage_claim_restart_required")
                        }
                        if summary { throw error }
                        let writer = try await store.head(head.scope, phase: .writer)
                        if writer?.checkpoint == conflicting.checkpoint { throw error }
                        stoppedWriting = true
                        try await store.setMetadata("identity_in_use", .bool(true))
                        publish(.identityInUse)
                        throw SyncProtocolError("identity_in_use")
                    }
                    throw error
                default: throw error
                }
            }
        }
        throw SyncRelayError.staleGeneration
    }

    package static func legacyUsageSubject(_ identifier: String) -> String? {
        let path = identifier.split(separator: "/", omittingEmptySubsequences: false)
        guard (path.count == 5 && path[0] == "v1") || (path.count == 2 && path[0] == "v1cov") else { return nil }
        let subject = String(path[1])
        return subject.hasPrefix("s-") && UsageSummaryInput.isSubjectID(subject) ? subject : nil
    }

    private static func requiresUsageAuthorityAuthorization(_ collection: String, work: SyncJSON) -> Bool {
        guard collection == SyncCollection.usageSummary else { return false }
        if work["reset"] == .bool(true) { return true }
        return work["changes"]?.items?.contains { change in
            let id = change["id"]?.text ?? ""
            let kind = change["payload"]?["kind"]?.text
            return id == "manifest" || id.hasPrefix("day/") || id.hasPrefix("state/")
                || id.hasPrefix("authority/") || id.hasPrefix("checkpoint/") || id.hasPrefix("handoff/") || id.hasPrefix("subject/") || id.hasPrefix("withdraw/") || id.hasPrefix("restore/") || id.hasPrefix("binding/")
                || [.authority, .checkpoint, .manifest, .day, .state, .handoff, .subject, .consent, .binding].contains { (protected: SyncUsageSummary.Kind) in
                    protected.rawValue == kind
                }
        } == true
    }

    private static func isUsageWithdrawal(_ pending: SyncStore.Pending) -> Bool {
        guard let work = try? SyncJSON.parse(pending.plaintext),
              work["operation_kind"] == .string(SyncStore.UsageOperationKind.withdrawal.rawValue),
              let changes = work["changes"]?.items, changes.count == 1,
              let payload = changes.first?["payload"] else { return false }
        return payload["kind"] == .string("usage_summary_consent") && payload["action"] == .string("withdraw")
    }

    private static func isLegacyUsagePublication(_ pending: SyncStore.Pending) -> Bool {
        guard pending.collection == SyncCollection.usage,
              let changes = (try? SyncJSON.parse(pending.plaintext))?["changes"]?.items else { return false }
        return changes.contains { change in
            if let kind = change["payload"]?["kind"]?.text, SyncUsageSummary.legacyKinds.contains(kind) { return true }
            guard change["deleted"] == .bool(true), let id = change["id"]?.text else { return false }
            return id.hasPrefix("v1/") || id.hasPrefix("v1cov/")
        }
    }

    /// Supply device metadata once and refresh it with locally committed heads.
    /// An explicit call also sends sleep transitions immediately.
    public func sendHeartbeat(_ metadata: SyncJSON) async throws {
        try await exclusive {
            let current = metadata.setting("sleep", .bool(sleeping || metadata["sleep"] == .bool(true)))
            heartbeat = current.setting("at", nil)
            try await commitHeartbeat(current)
        }
    }

    private func sendScheduledHeartbeat() async throws {
        guard let heartbeat, !stoppedWriting, snapshot.local != .revoked,
              lastHeartbeat.map({ connectedTime - $0 >= .seconds(600) }) ?? true else { return }
        try await commitHeartbeat(heartbeat)
    }

    @TaskLocal package static var afterHeartbeatReceipt: (@Sendable () async -> Void)?

    private func commitHeartbeat(_ metadata: SyncJSON) async throws {
        let current = try await member(writing: true)
        try await flush("device")
        let heads = try await store.writerHeads().filter { $0.key != "device" }
        let payload = metadata.merging(.object(["roster": .int(current.pin!.latest!.version), "interval": .int(600),
            "heads": .object(Dictionary(uniqueKeysWithValues: heads.map { (SyncJSONKey($0.key), .int($0.value)) })),
            "at": metadata["at"] ?? .int(timing.wallSeconds())]))
        let mutation = SyncMutation(identifier: "device", payload: try SyncUsage.validateDevice(payload))
        let pending = try await makeCommit("device", work: Self.plaintext([mutation], reset: false, complete: true))
        try Task.checkCancellation()
        try await store.save(pending)
        try await send(pending)
        if let hook = Self.afterHeartbeatReceipt { await hook() }
        lastHeartbeat = metadata["sleep"] == heartbeat?["sleep"] ? connectedTime : nil
    }

    public func rotateToken() async throws {
        try await exclusive {
            var current = try await member(writing: true)
            if current.identity.pendingToken == nil {
                current.identity.pendingToken = SyncCrypto.random(32)
                try await saveIdentity(current)
            }
            try await finishTokenRotation(current)
        }
    }

    private func finishTokenRotation(_ current: Context) async throws {
        var current = current
        let next = current.identity.pendingToken!
        do {
            let receipt = try await current.relay.rotate(current.workspace, token: current.identity.token, replacement: next)
            try receipt.shape(["accepted"])
            try syncRequire(receipt["accepted"] == .bool(true), "invalid_receipt")
        } catch SyncRelayError.unauthorized {
            // First use may already have succeeded before the local save.
        }
        let cursor = try await store.cursor()
        _ = try await current.relay.changes(current.workspace, token: next, after: cursor, wait: 0)
        current.identity.token = next
        current.identity.pendingToken = nil
        try await saveIdentity(current)
    }
}
