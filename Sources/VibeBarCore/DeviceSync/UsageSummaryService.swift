import Foundation

/// Per-Mac control plane. Only the opt-in bit is new durable state.
/// Receipts, epochs, consent intents and resumable plans stay in SyncStore.
public actor UsageSummaryService {
    public typealias Outcome = SharedUsageResult
    private let engine: DeviceSyncEngine
    private let publisher: SyncUsagePublisher
    private let ledger: UsageEventLedger
    private let syncUsage: @MainActor @Sendable () -> Bool
    private let availability: UsageSummaryAvailability
    private let now: @Sendable () -> Date
    private let remoteURL: URL
    private var remote: RemoteUsageLedger?
    private var job: Task<Outcome, Never>?
    private var withdrawalTail: (id: UUID, task: Task<Outcome, Never>)?
    private var timer: Task<Void, Never>?
    private var serial: UInt64 = 0
    private var paused = false
    private var disabling = false
    private var explicitlyOff = false
    private var followPolicy = UsageFollowPolicy()
    private var explicitBadgePolicy = UsageFollowPolicy()
    private var localWatermark: (heads: [String: Data], revision: UInt64, at: Date)?
    private var next = Date.distantPast
    private var failures = 0
    private var failedPublication: Attempt?

    private struct Attempt: Equatable {
        let input: Input
        let mark: SyncStore.UsageSummaryReadMark

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.input == rhs.input && lhs.mark.matchesUsageControls(rhs.mark)
        }
    }
    private var last: Input?
    private var preview: Preview?
    private var completed: UUID?
    private var subscribers: [UUID: AsyncStream<SharedUsageState>.Continuation] = [:]
    public private(set) var state: SharedUsageState

    struct Input: Equatable {
        let key: UsageProjectorRunKey
        let heads: [String: Data]
        let controls: [String: Data]
        let roster: Data?
        let devices: [String: UsageAuthorityLocalEvidence.Device]
        let day: Int64
        let pricing: UsageSummaryInput.Pricing
    }
    private struct Preview {
        let id: UUID
        let plan: UsageAuthorityClaimPlan
        let recovery: Bool
        let through: String?
        var priceApproved = false
    }

    init(engine: DeviceSyncEngine, publisher: SyncUsagePublisher, ledger: UsageEventLedger,
         home: String, availability: UsageSummaryAvailability,
         syncUsage: @escaping @MainActor @Sendable () -> Bool = { true }, clock: @escaping @Sendable () -> Date) {
        self.syncUsage = syncUsage
        self.engine = engine
        self.publisher = publisher
        self.ledger = ledger
        self.availability = availability
        self.now = clock
        self.remoteURL = VibeBarLocalStore.baseDirectory(homeDirectory: home).appendingPathComponent("remote_usage.sqlite3")
        state = .init(available: availability.available)
    }

    public func updates() -> AsyncStream<SharedUsageState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SharedUsageState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        return stream
    }

    private func remove(_ id: UUID) { subscribers[id] = nil }

    #if DEBUG
    private var waitingForEvidenceForTest = false
    private(set) var waitingAttempts = 0

    private var storageWaitForTest = false
    func simulateWithdrawalDelay() {
        withdrawalTail = (UUID(), Task {
            try? await Task.sleep(for: .seconds(2))
            return .completed
        })
    }

    func simulateEvidenceWait(storage: Bool = false) async throws {
        storageWaitForTest = storage
        waitingForEvidenceForTest = true
        defer { waitingForEvidenceForTest = false }
        next = .distantPast
        _ = try await perform(.automatic)
        timer?.cancel()
        timer = nil
    }

    func simulateDelayedRead() async {
        let stale = state
        let pass = Task { () -> Outcome in
            try? await Task.sleep(for: .milliseconds(500))
            emit(stale)
            return .completed
        }
        job = pass
        _ = await pass.value
        job = nil
    }
    #endif

    private func emit(_ proposed: SharedUsageState) {
        var value = proposed
        value.revision = state.revision
        guard value != state else { return }
        value.revision &+= 1
        state = value
        for subscriber in subscribers.values { subscriber.yield(value) }
    }

    private enum Request: Sendable {
        case restore, enable, automatic, takeOver, recount, retry, confirm(UUID)
        case sharing(UUID, UUID, String, String, Bool)
        case answer(SharedUsageState.Question, Bool)
    }

    /// Reads what the last run ended with from this Mac's own database, before
    /// the first request of a launch. False when this Mac shows its own totals.
    public func restoreReading() async -> Bool {
        guard case .completed = await submit(.restore) else { return false }
        return await engine.readsSharedUsage
    }

    public func enable() async -> Outcome { await submit(.enable) }
    public func takeOver() async -> Outcome { await submit(.takeOver) }
    public func recount() async -> Outcome { await submit(.recount) }
    public func retry() async -> Outcome {
        if explicitlyOff { return await disable() }
        return await submit(.retry)
    }
    public func cancelConfirmation(_ id: UUID) {
        guard preview?.id == id else { return }
        preview = nil
        signal()
    }

    public func confirm(_ id: UUID) async -> Outcome { await submit(.confirm(id)) }
    public func setSharing(workspace: UUID, producer: UUID, name: String, timeZone: String,
                           enabled: Bool) async -> Outcome {
        if !enabled {
            // Reserve before suspending. Drain the cancelled publication,
            // then serialize withdrawals without dropping a second subject.
            let id = UUID()
            let previous = withdrawalTail?.task ?? job
            job?.cancel()
            let task = Task { [self] () -> Outcome in
                _ = await previous?.value
                preview = nil
                return await withdraw(workspace: workspace, producer: producer)
            }
            withdrawalTail = (id, task)
            let result = await task.value
            if withdrawalTail?.id == id { withdrawalTail = nil }
            return result
        }
        return await submit(.sharing(workspace, producer, name, timeZone, enabled))
    }

    // Withdrawal is independent of publication, storage backoff and relay
    // health. Preparation reads local evidence and commit latches consent
    // before its first attempt to catch up with the relay.
    private func withdraw(workspace: UUID, producer: UUID) async -> Outcome {
        let generation = serial
        let timestamp = Int64(now().timeIntervalSince1970)
        let outcome = await engine.withdrawHistory(workspace: workspace, producer: producer, now: timestamp)
        if generation == serial, !paused, !explicitlyOff, await engine.legacyUsageEnabled {
            _ = try? await inspect(timestamp)
            schedule(after: outcome == .completed ? 1 : 30)
        } else if generation == serial, !state.enabled, !state.machines.isEmpty, let value = try? await discover(syncUsage: false) {
            // The switch is off here; the list of what is still shared is not.
            if generation == serial, !state.enabled { emit(value) }
        }
        return outcome
    }

    /// The membership, with what is still shared when the switch is off.
    private func discover(syncUsage: Bool) async throws -> SharedUsageState {
        var value = try await engine.discoverSummary(availability, syncUsage: syncUsage)
        if explicitlyOff { value.preference = .off }
        guard value.available, !value.enabled else { return value }
        do { value.machines = try await engine.withdrawableMachines(now: Int64(now().timeIntervalSince1970)) }
        catch {
            // A read that raced with a pull leaves the last list in place.
            value.machines = state.machines.filter { $0.sharing == .sharing || $0.sharing == .paused }
        }
        return value
    }

    public func answer(_ question: SharedUsageState.Question, sameMachine: Bool) async -> Outcome {
        await submit(.answer(question, sameMachine))
    }

    public func disable() async -> Outcome {
        guard availability.available else { return .failed("usage_unavailable") }
        guard !disabling else { return .busy }
        explicitlyOff = true
        followPolicy = .init()
        disabling = true
        defer { disabling = false }
        serial &+= 1
        let running = job
        let withdrawing = withdrawalTail?.task
        running?.cancel()
        timer?.cancel()
        timer = nil
        paused = true
        preview = nil
        last = nil
        failures = 0
        failedPublication = nil
        next = .distantPast
        var failure: Error?
        do { try await engine.setSummaryEnabled(false, availability: availability) }
        catch { failure = error }
        _ = await running?.value
        _ = await withdrawing?.value
        await publisher.configureSummaryLedger(nil)
        remote = nil
        // A failed detach must not resurrect the presentation. Retire
        // all earlier merge tickets, including in the failure case.
        var off = SharedUsageState(available: true)
        off.preference = .off
        if let discovered = try? await discover(syncUsage: false) { off = discovered }
        off.preference = .off
        off.enabled = false
        emit(off)
        do { try await ledger.retireSummary() }
        catch { failure = failure ?? error }
        if let failure { return fail(failure) }
        return .completed
    }

    public func suspend(usageSyncOff: Bool = false) async {
        paused = true
        serial &+= 1
        timer?.cancel()
        timer = nil
        job?.cancel()
        _ = await job?.value
        if let pending = withdrawalTail?.task {
            // The intent is durable before network I/O. Leave the serialized
            // tail alive, but stop waiting for it after a short grace period.
            let (stream, signal) = AsyncStream<Void>.makeStream()
            let deadline = Task {
                try? await Task.sleep(for: .milliseconds(250))
                signal.finish()
            }
            Task { _ = await pending.value; signal.finish() }
            for await _ in stream {}
            deadline.cancel()
        }
        preview = nil
        last = nil
        if failedPublication != nil { failures = 0 }
        failedPublication = nil
        completed = nil
        await engine.stopFollowingUsage()
        if usageSyncOff {
            let generation = serial
            await engine.pauseSummaryAccess()
            let discovered = try? await discover(syncUsage: false)
            guard generation == serial, paused else { return }
            var value = discovered ?? .init(available: availability.available)
            if explicitlyOff { value.preference = .off }
            emit(value)
        } else {
            emit(.init(available: availability.available))
        }
    }

    /// The host signals this after a pulled or locally published head.
    /// Repeated signals share the current run and a single trailing timer.
    public func signal() {
        guard availability.available, !disabling else { return }
        paused = false
        if job != nil || withdrawalTail != nil { schedule(after: 1); return }
        Task { _ = await submit(.automatic) }
    }

    private func schedule(after delay: TimeInterval) {
        guard !paused, timer == nil else { return }
        let generation = serial
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, delay))) } catch { return }
            await self?.wake(generation)
        }
    }
    private func wake(_ generation: UInt64) {
        guard generation == serial, !paused else { return }
        timer = nil
        signal()
    }

    private func submit(_ request: Request) async -> Outcome {
        guard availability.available else { return .failed("usage_unavailable") }
        if case .enable = request, !(await syncUsage()) { return .failed("usage_sync_disabled") }
        guard !disabling else { return .busy }
        guard job == nil, withdrawalTail == nil else { return .busy }
        if case .enable = request { explicitlyOff = false; paused = false }
        guard !paused else { return .failed("usage_paused") }
        let generation = serial
        let task = Task(priority: .utility) { [self] in
            do { return try await perform(request) }
            catch {
                if Task.isCancelled || serial != generation { return Outcome.failed("cancelled") }
                // The run that follows reads again and reports for itself.
                if case .restore = request { return Outcome.failed("usage_not_restored") }
                return fail(error)
            }
        }
        job = task
        let outcome = await task.value
        job = nil
        return outcome
    }

    public func reportRefreshFailure() {
        guard state.enabled else { return }
        _ = fail(SyncProtocolError("usage_refresh_failed"))
    }

    private func fail(_ error: Error) -> Outcome {
        if (error as? UsageAuthoritySnapshotError) == .notMember {
            preview = nil
            last = nil
            emit(.init(available: availability.available))
            return .failed("usage_not_member")
        }
        if let relay = error as? SyncRelayError, relay == .storagePressure { return storagePressure() }
        let code = (error as? SyncProtocolError)?.code ?? "usage_sync_failed"
        var value = state
        value.badge = .failed
        value.notice = .init(problem: .failure(code), action: .retry)
        emit(value)
        return .failed(code)
    }

    #if DEBUG
    func refreshMembership() async -> Outcome {
        guard availability.available, !disabling else { return .busy }
        paused = false
        return await submit(.automatic)
    }
    #endif

    private func perform(_ request: Request) async throws -> Outcome {
        try Task.checkCancellation()
        let allowed = await syncUsage()
        if case .restore = request {
            guard allowed, !explicitlyOff else { return .failed("usage_disabled") }
            let publishing = try await engine.restoreSummary(availability, localOnly: true)
            let following = publishing ? false : try await discover(syncUsage: true).following
            guard publishing || following else { return .failed("usage_disabled") }
            _ = try await inspect(Int64(now().timeIntervalSince1970), following: following)
            return .completed
        }
        if !allowed {
            guard case .automatic = request else { return .failed("usage_sync_disabled") }
            await engine.pauseSummaryAccess()
        }
        switch request {
        case .automatic, .retry:
            let eligible = allowed && !explicitlyOff
            let active = eligible ? try await engine.restoreSummary(availability) : false
            if !active {
                if case .retry = request { try await engine.pull() }
                let membership = try await discover(syncUsage: eligible)
                try Task.checkCancellation()
                if membership.following {
                    _ = try await inspect(Int64(now().timeIntervalSince1970), following: true)
                } else {
                    followPolicy = .init()
                    if state.enabled { try await ledger.retireSummary() }
                    emit(membership)
                }
                return .completed
            }
        default: break
        }
        if case .enable = request {
            if await engine.usagePublicationSuspended { try await engine.setSummaryEnabled(true, availability: availability) }
        } else if !(try await engine.restoreSummary(availability)) {
            return .failed("usage_disabled")
        }
        try Task.checkCancellation()
        let (workspace, local) = try await engine.summaryIdentity()
        var current = state
        current.preference = .on
        followPolicy = .init()
        current.following = false
        current.enabled = true
        current.localDevice = local
        emit(current)
        let snapshot = await engine.snapshot
        guard !(await engine.usagePublicationSuspended), snapshot.local == .current || snapshot.local == .unknown else {
            if [.revoked, .rejected].contains(snapshot.local) { emit(.init(available: true)) }
            else { current.badge = .offline; emit(current) }
            return .catchingUp
        }
        let date = now()
        let timestamp = Int64(date.timeIntervalSince1970)
        if case .automatic = request, failures > 0 {
            if next > date {
                schedule(after: next.timeIntervalSince(date))
                return .catchingUp
            }
            // Respect the cooldown even on a busy feed. Exhaustion applies
            // only to the last attempted evidence, never to a later head.
            if let failedPublication {
                let key = failedPublication.input.key
                if try await attempt(key, timestamp) != failedPublication {
                    failures = 0
                    self.failedPublication = nil
                }
            }
            if failures > 5 { return .catchingUp }
        }
        if remote == nil, FileManager.default.fileExists(atPath: remoteURL.path) {
            let opened = try RemoteUsageLedger(url: remoteURL, readOnly: true)
            await publisher.configureSummaryLedger(opened)
            remote = opened
        }
        if case .confirm(let id) = request {
            if completed == id { return .completed }
            guard var proposal = preview, proposal.id == id else { return .failed("usage_preview_expired") }
            if Self.previewExpired(created: proposal.plan.createdAt, now: timestamp) {
                preview = nil
                return try await perform(.takeOver)
            }
            if proposal.plan.requiresPriceConfirmation && !proposal.priceApproved {
                proposal.priceApproved = true
                if proposal.recovery {
                    proposal = Preview(id: UUID(), plan: proposal.plan, recovery: true, through: proposal.through, priceApproved: true)
                    preview = proposal
                    return prompt(proposal)
                }
            }
            preview = nil
            let key = try await engine.commitUsageClaim(proposal.plan, confirmPrice: proposal.priceApproved,
                confirmRestart: proposal.recovery, confirmLoss: proposal.recovery)
            completed = id
            return try await publish(key, at: timestamp, force: true, retry: false)
        }

        if case .automatic = request {
            if let pending = preview {
                let observed = try await SyncViewer(engine: engine).usageSummary()
                if observed?.authority?.digest == pending.plan.parentClaim { return .catchingUp }
                preview = nil
            }
        } else { preview = nil; try await engine.pull() }
        if case .retry = request {
            failures = 0
            failedPublication = nil
            next = .distantPast
            try await publisher.resumeSummaryForwarding()
        }
        if try await !engine.store.localUsageGrantIntents(workspace: workspace, device: local).isEmpty {
            try await engine.resumeUsageWithdrawals(now: timestamp)
        }
        try Task.checkCancellation()
        let read = try await inspect(timestamp)
        if case .sharing(let server, let producer, let name, let zone, let enabled) = request {
            let subject = UsageSummaryInput.subjectID(workspace: server.uuidString.lowercased(), producer: producer.uuidString.lowercased())
            let selected = read.subjects?.selected[subject]
            if enabled, let selected, selected.importer != local { return .failed("usage_other_importer") }
            let paused = read.subjects?.paused.contains(subject) == true
            if paused && enabled && read.subjects?.grants[subject]?.verifiedWithdrawals.isEmpty != false {
                return .failed("usage_sharing_paused")
            }
            if !paused && selected?.sharing == enabled { return .completed }
            if enabled {
                guard let remote, try await remote.machineSummaries(workspaceID: server, now: date)
                    .contains(where: { $0.producerID == producer }) else { return .failed("usage_machine_missing") }
            }
            let withdrawal = read.subjects?.grants[subject]?.verifiedWithdrawals.sorted().first
            try await engine.shareLegacyHistory(workspace: server, producer: producer, name: name,
                timeZone: zone, enabled: enabled, now: timestamp, restoring: withdrawal)
            let refreshed = try await inspect(timestamp)
            guard !enabled || refreshed.subjects?.selected[subject]?.importer == local else { return .failed("usage_other_importer") }
            guard refreshed.subjects?.paused.contains(subject) != true,
                  refreshed.subjects?.selected[subject]?.sharing == enabled else { return .failed("usage_sharing_paused") }
            schedule(after: 1)
            return .completed
        }
        if case .answer(let question, let same) = request {
            guard read.authority?.publisher == local else { return .failed("usage_decision_not_projector") }
            guard state.questions.contains(question) else {
                let decisions = try await engine.usageDecisions(now: timestamp)
                guard let via = decisions.subjects.selected[question.subject]?.legacyProducer,
                      let evidence = decisions.vias[via] else { return .failed("usage_decision_changed") }
                guard same ? evidence.contractWriter == question.writer : evidence.rejected.contains(question.writer)
                else { return .failed("usage_decision_changed") }
                return .completed
            }
            guard same ? question.canAnswerSame : question.canAnswerDifferent else {
                return .failed(question.kind == .confirmAgain ? "usage_decision_reconfirm_required" : "usage_decision_resolution")
            }
            let operation: UsageDecisionOperation
            if question.kind == .confirmAgain {
                operation = .reconfirm(subject: question.subject)
            } else if question.kind == .conflict, question.keepIfSame != nil || question.keepIfDifferent != nil {
                guard let keep = same ? question.keepIfSame : question.keepIfDifferent else {
                    return .failed("usage_decision_resolution")
                }
                operation = .resolve(subject: question.subject, keep: keep)
            } else {
                operation = same ? .bind(subject: question.subject, writer: question.writer)
                    : .reject(subject: question.subject, writer: question.writer)
            }
            let decision = try await engine.prepareUsageDecision(operation, now: timestamp)
            _ = try await engine.commitUsageDecision(decision)
            _ = try await inspect(timestamp)
            schedule(after: 1)
            return .completed
        }

        var explicit = false, retry = false
        switch request {
        case .takeOver, .recount: explicit = true
        case .retry: retry = true
        default: break
        }
        if read.status == .authorityConflict { return recovery(.conflict) }
        if read.status == .unsupportedVersion { return .failed("usage_update_required") }
        if case .takeOver = request, read.authority?.publisher == local, read.status == .current {
            return .completed
        }
        if let authority = read.authority, !explicit, authority.publisher != local {
            failures = 0
            failedPublication = nil
            next = .distantPast
            last = nil
            return .completed
        }
        if read.authority == nil, read.status == .recoveryRequired, !explicit { return recovery(.missingEvidence) }
        let key: UsageProjectorRunKey
        if let authority = read.authority, authority.publisher == local {
            key = .init(workspace: workspace, device: local, claimDigest: authority.digest)
        } else {
            let decision = try await engine.prepareUsageClaim(now: timestamp, allowPartialPrice: explicit)
            switch decision {
            case .waitingForPriceInput(let owner):
                var waiting = state
                waiting.waitingForPriceInput = owner
                waiting.badge = .catchingUp
                emit(waiting)
                return .catchingUp
            case .alreadyProjector(let existing): key = existing
            case .ready(let plan):
                // A peer may have won between the read and the drained preview.
                guard explicit || plan.parentClaim == nil else { return .completed }
                key = try await engine.commitUsageClaim(plan)
            case .confirmPrice(let plan):
                guard explicit else { return .completed }
                return prompt(.init(id: UUID(), plan: plan, recovery: false, through: nil))
            case .needsRecovery(let value):
                guard let plan = value.restart ?? value.takeover else { return recovery(.missingEvidence) }
                guard explicit else { return recovery(.loss) }
                return prompt(.init(id: UUID(), plan: plan, recovery: true, through: value.finalResultsUnverifiableThrough))
            case .authorityConflict, .epochOccupied, .inputConflict: return recovery(.conflict)
            default: return .catchingUp
            }
        }
        try Task.checkCancellation()
        return try await publish(key, at: timestamp, force: explicit || retry, retry: retry)
    }

    private func recovery(_ problem: SharedUsageState.Problem) -> Outcome {
        var value = state
        value.badge = .attention
        value.notice = .init(problem: problem, action: problem == .loss ? .takeOver : .useLocal)
        emit(value)
        return .failed(problem == .conflict ? "usage_authority_conflict" : "usage_recovery_required")
    }

    private func prompt(_ proposal: Preview) -> Outcome {
        preview = proposal
        var value = state
        value.waitingForPriceInput = proposal.plan.priceChange?.waitingOwner
        value.badge = .attention
        if proposal.plan.requiresPriceConfirmation && !proposal.priceApproved {
            guard let report = proposal.plan.priceChange?.difference?.comparison else { return .catchingUp }
            value.notice = .init(problem: .price, action: .reviewPrice)
            emit(value)
            return .confirmPrice(proposal.id, .init(from: report.firstDay, previousMicros: report.previousMicros,
                proposedMicros: report.proposedMicros, priceEffect: report.priceEffect, otherEffect: report.unattributedMicros,
                partial: report.partial, dailyAmountsChanged: report.dailyAmountsChanged))
        }
        value.notice = .init(problem: .loss, action: .reviewLoss)
        emit(value)
        return .confirmLoss(proposal.id, through: proposal.through)
    }

    func inputs(_ key: UsageProjectorRunKey, _ timestamp: Int64) async throws -> Input {
        try await attempt(key, timestamp).input
    }

    private func attempt(_ key: UsageProjectorRunKey, _ timestamp: Int64) async throws -> Attempt {
        let mark = try await engine.store.usageSummaryReadMark(includeDevice: true)
        guard let roster = await engine.context?.pin?.latest else { throw UsageAuthoritySnapshotError.notMember }
        let evidence = try await engine.store.usageAuthorityLocalEvidence(roster: roster, mark: mark)
        let input = try Input(key: key, heads: mark.visibleUsage, controls: mark.visibleSummary, roster: mark.roster,
                         devices: evidence.devices, day: (timestamp - 36000) / 86400, pricing: UsageAuthorityPricing.current())
        return Attempt(input: input, mark: mark)
    }

    private func publish(_ key: UsageProjectorRunKey, at timestamp: Int64, force: Bool, retry: Bool) async throws -> Outcome {
        let attempted = try await attempt(key, timestamp)
        let fingerprint = attempted.input
        if !force, fingerprint == last { return .completed }
        if !force, next > now() { schedule(after: next.timeIntervalSince(now())); return .catchingUp }
        let stop = try await engine.store.usagePublicationStorageStop(for: .init(run: key))
        if stop != nil && !retry && (failures == 0 || failures > 5) { return storagePressure(attempt: attempted) }
        let start = ContinuousClock.now
        try Task.checkCancellation()
        let action: UsagePublicationAction
        do {
            #if DEBUG
            if waitingForEvidenceForTest {
                waitingAttempts += 1
                action = storageWaitForTest ? .waitForStorageResume : .waitForEvidence
            } else {
                action = try await engine.publishUsage(key, now: timestamp, refresh: true, resume: stop)
            }
            #else
            action = try await engine.publishUsage(key, now: timestamp, refresh: true, resume: stop)
            #endif
        } catch SyncRelayError.storagePressure { return storagePressure(attempt: attempted, elapsed: start.duration(to: .now)) }
        catch {
            if !Task.isCancelled {
                failedPublication = attempted
                delayPublication(start.duration(to: .now))
            }
            throw error
        }
        try Task.checkCancellation()
        switch action {
        case .waitForStorageResume, .retireRetainingStorageStop: return storagePressure(attempt: attempted, elapsed: start.duration(to: .now))
        case .reclaimAdopted:
            let duration = UsageRefreshPolicy.rest(after: start.duration(to: .now))
            next = now().addingTimeInterval(duration / .seconds(1))
            failures = 0
            failedPublication = nil
            timer?.cancel()
            timer = nil
            let read = try await inspect(timestamp)
            guard read.authority?.digest == key.claimDigest, read.accepted?.manifest.claim == key.claimDigest else {
                last = nil
                return .catchingUp
            }
            let after = try await inputs(key, timestamp)
            // Never mark an input that arrived during publication as consumed.
            var peerControls = fingerprint.controls
            peerControls[key.device] = after.controls[key.device]
            if fingerprint.key == after.key && fingerprint.heads == after.heads && fingerprint.pricing == after.pricing &&
                peerControls == after.controls && fingerprint.roster == after.roster && fingerprint.devices == after.devices {
                last = after
            } else { last = nil; schedule(after: next.timeIntervalSince(now())) }
            return .completed
        case .recover, .inconsistentPending: return recovery(.missingEvidence)
        case .retire, .retireAndSettle, .suspend:
            last = nil
            next = now().addingTimeInterval(UsageRefreshPolicy.rest(after: start.duration(to: .now)) / .seconds(1))
            return .catchingUp
        default:
            failedPublication = attempted
            delayPublication(start.duration(to: .now))
            return .catchingUp
        }
    }

    static func previewExpired(created: Int64, now: Int64) -> Bool {
        now < created || now - created > 3600
    }

    static func retryDelay(attempt: Int, elapsed: Duration) -> TimeInterval? {
        guard let delay = storageDelay(attempt: attempt) else { return nil }
        return max(delay, UsageRefreshPolicy.rest(after: elapsed) / .seconds(1))
    }

    private func delayPublication(_ elapsed: Duration) {
        failures += 1
        timer?.cancel()
        timer = nil
        var value = state
        value.nextRetry = nil
        if let delay = Self.retryDelay(attempt: failures, elapsed: elapsed) {
            next = now().addingTimeInterval(delay)
            value.nextRetry = next
            schedule(after: delay)
        } else {
            value.badge = .attention
            value.notice = .init(problem: .failure("usage_retry_exhausted"), action: .retry)
        }
        emit(value)
    }

    static func storageDelay(attempt: Int) -> TimeInterval? {
        guard (1...5).contains(attempt) else { return nil }
        return TimeInterval(30 << (attempt - 1))
    }

    private func storagePressure(attempt: Attempt? = nil, elapsed: Duration = .zero) -> Outcome {
        failedPublication = attempt
        delayPublication(elapsed)
        var value = state
        value.badge = .attention
        value.notice = .init(problem: .storage, action: .retry)
        emit(value)
        return .failed("storage_pressure")
    }

    var localAsOf: Date? { localWatermark?.at }

    func basisForRead(_ read: SyncUsageSummary.ReadResult?, following: Bool) async throws -> UsageFollowPolicy.Decision {
        let (workspace, device) = try await engine.summaryIdentity()
        let writer = try await engine.store.head(.init(workspace: workspace, collection: "usage", owner: device), phase: .writer)
        let inputs = read?.accepted?.manifest.inputs ?? []
        let mark = try await engine.store.usageSummaryReadMark()
        let active = await engine.context?.pin?.latest?.devices
        var lag: [String: Int64] = [:]
        func compare(_ owner: String, _ head: SyncHead) {
            let included = inputs.first { $0.owner == owner }
            if head.number > (included?.number ?? 0) ||
                (head.number == included?.number && head.checkpoint.hash != included?.hash) {
                lag[owner] = included?.number ?? 0
            }
        }
        for (owner, bytes) in mark.visibleUsage where active?[owner]?.active == true {
            compare(owner, try SyncHead(SyncJSON.parse(bytes)))
        }
        if let writer { compare(device, writer) }
        if await publisher.hasUnpublishedUsage() {
            lag[device] = inputs.first { $0.owner == device }?.number ?? 0
        }
        let clock = await engine.usageObservationTime
        let revision = await ledger.localContentRevision()
        try Task.checkCancellation()
        if localWatermark?.heads != mark.visibleUsage || localWatermark?.revision != revision {
            localWatermark = (mark.visibleUsage, revision, now())
        }
        // A command-side inspection must not reset a follower's debt.
        // Explicit badge observations have a separate lifetime.
        if !following {
            return explicitBadgePolicy.evaluate(device: device, following: false, now: clock, lag: lag,
                status: read?.status, accepted: read?.accepted != nil)
        }
        return followPolicy.evaluate(device: device, following: true, now: clock, lag: lag,
                                     status: read?.status, accepted: read?.accepted != nil)
    }

    private func inspect(_ timestamp: Int64, following: Bool = false) async throws -> SyncUsageSummary.ReadResult {
        guard let read = try await SyncViewer(engine: engine).usageSummary() else { throw UsageAuthoritySnapshotError.closed }
        let snapshot = await engine.snapshot
        let (_, local) = try await engine.summaryIdentity()
        let peer = await engine.usageFollower?.publisher
        let owner = read.authority?.publisher ?? read.accepted?.owner ?? peer
        let detail = snapshot.details.first { $0.id == owner }
        var value = SharedUsageState(available: true)
        value.preference = following ? .automatic : .on
        value.following = following
        value.enabled = true
        value.localDevice = local
        value.publisher = owner
        value.publisherName = detail?.name
        value.isPublisher = owner == local
        value.generatedAt = read.accepted.map { Date(timeIntervalSince1970: Double($0.manifest.generatedAt)) }
        let decision = try await basisForRead(read, following: following)
        value.basis = decision.basis
        value.fallbackReason = decision.reason
        value.asOf = decision.basis == .shared ? value.generatedAt : localWatermark?.at
        let freshGap = read.status == .behind && read.verifiedInputGap && decision.withinGrace &&
            read.accepted?.manifest.claim == read.authority?.digest
        value.badge = (read.status == .current || freshGap) && !decision.behind && decision.reason == nil
            ? .current : .catchingUp
        if owner != local, let owner {
            value.applyPresence(snapshot.devices[owner] ?? detail?.state ?? .unknown)
        }
        var machines: [String: SharedUsageState.Machine] = [:]
        if let remote {
            for item in try await remote.historicalMachineSummaries(workspaceID: nil) where item.platform.lowercased().contains("linux") {
                let id = UsageSummaryInput.subjectID(workspace: item.workspaceID.uuidString.lowercased(),
                                                      producer: item.producerID.uuidString.lowercased())
                machines[id] = .init(id: id, workspace: item.workspaceID, producer: item.producerID, name: item.alias, importer: nil, sharing: .localOnly)
            }
        }
        if let subjects = read.subjects {
            for (id, subject) in subjects.selected where subject.legacyProducer != nil {
                guard let machine = SharedUsageState.Machine(subject, paused: subjects.paused.contains(id)) else { continue }
                machines[id] = machine
            }
        }
        value.machines = machines.values.sorted { $0.id < $1.id }
        if let accepted = read.accepted {
            for record in try accepted.states.map(SyncUsageSummary.state) { value.recordHistory(record) }
        }
        switch read.status {
        case .authorityConflict: value.notice = .init(problem: .conflict, action: .useLocal)
        case .recoveryRequired: value.notice = .init(problem: .missingEvidence, action: following ? .enable : .takeOver)
        case .unsupportedVersion: value.notice = .init(problem: .unsupported, action: .updateApp)
        case .stopped: value.notice = .init(problem: .removed, action: following ? .enable : .takeOver)
        default: break
        }
        if let owner, value.notice == nil, decision.reason == nil {
            let decision = try await engine.summaryDecisions(timestamp)
            value.questions = Self.questions(decision)
            if !value.questions.isEmpty {
                value.notice = .init(problem: .decision, action: owner == local ? .answer : .waitForOwner(owner))
            }
        }
        if following && decision.reason != nil {
            value.notice = nil
            if value.badge != .offline && value.badge != .asleep { value.badge = .catchingUp }
        }
        if value.notice != nil { value.badge = .attention }
        try Task.checkCancellation()
        emit(value)
        return read
    }
}

