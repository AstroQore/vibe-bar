import Foundation

public enum DeviceSyncOperation: String, Sendable, Equatable {
    case preparingWorkspace, creatingWorkspace, inviting, awaitingJoiner, approving
    case joining, awaitingApproval, removing, leaving, preparingRecovery, recovering, syncing
    /// The hosted relay: the GitHub web sheet is open, regions are being listed.
    case signingIn, loadingRegions, signingOut
}

public enum DeviceSyncFailure: String, Error, Sendable, Equatable {
    case disabled, invalidInput, verificationMismatch, recoveryNotConfirmed, invitationExpired
    case credentialsUnavailable, permissionDenied, identityInUse, conflict, relayUnavailable, storage, unexpected
    /// The relay's operator paused the group; nothing was lost.
    case suspended

    public init(_ error: Error) {
        if let failure = error as? Self { self = failure; return }
        if let error = error as? SyncStoreError {
            switch error {
            case .disabled: self = .disabled
            case .identityInUse, .schema, .sqlite: self = .storage
            }
            return
        }
        if let error = error as? SyncRelayError {
            switch error {
            case .unauthorized, .forbidden: self = .permissionDenied
            case .workspaceSuspended: self = .suspended
            case .pairingExpired, .pairingUnavailable: self = .invitationExpired
            case .headConflict, .rosterConflict, .staleGeneration, .staleLast, .slotTaken: self = .conflict
            case .unavailable, .unavailableFor, .rateLimited, .rateLimitedFor, .httpStatus: self = .relayUnavailable
            case .storagePressure: self = .storage
            default: self = .unexpected
            }
            return
        }
        switch (error as? SyncProtocolError)?.code {
        case "pairing_check": self = .verificationMismatch
        case "recovery_not_confirmed": self = .recoveryNotConfirmed
        case "keys_unavailable": self = .credentialsUnavailable
        case "identity_in_use": self = .identityInUse
        case "roster_fork": self = .conflict
        case "write_grant", "revoked": self = .permissionDenied
        case "already_configured", "not_configured", "wrong_device", "wrong_recovery", "wrong_pairing",
             "invalid_uuid", "invalid_base64", "invite_address", "invite_prefix", "invite_checksum", "invite_length",
             "invite_text", "invite_version", "recovery_text", "recovery_checksum", "missing_pairing": self = .invalidInput
        default: self = .unexpected
        }
    }
}

public struct DeviceSyncBootstrapInfo: Sendable, Equatable {
    public let signingPublicKey: String
    public let agreementPublicKey: String
    public let recoveryCode: String

    public init(signingPublicKey: String, agreementPublicKey: String, recoveryCode: String) {
        self.signingPublicKey = signingPublicKey
        self.agreementPublicKey = agreementPublicKey
        self.recoveryCode = recoveryCode
    }
}

public enum DeviceSyncAction: Sendable {
    case prepareWorkspace
    case createWorkspace(credential: SyncFirstDeviceCredential, origin: SyncRelayOrigin, recoverySaved: Bool)
    case invite
    case resumeInvitation
    case waitForJoiner(invitation: String)
    case approve(invitation: String, verification: String)
    case join(invitation: String, name: String)
    case waitForApproval
    case remove(device: String)
    case leave
    case prepareRecovery(code: String, workspace: String, origin: SyncRelayOrigin)
    case recover(keeping: Set<String>)
    case syncNow
    /// The hosted relay. Nothing reaches the control plane before the person
    /// chose it and pressed Sign In.
    case officialSignIn(controlPlane: ControlPlaneOrigin)
    case officialSignOut(controlPlane: ControlPlaneOrigin)
    case officialRegions(controlPlane: ControlPlaneOrigin)
    case officialCreate(controlPlane: ControlPlaneOrigin, region: String?, recoverySaved: Bool,
                        restart: DeviceSyncOfficialRestart?)

