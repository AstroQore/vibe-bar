import Foundation

/// All amounts use signed micro-USD. Day strings are published civil labels.
public struct SharedUsageState: Sendable, Equatable {
    public enum Basis: String, Sendable { case local, shared }
    public enum FallbackReason: String, Sendable { case newerUsage, missingEvidence, recoveryRequired }
    public internal(set) var basis: Basis = .local
    public internal(set) var asOf: Date?
    public internal(set) var fallbackReason: FallbackReason?
    public enum Preference: Sendable, Equatable { case automatic, on, off }
    public enum History: Sendable, Equatable { case importing, missing, unverified }
    public internal(set) var preference: Preference = .automatic
    public internal(set) var following = false
    public internal(set) var history: [String: History] = [:]
    public enum Badge: Sendable, Equatable { case current, catchingUp, asleep, offline, attention, failed }
    public enum Action: Sendable, Equatable {
        case retry, enable, takeOver, reviewPrice, reviewLoss, answer, updateApp, useLocal, waitForOwner(String)
    }
    public enum Problem: Sendable, Equatable {
        case storage, conflict, missingEvidence, unsupported, decision, price, loss, removed, failure(String)
    }
    public struct Notice: Sendable, Equatable {
        public let problem: Problem
        public let action: Action
    }
    public struct Machine: Sendable, Equatable, Identifiable {
        public enum Sharing: Sendable, Equatable { case localOnly, sharing, withdrawn, paused }
        public let id: String
        public let workspace: UUID
        public let producer: UUID
        public let name: String
        public let importer: String?
        public let sharing: Sharing

        init(id: String, workspace: UUID, producer: UUID, name: String, importer: String?, sharing: Sharing) {
            self.id = id
            self.workspace = workspace
            self.producer = producer
            self.name = name
            self.importer = importer
            self.sharing = sharing
        }

        /// A machine whose history the group knows; `nil` for any other subject.
        init?(_ subject: UsageSummaryInput.SubjectRevision, paused: Bool) {
            guard let workspace = subject.legacyWorkspace.flatMap(UUID.init),
                  let producer = subject.legacyProducer.flatMap(UUID.init) else { return nil }
            self.init(id: subject.subject, workspace: workspace, producer: producer, name: subject.name,
                      importer: subject.importer, sharing: paused ? .paused : subject.sharing ? .sharing : .withdrawn)
        }
    }
    public struct Question: Sendable, Equatable {
        public let subject: String
        public let writer: String
        public enum Kind: String, Sendable { case waiting, conflict, confirmAgain = "confirm_again" }
        public let from: Int64
        public internal(set) var kind: Kind = .waiting
        public internal(set) var keepIfSame: String?
        public internal(set) var keepIfDifferent: String?
        public internal(set) var canAnswerSame = true
        public internal(set) var canAnswerDifferent = true
    }
    public internal(set) var revision: UInt64 = 0
    public let available: Bool
    public internal(set) var localDevice: String?
    public internal(set) var enabled = false
    public internal(set) var waitingForPriceInput: String?
    public internal(set) var publisher: String?
    public internal(set) var publisherName: String?
    public internal(set) var isPublisher = false
    public internal(set) var generatedAt: Date?
    public internal(set) var badge: Badge = .catchingUp
    public internal(set) var notice: Notice?
    public internal(set) var machines: [Machine] = []
    public internal(set) var questions: [Question] = []
    public internal(set) var incomplete: Set<String> = []
    public internal(set) var nextRetry: Date?
    mutating func applyPresence(_ presence: SyncDeviceState) {
        switch presence {
        case .asleep: badge = .asleep
        case .stale, .relayUnreachable: badge = .offline
        case .revoked, .rejected: notice = .init(problem: .removed, action: preference == .on ? .takeOver : .enable)
        default: break
        }
    }

    mutating func recordHistory(_ state: UsageSummaryState) {
        let status: History
        if state.history == "importing" { status = .importing }
        else if state.earlierMissing || state.history == "gap" || !state.gaps.isEmpty { status = .missing }
        else if state.partialFrom != nil || state.history == "check_failed" || state.history == "unknown" { status = .unverified }
        else { return }
        incomplete.insert(state.subject)
        history[state.subject] = status
    }
    package func retainingAppliedView(_ current: Self) -> Self {
        var next = self
        next.basis = current.basis
        next.asOf = current.asOf
        next.fallbackReason = current.fallbackReason
        return next
    }

    package func applying(_ contribution: DeviceSyncCostContribution) -> Self {
        var next = self
        next.basis = contribution.appliedBasis
        next.asOf = contribution.appliedAsOf
        next.fallbackReason = contribution.appliedFallback
        return next
    }

    public static let unavailable = Self(available: false)
}

public enum SharedUsageResult: Equatable, Sendable {
    public struct Price: Equatable, Sendable {
        public let from: String?
        public let previousMicros: Int64
        public let proposedMicros: Int64
        public let priceEffect: Int64?
        public let otherEffect: Int64
        public internal(set) var partial = false
        public internal(set) var dailyAmountsChanged = false
    }
    case busy
    case completed
    case confirmPrice(UUID, Price)
    case confirmLoss(UUID, through: String?)
    case catchingUp
    case failed(String)
}

extension DeviceSyncEngine {
    func summaryIdentity() throws -> (String, String) {
        guard let current = context, current.configuration.phase == .member,
              current.pin?.latest?.devices[current.device]?.active == true else {
            throw UsageAuthoritySnapshotError.notMember
        }
        try Self.requireFull(current)
        return (current.workspace, current.device)
    }

