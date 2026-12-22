import Foundation

extension SyncIdentityStore.Backend {
        static let vault = Self(
            read: {
                VibeBarCredentialVault.invalidateCache()
                return try VibeBarCredentialVault.readData(service: "device-sync-v2", account: $0)
            },
            write: { try VibeBarCredentialVault.writeData(service: "device-sync-v2", account: $0, data: $1) },
            remove: {
                do { try VibeBarCredentialVault.delete(service: "device-sync-v2", account: $0) }
                catch KeychainStore.KeychainError.itemNotFound {}
            }
        )
}

extension SyncIdentityStore {
    public init() { self.init(backend: .vault, disabled: { DemoMode.isEnabled }) }
}
