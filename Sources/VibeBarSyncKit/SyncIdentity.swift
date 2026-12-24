import CryptoKit
import Foundation

public enum SyncCollectionKey: Hashable, Sendable {
    case generation(String, Int64)

    public var label: String {
        switch self {
        case let .generation(collection, generation): return "\(collection):\(generation)"
        }
    }

    public init(_ label: String) throws {
        let parts = label.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let generation = Int64(parts[1]), generation > 0 else {
            throw SyncProtocolError("invalid_identity")
        }
        self = try .generation(SyncJSON.string(String(parts[0])).collection(), generation)
    }
}

public struct SyncIdentity: Sendable {
    public let signingRaw: Data
    public let agreementRaw: Data
    public let recordSecret: Data
    public var token: Data
    public var pendingToken: Data?
    public var keys: [SyncCollectionKey: Data]
    public var invitations: [String: String]
    public var invitationDeadlines: [String: Int64]

    public var signing: P256.Signing.PrivateKey { get throws { try .init(rawRepresentation: signingRaw) } }
    public var agreement: P256.KeyAgreement.PrivateKey { get throws { try .init(rawRepresentation: agreementRaw) } }

    public var points: SyncJSON {
        get throws {
            .object(["signing": .string(try SyncCrypto.b64(signing.publicKey.x963Representation)),
                     "agreement": .string(try SyncCrypto.b64(agreement.publicKey.x963Representation))])
        }
    }

    public init(token: Data = SyncCrypto.random(32), signing: P256.Signing.PrivateKey = .init(),
         agreement: P256.KeyAgreement.PrivateKey = .init()) {
        signingRaw = signing.rawRepresentation
        agreementRaw = agreement.rawRepresentation
        recordSecret = SyncCrypto.random(32)
        self.token = token
        keys = [:]
        invitations = [:]
        invitationDeadlines = [:]
    }

    public init(_ value: SyncJSON) throws {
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

    public var wire: SyncJSON {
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

    public func decrypt(_ record: SyncRecord) throws -> SyncJSON? {
        try decrypt(record, preserveLegacyRejection: false)
    }

    package func decrypt(_ record: SyncRecord, preserveLegacyRejection: Bool) throws -> SyncJSON? {
        guard SyncRecord.known(record.scope.collection) else { return nil }
        guard let raw = keys[.generation(record.scope.collection, record.generation)] else {
            throw SyncProtocolError("keys_unavailable")
        }
        return try record.open(.init(rawRepresentation: raw), preserveLegacyRejection: preserveLegacyRejection)
    }
}