    public var operation: DeviceSyncOperation {
        switch self {
        case .prepareWorkspace: return .preparingWorkspace
        case .createWorkspace: return .creatingWorkspace
        case .invite, .resumeInvitation: return .inviting
        case .waitForJoiner: return .awaitingJoiner
        case .approve: return .approving
        case .join: return .joining
        case .waitForApproval: return .awaitingApproval
        case .remove: return .removing
        case .leave: return .leaving
        case .prepareRecovery: return .preparingRecovery
        case .recover: return .recovering
        case .syncNow: return .syncing
        case .officialSignIn: return .signingIn
        case .officialSignOut: return .signingOut
        case .officialRegions: return .loadingRegions
        case .officialCreate: return .creatingWorkspace
        }
    }
}

/// How a hosted-relay creation starts over after the server asked.
public enum DeviceSyncOfficialRestart: Sendable, Equatable {
    /// After `503 pending_reconciliation`, with the person's go-ahead.
    case newAttempt
    /// After `409 workspace_exists`: a separate group all the same.
    case anotherGroup
}

/// A group this Mac created whose credential and signed first roster are
/// stored but which the relay has not accepted yet. The running engine
/// finishes it with the keys and the recovery key it was made with.
public struct DeviceSyncFinishingGroup: Sendable, Equatable {
    public let group: String
    public let relay: String

    public init(group: String, relay: String) {
        self.group = group
        self.relay = relay
    }

    public init(_ unfinished: SyncUnfinishedBootstrap) {
        self.init(group: unfinished.workspace, relay: unfinished.origin.url.absoluteString)
    }
}

/// What opening Set Up the First Mac, or a creation that failed, leads to.
public enum DeviceSyncFirstMacStart: Sendable, Equatable {
    /// Nothing is stored: new keys and a new recovery key.
    case prepare
    /// A creation is stored but unfinished. No new keys, no second request,
    /// no other recovery key: the engine's loop publishes the stored roster.
    case finish(DeviceSyncFinishingGroup)

    public init(unfinished: SyncUnfinishedBootstrap?) {
        self = unfinished.map { .finish(DeviceSyncFinishingGroup($0)) } ?? .prepare
    }

    /// After the creation of `creating` failed. Besides a stored roster
    /// still to publish, a roster that went out before the failure — only
    /// the catch-up after it failed — left this Mac a member of the group it
    /// was creating (`published`): that group is finished the same way, by
    /// the engine's loop, not reported as a failure only the sheet's Retry
    /// could clear.
    public init(unfinished: SyncUnfinishedBootstrap?, published: String?, creating: DeviceSyncFinishingGroup) {
        if let unfinished { self = .finish(DeviceSyncFinishingGroup(unfinished)) }
        else if published == creating.group { self = .finish(creating) }
        else { self = .prepare }
    }
}

/// What Set Up the First Mac says about a group it made once there is
/// nothing left to confirm. Derived from the engine's state whenever that
/// changes, so a group the relay's operator paused reads as paused for as
/// long as the engine says so — whether or not roster version 1 went out
/// before the pause — and "ready" appears only once this Mac is a member of
/// a group that is not paused.
public enum DeviceSyncCreatedOutcome: Sendable, Equatable {
    case ready
    case paused
    /// Neither yet: the engine is still finishing the stored creation.
    case finishing

    /// `reportedPaused`: the creation itself came back paused, before the
    /// engine's state may have caught up. It counts only until the engine
    /// reports any state of its own: after that, a resumed group that meets
    /// another issue (an unreachable relay) reads as finishing, with that
    /// issue, not as paused.
    public init(status: SyncDeviceSnapshot, finishing: DeviceSyncFinishingGroup?, reportedPaused: Bool) {
        let member = finishing == nil && status.details.contains(where: \.isLocal)
        let caughtUp = status.local != .notConfigured
        if status.local == .suspended || (reportedPaused && !member && !caughtUp) {
            self = .paused
        } else if member {
            self = .ready
        } else {
            self = .finishing
        }
    }
}