    func setSummaryEnabled(_ enabled: Bool, availability: UsageSummaryAvailability) async throws {
        guard availability.available else { throw SyncProtocolError("usage_unavailable") }
        usageFollower = nil
        if !enabled {
            let scope = usageSummaryScope
            let identity = try? summaryIdentity()
            usageSummaryScope = nil
            usageClaimRetry = nil
            publicationPrice = nil
            await store.closeUsageReadConnections()
            // stop() discards the engine context. The persisted membership
            // still identifies the local preference after a privacy pause.
            let config = try await store.metadata("configuration")
            guard let workspace = scope?.workspace ?? identity?.0 ?? config?["workspace"]?.text,
                  let owner = scope?.owner ?? identity?.1 ?? config?["device"]?.text else {
                throw SyncProtocolError("usage_disable_identity_missing")
            }
            try await store.saveSummaryChoice(workspace: workspace, device: owner, enabled: false)
            return
        }
        guard usageSyncAllowed() else { throw SyncProtocolError("usage_sync_disabled") }
        let (workspace, owner) = try summaryIdentity()
        // The caller supplies the running build's policy. A cold engine
        // has not yet installed it. Explicit opt-out still fences replay.
        usageAvailability = availability
        if try await summaryExplicitlyDisabled() {
            // Settle an interrupted envelope while its no-replay fence still applies.
            try await exclusive { try await flush("usage") }
        }
        try await store.saveSummaryChoice(workspace: workspace, device: owner, enabled: true)
        guard context?.workspace == workspace, context?.device == owner else { throw UsageAuthoritySnapshotError.changing }
        usageSummaryScope = (workspace, owner)
        usageAuthorityReadsPaused = false
        try await ensureCurrentCollections()
    }

    func stopFollowingUsage() {
        usageFollower = nil
    }

    func pauseSummaryAccess() async {
        usageFollower = nil
        usageSummaryScope = nil
        usageClaimRetry = nil
        publicationPrice = nil
        await store.closeUsageReadConnections()
    }

    func discoverSummary(_ availability: UsageSummaryAvailability, syncUsage: Bool) async throws -> SharedUsageState {
        guard availability.available else { return .unavailable }
        let (workspace, device) = try summaryIdentity()
        let off = try await store.metadata("usage_local_off") == .bool(true)
        let saved = off ? .bool(false) : try await store.metadata("usage_enabled/\(workspace)/\(device)")
        var value = SharedUsageState(available: true)
        value.localDevice = device
        value.preference = saved == .bool(true) || legacyUsageEnabled ? .on : saved == nil ? .automatic : .off
        guard let pin = context?.pin, let roster = pin.latest,
              roster.devices[device]?.reads(SyncCollection.usageSummary) == true else {
            usageFollower = nil
            return value
        }
        let mark = try await store.usageSummaryReadMark()
        let previous = try await store.acceptedUsageSummary(workspace: workspace)
        let controls = try await SyncViewer(engine: self).usageSummaryControls(pin: pin, mark: mark, previous: previous)
        try Task.checkCancellation()
        guard context?.pin?.latest?.hash == roster.hash, context?.device == device,
              try await store.usageSummaryReadMark() == mark else { throw UsageAuthoritySnapshotError.changing }
        usageFollower = nil
        guard let owner = controls?.authority.current?.publisher else { return value }
        guard roster.devices[owner]?.active == true else {
            if syncUsage && value.preference == .automatic {
                value.notice = .init(problem: .removed, action: .enable)
                value.badge = .attention
            }
            return value
        }
        value.publisher = owner
        value.isPublisher = device == owner
        value.publisherName = snapshot.details.first { $0.id == owner }?.name
        if syncUsage && usageSyncAllowed() && value.preference == .automatic && owner != device {
            usageFollower = (workspace, device, owner)
            value.following = true
            value.enabled = true
        }
        return value
    }

    /// Machines whose sharing can still be withdrawn. Withdrawal does not
    /// depend on this Mac's switch, so neither does the list of them.
    func withdrawableMachines(now: Int64) async throws -> [SharedUsageState.Machine] {
        _ = try summaryIdentity()
        guard let current = context else { throw UsageAuthoritySnapshotError.notMember }
        let subjects = try await usageDecisionState(current, now: now, allowMissingAccepted: true).resolved.subjects
        return subjects.selected.values.filter { subjects.grants[$0.subject]?.verifiedWithdrawals.isEmpty == true }
            .compactMap { SharedUsageState.Machine($0, paused: subjects.paused.contains($0.subject)) }
            .filter { $0.sharing != .withdrawn }
            .sorted { $0.id < $1.id }
    }

    func restoreSummary(_ availability: UsageSummaryAvailability, localOnly: Bool = false) async throws -> Bool {
        guard availability.available, usageSyncAllowed() else { return false }
        let (workspace, owner) = try summaryIdentity()
        if try await store.metadata("usage_local_off") == .bool(true) { return false }
        if legacyUsageEnabled && !usageAuthorityReadsPaused { return true }
        guard try await store.metadata("usage_enabled/\(workspace)/\(owner)") == .bool(true) else { return false }
        if localOnly {
            guard context?.workspace == workspace, context?.device == owner else { throw UsageAuthoritySnapshotError.changing }
            usageAvailability = availability
            usageSummaryScope = (workspace, owner)
        } else {
            try await setSummaryEnabled(true, availability: availability)
        }
        return true
    }

    func summaryDecisions(_ now: Int64) async throws -> UsageDecisionState {
        guard readsSharedUsage, let current = context else { throw UsageAuthoritySnapshotError.notMember }
        return try await usageDecisionState(current, now: now, allowMissingAccepted: true)
    }
}
