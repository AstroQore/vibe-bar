import CryptoKit
import Foundation

public actor SyncIdentityStore {
    public enum Availability: String, Sendable { case notConfigured, keysUnavailable, available }

    struct Backend: Sendable {
        let read: @Sendable (String) throws -> Data
        let write: @Sendable (String, Data) throws -> Void
        let remove: @Sendable (String) throws -> Void

        static let vault = Self(
            read: {
                VibeBarCredentialVault.invalidateCache()
                return try VibeBarCredentialVault.readData(service: "device-sync-v2", account: $0)
            },
            write: { try VibeBarCredentialVault.writeData(service: "device-sync-v2", account: $0, data: $1) },
            remove: { try VibeBarCredentialVault.delete(service: "device-sync-v2", account: $0) }
        )
    }

    private let backend: Backend

    public init() { backend = .vault }
    init(backend: Backend) { self.backend = backend }

    public func availability(account: String?) -> Availability {
        guard let account else { return .notConfigured }
        return (try? read(account)) == nil ? .keysUnavailable : .available
    }

    func read(_ account: String) throws -> SyncIdentity {
        guard !DemoMode.isEnabled else { throw SyncStoreError.disabled }
        do { return try SyncIdentity(SyncJSON.parse(backend.read(account))) }
        catch { throw SyncProtocolError("keys_unavailable") }
    }

    // Only a fresh enrollment may create an entry. Updates must first prove
    // that the configured entry is readable.
    func create(_ identity: SyncIdentity, account: String) throws {
        guard !DemoMode.isEnabled else { throw SyncStoreError.disabled }
        try backend.write(account, identity.wire.encoded())
    }

    func remove(_ account: String) throws {
        guard !DemoMode.isEnabled else { throw SyncStoreError.disabled }
        do { try backend.remove(account) }
        catch KeychainStore.KeychainError.itemNotFound {}
        catch { throw SyncProtocolError("keys_unavailable") }
    }

    func update(_ identity: SyncIdentity, account: String) throws {
        let current = try read(account)
        try syncRequire(current.signingRaw == identity.signingRaw && current.agreementRaw == identity.agreementRaw &&
                        current.recordSecret == identity.recordSecret, "keys_unavailable")
        do { try backend.write(account, identity.wire.encoded()) }
        catch { throw SyncProtocolError("keys_unavailable") }
    }
}
