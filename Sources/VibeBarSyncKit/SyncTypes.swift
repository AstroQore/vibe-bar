import Foundation

/// One record change a writer asks for: a new payload, or `nil` to remove it.
public struct SyncMutation: Sendable {
    public let identifier: String
    public let payload: SyncJSON?
    public let originalProjects: SyncJSON?

    public init(identifier: String, payload: SyncJSON?) {
        self.init(identifier: identifier, payload: payload, originalProjects: nil)
    }

    public init(identifier: String, payload: SyncJSON?, originalProjects: SyncJSON?) {
        self.identifier = identifier
        self.payload = payload
        self.originalProjects = originalProjects
    }
}

/// The keys a first device generates before it creates a workspace.
public struct SyncBootstrapDraft: Sendable {
    public let signingPublicKey: String
    public let agreementPublicKey: String
    public let recoveryCode: String
    public let identity: SyncIdentity
    public let recovery: SyncRecoveryKey

    public init(signingPublicKey: String, agreementPublicKey: String, recoveryCode: String,
                identity: SyncIdentity, recovery: SyncRecoveryKey) {
        self.signingPublicKey = signingPublicKey
        self.agreementPublicKey = agreementPublicKey
        self.recoveryCode = recoveryCode
        self.identity = identity
        self.recovery = recovery
    }
}