public struct DeviceSyncPresentation: Sendable, Equatable {
    public var sharedUsage: SharedUsageState = .unavailable
    /// Its questions that have had no answer to give for too long.
    public var stuckUsageQuestions: Set<SharedUsageState.Question.ID> = []
    public var status: SyncDeviceSnapshot
    /// A creation this Mac stored and is still finishing.
    public var finishing: DeviceSyncFinishingGroup?
    public var usage: [String: DeviceUsageTotals]
    public var quota: DeviceSyncQuotaSelection
    public var library: DeviceSyncLibraryStatus
    public var ranges: [DeviceSyncRange: DeviceSyncRangeStatus]
    public var preferences: DeviceSyncPreferences
    public var operation: DeviceSyncOperation?
    public var error: DeviceSyncFailure?
    public var bootstrap: DeviceSyncBootstrapInfo?
    public var invitation: String?
    public var joinRequest: SyncPairingRequest?
    public var verification: String?
    public var recoveryDevices: [String: SyncDeviceKind]?
    public var keyRemovalDeferred = false
    public var official = DeviceSyncOfficialState()
    /// When a sync the user asked for last finished.
    public var lastManualSync: Date?

    public init(status: SyncDeviceSnapshot = .init(local: .notConfigured),
                usage: [String: DeviceUsageTotals] = [:], preferences: DeviceSyncPreferences = .default,
                quota: DeviceSyncQuotaSelection = .init(),
                ranges: [DeviceSyncRange: DeviceSyncRangeStatus] = [:], library: DeviceSyncLibraryStatus = .init()) {
        self.status = status
        self.usage = usage
        self.quota = quota
        self.ranges = ranges
        self.library = library
        for range in DeviceSyncRange.builtIn where self.ranges[range] == nil {
            self.ranges[range] = .init(enabled: preferences.isEnabled(range))
        }
        self.preferences = preferences
        if !library.scopes.isEmpty { updateLibrary(library) }
    }

    public mutating func updateLibrary(_ status: DeviceSyncLibraryStatus) {
        library = status
        for scope in DeviceSyncLibraryScope.allCases {
            let state = status.scopes[scope]
            ranges[scope.range] = .init(enabled: state?.enabled ?? preferences.library[scope], lastPublishedAt: state?.lastPublished,
                lastReceivedAt: state?.lastReceived, records: state?.itemCount ?? 0,
                pendingCount: state?.pendingCount ?? 0, interval: .seconds(60),
                lastError: state?.effectiveFailure)
        }
    }
}

@MainActor
public protocol DeviceSyncModeling: AnyObject {
    var presentation: DeviceSyncPresentation { get }
    func perform(_ action: DeviceSyncAction)
    func cancelOperation()
    /// Ends what a setup sheet was doing and forgets the secrets it showed.
    func closeFlow()
    /// Leaves the group, stopping whatever runs first.
    func leave()
    /// Gives up a join or a recovery that has not finished.
    func abandonEnrollment()
    func setDevice(_ id: String, includedInCostTotal: Bool)
    func setExcludedDirectories(_ paths: [String])
    func setRange(_ range: DeviceSyncRange, enabled: Bool)
    func setPrepushTranscripts(_ enabled: Bool)
    func querySessions(text: String?, filter: SessionQueryFilter, offset: Int, limit: Int) async throws -> DeviceSyncSessionPage
    func remoteTranscript(sessionID: String, device: String, provider: SessionProvider,
                          waitUpTo: Duration) async -> DeviceSyncTranscriptResult
    func costOverview(tools: [ToolType]) -> DeviceSyncCostOverview
    func performLibrary(_ action: DeviceSyncLibraryAction) async throws
}

public extension DeviceSyncModeling {
    func setRange(_ range: DeviceSyncRange, enabled: Bool) {}
    func setPrepushTranscripts(_ enabled: Bool) {}
    func querySessions(text: String?, filter: SessionQueryFilter, offset: Int, limit: Int) async throws -> DeviceSyncSessionPage {
        .init(rows: [], totalCount: 0, offset: offset, hasMore: false)
    }
    func remoteTranscript(sessionID: String, device: String, provider: SessionProvider,
                          waitUpTo: Duration) async -> DeviceSyncTranscriptResult { .unavailable }
    func costOverview(tools: [ToolType]) -> DeviceSyncCostOverview { .init(total: .empty, byDevice: [:]) }
    func performLibrary(_ action: DeviceSyncLibraryAction) async throws { throw DeviceSyncLibraryError.unavailable }
}

extension DeviceSyncPresentation {
    package mutating func recordStartupFailure(_ error: Error, status: SyncDeviceSnapshot, verification: String?) {
        self.status = status
        self.verification = verification
        self.error = DeviceSyncFailure(error)
        finishing = nil
    }
}
