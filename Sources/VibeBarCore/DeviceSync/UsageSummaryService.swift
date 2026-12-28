import Foundation

/// Per-Mac control plane. Only the opt-in bit is new durable state.
/// Receipts, epochs, consent intents and resumable plans stay in SyncStore.
public actor UsageSummaryService {
    public typealias Outcome = SharedUsageResult
    private let engine: DeviceSyncEngine
    private let publisher: SyncUsagePublisher
    private let ledger: UsageEventLedger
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
    private var next = Date.distantPast
    private var failures = 0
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
         home: String, availability: UsageSummaryAvailability, clock: @escaping @Sendable () -> Date) {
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
        case enable, automatic, takeOver, recount, retry, confirm(UUID)
        case sharing(UUID, UUID, String, String, Bool)
        case answer(SharedUsageState.Question, Bool)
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
            guard availability.available, !disabling, !explicitlyOff else { return .failed("usage_disabled") }
            // Reserve before suspending. Drain the cancelled publication,
            // then serialize withdrawals without dropping a second subject.
            let generation = serial
            let id = UUID()
            let previous = withdrawalTail?.task ?? job
            job?.cancel()
            let task = Task { [self] () -> Outcome in
                _ = await previous?.value
                guard !Task.isCancelled, serial == generation else { return .failed("cancelled") }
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
        guard availability.available, !disabling, !explicitlyOff else { return .failed("usage_disabled") }
        let generation = serial
        let subject = UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(),
                                                  producer: producer.uuidString.lowercased())
        let timestamp = Int64(now().timeIntervalSince1970)
        do {
            guard try await engine.restoreSummary(availability, localOnly: true),
                  generation == serial else { return .failed("usage_disabled") }
            let plan: UsageDecisionPlan
            do { plan = try await engine.prepareUsageDecision(.withdraw(subject: subject), now: timestamp) }
            catch let error as SyncProtocolError where error.code == "usage_decision_withdrawal" {
                let decision = try await engine.summaryDecisions(timestamp)
                if decision.resolved.subjects.selected[subject]?.sharing != true { return .completed }
                throw error
            }
            guard generation == serial else { return .failed("cancelled") }
            do { _ = try await engine.commitUsageDecision(plan) }
            catch {
                guard generation == serial else { return .failed("cancelled") }
                let (group, device) = try await engine.summaryIdentity()
                let intents = try await engine.store.localUsageGrantIntents(workspace: group, device: device)
                guard intents.contains(where: { $0["subject"]?.text == subject }) else { throw error }
                if !paused {
                    _ = try? await inspect(timestamp)
                    schedule(after: 30)
                }
                return .catchingUp
            }
            guard generation == serial else { return .failed("cancelled") }
            if !paused {
                _ = try await inspect(timestamp)
                schedule(after: 1)
            }
            return .completed
        } catch {
            guard generation == serial, !paused else { return .failed("usage_paused") }
            return fail(error)
        }
    }

    public func answer(_ question: SharedUsageState.Question, sameMachine: Bool) async -> Outcome {
        await submit(.answer(question, sameMachine))
    }

    public func disable() async -> Outcome {
        guard availability.available else { return .failed("usage_unavailable") }
        guard !disabling else { return .catchingUp }
        explicitlyOff = true
        disabling = true
        defer { disabling = false }
        serial &+= 1
        let running = job
        let withdrawing = withdrawalTail?.task
        withdrawing?.cancel()
        running?.cancel()
        timer?.cancel()
        timer = nil
        paused = true
        preview = nil
        last = nil
        failures = 0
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
        emit(.init(available: true))
        do { try await ledger.retireSummary() }
        catch { failure = failure ?? error }
        if let failure { return fail(failure) }
        return .completed
    }

    public func suspend() async {
        paused = true
        serial &+= 1
        timer?.cancel()
        timer = nil
        job?.cancel()
        withdrawalTail?.task.cancel()
        _ = await job?.value
        _ = await withdrawalTail?.task.value
        preview = nil
        last = nil
        completed = nil
        emit(.init(available: availability.available))
    }

    /// The host signals this after a pulled or locally published head.
    /// Repeated signals share the current run and a single trailing timer.
    public func signal() {
        guard availability.available, !disabling, !explicitlyOff else { return }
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
        guard !disabling else { return .catchingUp }
        if case .enable = request { explicitlyOff = false; paused = false }
        guard !paused else { return .failed("usage_paused") }
        guard job == nil, withdrawalTail == nil else { return .catchingUp }
        let generation = serial
        let task = Task(priority: .utility) { [self] in
            do { return try await perform(request) }
            catch {
                if Task.isCancelled || serial != generation { return Outcome.failed("cancelled") }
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

    private func perform(_ request: Request) async throws -> Outcome {
        try Task.checkCancellation()
        if case .enable = request {
            if !(await engine.legacyUsageEnabled) { try await engine.setSummaryEnabled(true, availability: availability) }
        } else if !(try await engine.restoreSummary(availability)) {
            return .failed("usage_disabled")
        }
        try Task.checkCancellation()
        let (workspace, local) = try await engine.summaryIdentity()
        var current = state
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
            if failures > 5 { return .catchingUp }
            if next > date {
                schedule(after: next.timeIntervalSince(date))
                return .catchingUp
            }
        }
        if remote == nil, FileManager.default.fileExists(atPath: remoteURL.path) {
            let opened = try RemoteUsageLedger(url: remoteURL, readOnly: true)
            await publisher.configureSummaryLedger(opened)
            remote = opened
        }
        if case .confirm(let id) = request {
            if completed == id { return .completed }
            guard var proposal = preview, proposal.id == id else { return .failed("usage_preview_expired") }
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
            if selected?.sharing == enabled || (selected == nil && !enabled) { return .completed }
            if enabled {
                guard let remote, try await remote.machineSummaries(workspaceID: server, now: date)
                    .contains(where: { $0.producerID == producer }) else { return .failed("usage_machine_missing") }
            }
            let withdrawal = read.subjects?.grants[subject]?.verifiedWithdrawals.sorted().first
            try await engine.shareLegacyHistory(workspace: server, producer: producer, name: name,
                timeZone: zone, enabled: enabled, now: timestamp, restoring: withdrawal)
            let refreshed = try await inspect(timestamp)
            guard !enabled || refreshed.subjects?.selected[subject]?.importer == local else { return .failed("usage_other_importer") }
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
            let decision = try await engine.prepareUsageDecision(same
                ? .bind(subject: question.subject, writer: question.writer)
                : .reject(subject: question.subject, writer: question.writer), now: timestamp)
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
            next = .distantPast
            last = nil
            return .completed
        }
        if read.authority == nil, read.status == .recoveryRequired, !explicit { return recovery(.missingEvidence) }
        let key: UsageProjectorRunKey
        if let authority = read.authority, authority.publisher == local {
            key = .init(workspace: workspace, device: local, claimDigest: authority.digest)
        } else {
            let decision = try await engine.prepareUsageClaim(now: timestamp)
            switch decision {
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
        value.badge = .attention
        if proposal.plan.requiresPriceConfirmation && !proposal.priceApproved {
            guard let report = proposal.plan.priceChange?.difference?.comparison else { return .catchingUp }
            value.notice = .init(problem: .price, action: .reviewPrice)
            emit(value)
            return .confirmPrice(proposal.id, .init(from: report.firstDay, previousMicros: report.previousMicros,
                proposedMicros: report.proposedMicros, priceEffect: report.priceEffect, otherEffect: report.unattributedMicros))
        }
        value.notice = .init(problem: .loss, action: .reviewLoss)
        emit(value)
        return .confirmLoss(proposal.id, through: proposal.through)
    }

    func inputs(_ key: UsageProjectorRunKey, _ timestamp: Int64) async throws -> Input {
        let mark = try await engine.store.usageSummaryReadMark(includeDevice: true)
        guard let roster = await engine.context?.pin?.latest else { throw UsageAuthoritySnapshotError.notMember }
        let evidence = try await engine.store.usageAuthorityLocalEvidence(roster: roster, mark: mark)
        return try .init(key: key, heads: mark.visibleUsage, controls: mark.visibleSummary, roster: mark.roster,
                         devices: evidence.devices, day: (timestamp - 36000) / 86400, pricing: UsageAuthorityPricing.current())
    }

    private func publish(_ key: UsageProjectorRunKey, at timestamp: Int64, force: Bool, retry: Bool) async throws -> Outcome {
        let fingerprint = try await inputs(key, timestamp)
        if !force, fingerprint == last { return .completed }
        if !force, next > now() { schedule(after: next.timeIntervalSince(now())); return .catchingUp }
        let stop = try await engine.store.usagePublicationStorageStop(for: .init(run: key))
        if stop != nil && !retry && (failures == 0 || failures > 5) { return storagePressure() }
        let start = ContinuousClock.now
        try Task.checkCancellation()
        let action: UsagePublicationAction
        do {
            action = try await engine.publishUsage(key, now: timestamp, refresh: true, resume: stop)
        } catch SyncRelayError.storagePressure { return storagePressure() }
        try Task.checkCancellation()
        switch action {
        case .waitForStorageResume, .retireRetainingStorageStop: return storagePressure()
        case .reclaimAdopted:
            let duration = UsageRefreshPolicy.rest(after: start.duration(to: .now))
            next = now().addingTimeInterval(duration / .seconds(1))
            failures = 0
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
        case .retire, .retireAndSettle, .suspend, .holdPending, .settlePassively:
            last = nil
            return .catchingUp
        default:
            schedule(after: 15)
            return .catchingUp
        }
    }

    static func storageDelay(attempt: Int) -> TimeInterval? {
        guard (1...5).contains(attempt) else { return nil }
        return TimeInterval(30 << (attempt - 1))
    }

    private func storagePressure() -> Outcome {
        failures += 1
        var value = state
        value.badge = .attention
        value.notice = .init(problem: .storage, action: .retry)
        timer?.cancel()
        timer = nil
        if let delay = Self.storageDelay(attempt: failures) {
            next = now().addingTimeInterval(delay)
            value.nextRetry = next
            schedule(after: delay)
        } else { value.nextRetry = nil }
        emit(value)
        return .failed("storage_pressure")
    }

    private func inspect(_ timestamp: Int64) async throws -> SyncUsageSummary.ReadResult {
        guard let read = try await SyncViewer(engine: engine).usageSummary() else { throw UsageAuthoritySnapshotError.closed }
        let snapshot = await engine.snapshot
        let (_, local) = try await engine.summaryIdentity()
        let owner = read.authority?.publisher ?? read.accepted?.owner
        let detail = snapshot.details.first { $0.id == owner }
        var value = SharedUsageState(available: true)
        value.enabled = true
        value.localDevice = local
        value.publisher = owner
        value.publisherName = detail?.name
        value.isPublisher = owner == local
        value.generatedAt = read.accepted.map { Date(timeIntervalSince1970: Double($0.manifest.generatedAt)) }
        value.badge = read.status == .current ? .current : .catchingUp
        if owner != local, let owner {
            switch snapshot.devices[owner] ?? detail?.state ?? .unknown {
            case .asleep, .stale, .relayUnreachable: value.badge = .offline
            case .revoked, .rejected: value.notice = .init(problem: .removed, action: .takeOver)
            default: break
            }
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
                let status: SharedUsageState.Machine.Sharing = subjects.paused.contains(id)
                    ? .paused : (subject.sharing ? .sharing : .withdrawn)
                guard let server = subject.legacyWorkspace.flatMap(UUID.init),
                      let producer = subject.legacyProducer.flatMap(UUID.init) else { continue }
                machines[id] = .init(id: id, workspace: server, producer: producer, name: subject.name, importer: subject.importer, sharing: status)
            }
        }
        value.machines = machines.values.sorted { $0.id < $1.id }
        if let accepted = read.accepted {
            for state in try accepted.states.map(SyncUsageSummary.state)
            where state.earlierMissing || state.partialFrom != nil || !state.gaps.isEmpty || state.history == "check_failed" {
                value.incomplete.insert(state.subject)
            }
        }
        switch read.status {
        case .authorityConflict: value.notice = .init(problem: .conflict, action: .useLocal)
        case .recoveryRequired: value.notice = .init(problem: .missingEvidence, action: .takeOver)
        case .unsupportedVersion: value.notice = .init(problem: .unsupported, action: .updateApp)
        case .stopped: value.notice = .init(problem: .removed, action: .takeOver)
        default: break
        }
        if let owner, value.notice == nil {
            let decision = try await engine.summaryDecisions(timestamp)
            for writer in decision.resolved.writers.values.sorted(by: { $0.id < $1.id })
            where writer.held && writer.link == "waiting" {
                guard let via = writer.via,
                      let subject = decision.resolved.subjects.selected.values.first(where: { $0.legacyProducer == via && $0.sharing }),
                      let from = decision.input.devices.first(where: { $0.id == writer.id })?.marker?.hour else { continue }
                value.questions.append(.init(subject: subject.subject, writer: writer.id, from: from))
            }
            if !value.questions.isEmpty {
                value.notice = .init(problem: .decision, action: owner == local ? .answer : .waitForOwner(owner))
            }
        }
        if value.notice != nil { value.badge = .attention }
        try Task.checkCancellation()
        emit(value)
        return read
    }
}
