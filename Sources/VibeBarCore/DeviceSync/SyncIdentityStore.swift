import CryptoKit
import Foundation

enum SyncCollectionKey: Hashable, Sendable {
    case generation(String, Int64)

    var label: String {
        switch self {
        case let .generation(collection, generation): return "\(collection):\(generation)"
        }
    }

    init(_ label: String) throws {
        let parts = label.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let generation = Int64(parts[1]), generation > 0 else {
            throw SyncProtocolError("invalid_identity")
        }
        self = try .generation(SyncJSON.string(String(parts[0])).collection(), generation)
    }
}

struct SyncIdentity: Sendable {
    let signingRaw: Data
    let agreementRaw: Data
    let recordSecret: Data
    var token: Data
    var pendingToken: Data?
    var keys: [SyncCollectionKey: Data]
    var invitations: [String: String]
    var invitationDeadlines: [String: Int64]

    var signing: P256.Signing.PrivateKey { get throws { try .init(rawRepresentation: signingRaw) } }
    var agreement: P256.KeyAgreement.PrivateKey { get throws { try .init(rawRepresentation: agreementRaw) } }

    var points: SyncJSON {
        get throws {
            .object(["signing": .string(try SyncCrypto.b64(signing.publicKey.x963Representation)),
                     "agreement": .string(try SyncCrypto.b64(agreement.publicKey.x963Representation))])
        }
    }

    init(token: Data = SyncCrypto.random(32), signing: P256.Signing.PrivateKey = .init(),
         agreement: P256.KeyAgreement.PrivateKey = .init()) {
        signingRaw = signing.rawRepresentation
        agreementRaw = agreement.rawRepresentation
        recordSecret = SyncCrypto.random(32)
        self.token = token
        keys = [:]
        invitations = [:]
        invitationDeadlines = [:]
    }

    init(_ value: SyncJSON) throws {
        try value.shape(["signing", "agreement", "record_secret", "token", "collections", "invitations"],
                        optional: ["pending_token", "invitation_deadlines"])
        signingRaw = try SyncCrypto.binary(value["signing"], 32)
        agreementRaw = try SyncCrypto.binary(value["agreement"], 32)
        recordSecret = try SyncCrypto.binary(value["record_secret"], 32)
        token = try SyncCrypto.binary(value["token"], 32)
        pendingToken = try value["pending_token"].map { try SyncCrypto.binary($0, 32) }
        var keys: [SyncCollectionKey: Data] = [:]
        for (key, value) in try value["collections"]!.map() {
            let raw = try SyncCrypto.binary(value, 32)
            _ = try P256.KeyAgreement.PrivateKey(rawRepresentation: raw)
            keys[try SyncCollectionKey(key.text)] = raw
        }
        self.keys = keys
        invitations = try Dictionary(uniqueKeysWithValues: value["invitations"]!.map().map {
            ( $0.key.text, try $0.value.nonempty() )
        })
        invitationDeadlines = try Dictionary(uniqueKeysWithValues: (value["invitation_deadlines"]?.map() ?? [:]).map {
            ($0.key.text, try $0.value.integer())
        })
        _ = try signing
        _ = try agreement
    }

    var wire: SyncJSON {
        .object(["signing": .string(SyncCrypto.b64(signingRaw)), "agreement": .string(SyncCrypto.b64(agreementRaw)),
                 "record_secret": .string(SyncCrypto.b64(recordSecret)), "token": .string(SyncCrypto.b64(token)),
                 "collections": .object(Dictionary(uniqueKeysWithValues: keys.map {
                     (SyncJSONKey($0.key.label), .string(SyncCrypto.b64($0.value)))
                 })),
                 "invitations": .object(Dictionary(uniqueKeysWithValues: invitations.map {
                     (SyncJSONKey($0.key), .string($0.value))
                 })),
                 "invitation_deadlines": .object(Dictionary(uniqueKeysWithValues: invitationDeadlines.map {
                     (SyncJSONKey($0.key), .int($0.value))
                 }))]).setting("pending_token", pendingToken.map { .string(SyncCrypto.b64($0)) })
    }

    func decrypt(_ record: SyncRecord) throws -> SyncJSON? {
        guard SyncRecord.known(record.scope.collection) else { return nil }
        guard let raw = keys[.generation(record.scope.collection, record.generation)] else {
            throw SyncProtocolError("keys_unavailable")
        }
        return try record.open(.init(rawRepresentation: raw))
    }
}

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
