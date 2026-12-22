import CryptoKit
import Foundation

public struct SyncKeyPacket: Sendable {
    public struct Index: Hashable, Sendable {
        public let collection: String
        public let generation: Int64
        public let recipient: String

        public init(collection: String, generation: Int64, recipient: String) {
            self.collection = collection
            self.generation = generation
            self.recipient = recipient
        }
    }

    private static let fields: [SyncJSONKey] = ["v", "workspace", "collection", "generation", "recipient"]
    public let wire: SyncJSON
    public let workspace: String
    public let index: Index

    public init(_ wire: SyncJSON) throws {
        try wire.shape(Self.fields + ["sealed"])
        try wire.checkVersion()
        workspace = try wire["workspace"]!.uuid()
        index = try Index(collection: wire["collection"]!.collection(),
                          generation: wire["generation"]!.integer(1),
                          recipient: wire["recipient"] == .string("recovery") ? "recovery" : wire["recipient"]!.uuid())
        let sealed = wire["sealed"]!
        try SyncCrypto.validateSeal(sealed)
        _ = try SyncCrypto.binary(sealed["ciphertext"], 48)
        self.wire = wire
    }

    private static func info(workspace: String, index: Index) -> Data {
        SyncCrypto.fields(.text(SyncCrypto.label + "keypacket"), .text(workspace), .text(index.collection),
                          .number(UInt64(index.generation)), .text(index.recipient))
    }

    public static func make(workspace: String, index: Index, recipient: SyncJSON?, scalar: Data,
                     ephemeral: P256.KeyAgreement.PrivateKey = .init(), nonce: Data? = nil) throws -> Self {
        _ = try P256.KeyAgreement.PrivateKey(rawRepresentation: scalar)
        _ = try SyncJSON.string(workspace).uuid()
        _ = try SyncJSON.string(index.collection).collection()
        _ = try SyncJSON.int(index.generation).integer(1)
        if index.recipient != "recovery" { _ = try SyncJSON.string(index.recipient).uuid() }
        let header = SyncJSON.object(["v": .int(2), "workspace": .string(workspace), "collection": .string(index.collection),
                                      "generation": .int(index.generation), "recipient": .string(index.recipient)])
        let sealed = try SyncCrypto.seal(recipient, info: info(workspace: workspace, index: index),
                                         aad: header.encoded(), plaintext: scalar, ephemeral: ephemeral, nonce: nonce)
        return try Self(header.setting("sealed", sealed))
    }

    public func open(_ key: P256.KeyAgreement.PrivateKey, roster: SyncRoster) throws -> Data {
        try syncRequire(workspace == roster.workspace, "wrong_workspace")
        try checkEligibility(in: roster)
        let expected = index.recipient == "recovery" ? roster.wire["recovery"]?["agreement"] :
            roster.devices[index.recipient]?.wire["agreement"]
        try syncRequire(expected == .string(SyncCrypto.b64(key.publicKey.x963Representation)), "wrong_recipient")
        let raw = try SyncCrypto.open(key, info: Self.info(workspace: workspace, index: index),
                                      aad: wire.without(["sealed"]).encoded(), sealed: wire["sealed"]!)
        let privateKey: P256.KeyAgreement.PrivateKey
        do { privateKey = try .init(rawRepresentation: raw) }
        catch { throw SyncProtocolError("wrong_scalar") }
        let expectedPoint = roster.collections[index.collection]![Int(index.generation) - 1]
        try syncRequire(expectedPoint == .string(SyncCrypto.b64(privateKey.publicKey.x963Representation)), "wrong_scalar")
        return raw
    }

    private func checkEligibility(in roster: SyncRoster) throws {
        try syncRequire(index.generation <= (roster.collections[index.collection]?.count ?? 0), "unknown_generation")
        if index.recipient != "recovery" {
            try syncRequire(roster.devices[index.recipient]?.reads(index.collection) == true, "read_grant")
        }
    }

    public static func required(previous: SyncRoster?, candidate: SyncRoster) -> Set<Index> {
        var required: Set<Index> = []
        for (collection, generations) in candidate.collections {
            let oldCount = previous?.collections[collection]?.count ?? 0
            for generation in oldCount..<generations.count {
                required.insert(Index(collection: collection, generation: Int64(generation + 1), recipient: "recovery"))
            }
            for device in candidate.devices.values where device.reads(collection) {
                let start = previous?.devices[device.id]?.reads(collection) == true ? oldCount : 0
                for generation in start..<generations.count {
                    required.insert(Index(collection: collection, generation: Int64(generation + 1), recipient: device.id))
                }
            }
        }
        return required
    }

    public static func verifyPublication(previous: SyncRoster?, candidate: SyncRoster, packets: [SyncJSON],
                                  heads: [String: [String: SyncCheckpoint]]? = nil) throws {
        try candidate.verify(after: previous, currentHeads: heads)
        var seen: Set<Index> = []
        for packet in packets {
            let packet = try Self(packet)
            try syncRequire(packet.workspace == candidate.workspace, "wrong_workspace")
            try packet.checkEligibility(in: candidate)
            try syncRequire(seen.insert(packet.index).inserted, "duplicate_packet")
        }
        let expected = required(previous: previous, candidate: candidate)
        try syncRequire(expected.isSubset(of: seen), "missing_key_packet")
        try syncRequire(seen.isSubset(of: expected), "unexpected_key_packet")
    }
}