extension UsageSummaryService {
    static func questions(_ decision: UsageDecisionState) -> [SharedUsageState.Question] {
        let valid = SyncUsageSummary.validHandoffs(decision.input)
        return decision.resolved.writers.values.sorted { $0.id < $1.id }.compactMap { writer in
            guard let kind = SharedUsageState.Question.Kind(rawValue: writer.link), let via = writer.via,
                  let subject = decision.resolved.subjects.selected.values.first(where: { $0.legacyProducer == via && $0.sharing })
            else { return nil }
            let evidence = decision.resolved.vias[via]
            let marker = decision.input.devices.first(where: { $0.id == writer.id })?.marker
            guard let from = evidence?.evidence?.hour ?? marker?.hour ?? writer.heldFrom ?? evidence?.conflictFrom else { return nil }
            var question = SharedUsageState.Question(subject: subject.subject, writer: writer.id, from: from, kind: kind)
            if kind == .conflict, let evidence, evidence.conflict {
                let tips = evidence.tips.sorted().compactMap { valid[$0] }
                question.keepIfSame = tips.first { $0.writer == writer.id && $0.binding == "bind" }?.digest
                question.keepIfDifferent = tips.first { $0.writer == writer.id && $0.binding == "reject" }?.digest
                question.canAnswerSame = question.keepIfSame != nil
                question.canAnswerDifferent = question.keepIfDifferent != nil
            } else if kind == .confirmAgain {
                question.canAnswerDifferent = false
                question.canAnswerSame = evidence?.awaitingEvidence == true &&
                    evidence?.contractWriter == writer.id
            } else if kind == .conflict, evidence?.contractWriter != nil {
                question.canAnswerSame = false
            }
            return question
        }
    }
}
