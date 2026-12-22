import CryptoKit
import Foundation

public actor SyncIdentityStore {
    public enum Availability: String, Sendable { case notConfigured, keysUnavailable, available }

    public struct Backend: Sendable {
        package let read: @Sendable (String) throws -> Data
        package let write: @Sendable (String, Data) throws -> Void
        package let remove: @Sendable (String) throws -> Void

        /// `remove` must succeed when the entry is already absent.
        public init(read: @escaping @Sendable (String) throws -> Data,
                    write: @escaping @Sendable (String, Data) throws -> Void,
                    remove: @escaping @Sendable (String) throws -> Void) {
            self.read = read
            self.write = write
            self.remove = remove
        }
    }

    private let backend: Backend

    private let disabled: @Sendable () -> Bool

    public init(backend: Backend, disabled: @escaping @Sendable () -> Bool = { false }) {
        self.backend = backend
        self.disabled = disabled
    }

    public func availability(account: String?) -> Availability {
        guard let account else { return .notConfigured }
        return (try? read(account)) == nil ? .keysUnavailable : .available
    }

    package func read(_ account: String) throws -> SyncIdentity {
        guard !disabled() else { throw SyncStoreError.disabled }
        do { return try SyncIdentity(SyncJSON.parse(backend.read(account))) }
        catch { throw SyncProtocolError("keys_unavailable") }
    }

    // Only a fresh enrollment may create an entry. Updates must first prove
    // that the configured entry is readable.
    package func create(_ identity: SyncIdentity, account: String) throws {
        guard !disabled() else { throw SyncStoreError.disabled }
        try backend.write(account, identity.wire.encoded())
    }

    package func remove(_ account: String) throws {
        guard !disabled() else { throw SyncStoreError.disabled }
        do { try backend.remove(account) }
        catch { throw SyncProtocolError("keys_unavailable") }
    }

    package func update(_ identity: SyncIdentity, account: String) throws {
        let current = try read(account)
        try syncRequire(current.signingRaw == identity.signingRaw && current.agreementRaw == identity.agreementRaw &&
                        current.recordSecret == identity.recordSecret, "keys_unavailable")
        do { try backend.write(account, identity.wire.encoded()) }
        catch { throw SyncProtocolError("keys_unavailable") }
    }
}
