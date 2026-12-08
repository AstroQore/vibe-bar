import Foundation

public enum DeviceSyncOperation: String, Sendable, Equatable {
    case preparingWorkspace, creatingWorkspace, inviting, awaitingJoiner, approving
    case joining, awaitingApproval, removing, leaving, preparingRecovery, recovering, syncing
}

public enum DeviceSyncFailure: String, Error, Sendable, Equatable {
    case disabled, invalidInput, verificationMismatch, recoveryNotConfirmed, invitationExpired
    case credentialsUnavailable, permissionDenied, identityInUse, conflict, relayUnavailable, storage, unexpected

    public init(_ error: Error) {
        if let failure = error as? Self { self = failure; return }
        if let error = error as? SyncStoreError {
            switch error {
            case .disabled: self = .disabled
            case .identityInUse: self = .identityInUse
            case .schema, .sqlite: self = .storage
            }
            return
        }
        if let error = error as? SyncRelayError {
            switch error {
            case .unauthorized, .forbidden: self = .permissionDenied
            case .pairingExpired, .pairingUnavailable: self = .invitationExpired
            case .headConflict, .rosterConflict, .staleGeneration, .staleLast, .slotTaken: self = .conflict
            case .unavailable, .rateLimited, .rateLimitedFor, .httpStatus: self = .relayUnavailable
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
        }
    }
}

public struct DeviceSyncPresentation: Sendable, Equatable {
    public var status: SyncDeviceSnapshot
    public var usage: [String: DeviceUsageTotals]
    public var preferences: DeviceSyncPreferences
    public var operation: DeviceSyncOperation?
    public var error: DeviceSyncFailure?
    public var bootstrap: DeviceSyncBootstrapInfo?
    public var invitation: String?
    public var joinRequest: SyncPairingRequest?
    public var verification: String?
    public var recoveryDevices: [String: SyncDeviceKind]?
    public var keyRemovalDeferred = false
    /// When a sync the user asked for last finished.
    public var lastManualSync: Date?

    public init(status: SyncDeviceSnapshot = .init(local: .notConfigured),
                usage: [String: DeviceUsageTotals] = [:], preferences: DeviceSyncPreferences = .default) {
        self.status = status
        self.usage = usage
        self.preferences = preferences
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
}
