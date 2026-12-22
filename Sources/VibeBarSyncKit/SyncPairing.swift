import CryptoKit
import Foundation

public enum SyncCrockford {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
    private static let indices = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($0.element, UInt32($0.offset)) })

    public static func encode(_ bytes: Data) -> String {
        var output: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(alphabet[Int((buffer >> bits) & 31)])
            }
        }
        if bits > 0 { output.append(alphabet[Int((buffer << (5 - bits)) & 31)]) }
        return String(decoding: output, as: UTF8.self)
    }

    public static func decode(_ text: String, reason: String) throws -> Data {
        var raw = Data()
        var symbols: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for byte in text.utf8 where byte != 45 {
            let upper = (97...122).contains(byte) ? byte - 32 : byte
            let symbol: UInt8
            switch upper {
            case 79: symbol = 48
            case 73, 76: symbol = 49
            default: symbol = upper
            }
            guard let value = indices[symbol] else { throw SyncProtocolError(reason) }
            symbols.append(symbol)
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                raw.append(UInt8(truncatingIfNeeded: buffer >> bits))
            }
        }
        try syncRequire(!symbols.isEmpty && encode(raw).utf8.elementsEqual(symbols), reason)
        return raw
    }
}

public struct SyncRecoveryKey: Sendable {
    public let seed: Data

    public init(seed: Data) throws {
        try syncRequire(seed.count == 32, "seed_length")
        self.seed = seed
    }

    public init(text: String) throws {
        let decoded = try SyncCrockford.decode(text, reason: "recovery_text")
        try syncRequire(decoded.count == 35, "recovery_text")
        let seed = Data(decoded.prefix(32))
        try syncRequire(SyncCrypto.sha(seed).prefix(3).elementsEqual(decoded.suffix(3)), "recovery_checksum")
        self.seed = seed
    }

    public var text: String {
        let symbols = Array(SyncCrockford.encode(seed + SyncCrypto.sha(seed).prefix(3)))
        return stride(from: 0, to: symbols.count, by: 4).map {
            String(symbols[$0..<min($0 + 4, symbols.count)])
        }.joined(separator: "-")
    }

    public var signing: P256.Signing.PrivateKey {
        get throws {
            try .init(rawRepresentation: SyncCrypto.recoveryScalar(seed: seed, purpose: "recovery-signing"))
        }
    }

    public var agreement: P256.KeyAgreement.PrivateKey {
        get throws {
            try .init(rawRepresentation: SyncCrypto.recoveryScalar(seed: seed, purpose: "recovery-agreement"))
        }
    }

    public var points: SyncJSON {
        get throws {
            .object(["signing": .string(try SyncCrypto.b64(signing.publicKey.x963Representation)),
                     "agreement": .string(try SyncCrypto.b64(agreement.publicKey.x963Representation))])
        }
    }

    public func history(_ chain: [SyncJSON], workspace: String, minimum: Int64 = 1,
                 expectedTip: String? = nil) throws -> SyncRosterPin {
        guard let first = chain.first else { throw SyncProtocolError("truncated_chain") }
        let roster = try SyncRoster(first)
        let points = try points
        try roster.verify(recoverySigning: points["signing"])
        try syncRequire(first["recovery"] == points, "recovery_key_mismatch")
        let pin = try SyncPairing.history(chain, genesis: roster.hash, workspace: workspace)
        try syncRequire((pin.latest?.version ?? 0) >= minimum, "truncated_chain")
        try syncRequire(expectedTip == nil || pin.latest?.hash == expectedTip, "wrong_roster")
        return pin
    }

    public static let authLabel = SyncCrypto.label + "recovery-auth"

    public static func verifyAuth(_ object: SyncJSON, signing: SyncJSON?, workspace: String, challenge: Data) throws {
        try object.shape(["workspace", "challenge", "device", "signing", "agreement", "token", "signature"])
        _ = try object["workspace"]!.uuid()
        _ = try object["device"]!.uuid()
        let rawChallenge = try SyncCrypto.binary(object["challenge"], 32)
        _ = try SyncCrypto.point(object["signing"])
        _ = try SyncCrypto.point(object["agreement"])
        _ = try SyncCrypto.binary(object["token"], 32)
        _ = try SyncCrypto.binary(object["signature"], 64)
        try syncRequire(object["workspace"] == .string(workspace), "wrong_workspace")
        try syncRequire(rawChallenge == challenge, "wrong_challenge")
        try SyncCrypto.verify(signing, label: authLabel, object: object, signature: object["signature"])
    }

    public static func verifyTakeover(_ candidate: SyncRoster, previous: SyncRoster, kept: Set<String>,
                               heads: [String: [String: SyncCheckpoint]]? = nil) throws {
        try candidate.verify(after: previous, currentHeads: heads)
        try syncRequire(candidate.signer == "recovery", "recovery_signer")
        let added = Set(candidate.devices.keys).subtracting(previous.devices.keys)
        try syncRequire(added.count == 1 && added.first.flatMap { candidate.devices[$0]?.kind } == .full,
                        "recovery_device")
        let active = previous.devices.values.filter(\.active).map(\.id)
        try syncRequire(kept.isSubset(of: active) && active.allSatisfy {
            candidate.devices[$0]?.active == kept.contains($0)
        }, "recovery_keep_set")
        try syncRequire(Set(previous.collections.keys) == Set(candidate.collections.keys) &&
            previous.collections.allSatisfy { candidate.collections[$0.key]?.count == $0.value.count + 1 },
            "rotation_required")
        try syncRequire(kept.allSatisfy { previous.devices[$0] == candidate.devices[$0] }, "recovery_keep_set")
    }
}

public struct SyncRelayOrigin: Sendable, Equatable {
    public let url: URL

    public init(_ value: String) throws {
        try self.init(value, allowLoopback: false)
    }

    public init(_ value: String, allowLoopback: Bool) throws {
        let pattern = allowLoopback
            ? #"\A(?:https://[a-z0-9.-]+(?::[0-9]{1,5})?|http://127\.0\.0\.1:[0-9]{1,5})\z"#
            : #"\Ahttps://[a-z0-9.-]+(?::[0-9]{1,5})?\z"#
        guard value.range(of: pattern, options: .regularExpression) != nil,
              let url = URL(string: value), url.host != nil,
              url.port.map({ (1...65535).contains($0) }) ?? true
        else { throw SyncProtocolError("invite_address") }
        self.url = url
    }
}

public struct SyncInvitation: Sendable {
    public let workspace: String
    public let pairingID: Data
    public let secret: Data
    public let genesis: String
    public let origin: SyncRelayOrigin

    public init(workspace: String, pairingID: Data, secret: Data, genesis: String, origin: SyncRelayOrigin) {
        self.workspace = workspace
        self.pairingID = pairingID
        self.secret = secret
        self.genesis = genesis
        self.origin = origin
    }

    public init(text: String, allowLoopback: Bool = false) throws {
        try syncRequire(text.hasPrefix("VB2-"), "invite_prefix")
        let raw = try SyncCrockford.decode(String(text.dropFirst(4)), reason: "invite_text")
        try syncRequire(raw.count >= 85, "invite_length")
        let body = raw.dropLast(3)
        try syncRequire(SyncCrypto.sha(body).prefix(3).elementsEqual(raw.suffix(3)), "invite_checksum")
        try syncRequire(body[0] == 2, "invite_version")
        let bytes = Array(body[1..<17])
        workspace = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
            .uuidString.lowercased()
        pairingID = Data(body[17..<33])
        secret = Data(body[33..<49])
        genesis = SyncCrypto.b64(Data(body[49..<81]))
        guard let address = String(data: body.dropFirst(81), encoding: .utf8) else {
            throw SyncProtocolError("invalid_unicode")
        }
        origin = try SyncRelayOrigin(address, allowLoopback: allowLoopback)
    }

    public func bytes() throws -> Data {
        let valid = try SyncJSON.string(workspace).uuid()
        let uuid = UUID(uuidString: valid)!.uuid
        try syncRequire(pairingID.count == 16 && secret.count == 16, "pairing_length")
        var body = Data([2])
        body.append(withUnsafeBytes(of: uuid) { Data($0) })
        body.append(pairingID)
        body.append(secret)
        body.append(try SyncCrypto.binary(.string(genesis), 32))
        body.append(contentsOf: origin.url.absoluteString.utf8)
        body.append(SyncCrypto.sha(body).prefix(3))
        return body
    }

    public func text() throws -> String { "VB2-" + SyncCrockford.encode(try bytes()) }
}

public enum SyncPairing {
    public enum Slot: String, Sendable { case join, accept }

    public static func validate(_ object: SyncJSON, slot: Slot) throws {
        switch slot {
        case .join:
            try object.shape(["name", "kind", "signing", "agreement", "token"])
            _ = try object["name"]!.nonempty()
            try syncRequire(SyncJoinRole(rawValue: object["kind"]!.text ?? "") != nil, "device_kind")
            _ = try SyncCrypto.point(object["signing"])
            _ = try SyncCrypto.point(object["agreement"])
            _ = try SyncCrypto.binary(object["token"], 32)
        case .accept:
            try object.shape(["device", "roster", "roster_hash", "heads"])
            _ = try object["device"]!.uuid()
            _ = try object["roster"]!.integer(1)
            _ = try SyncCrypto.binary(object["roster_hash"], 32)
            _ = try floors(object["heads"]!)
        }
    }

    public static func floors(_ wire: SyncJSON) throws -> [String: [String: SyncCheckpoint]] {
        var result: [String: [String: SyncCheckpoint]] = [:]
        for (key, checkpoints) in try wire.map() {
            result[try SyncJSON.string(key.text).uuid()] = try SyncCheckpoint.decode(checkpoints)
        }
        return result
    }

    private static func key(_ invitation: SyncInvitation, _ slot: Slot) throws -> SymmetricKey {
        try syncRequire(invitation.secret.count == 16 && invitation.pairingID.count == 16, "pairing_length")
        return SyncCrypto.derive(SymmetricKey(data: invitation.secret),
            info: SyncCrypto.fields(.text(SyncCrypto.label + "pairing"), .bytes(invitation.pairingID), .text(slot.rawValue)))
    }

    public static func seal(_ object: SyncJSON, slot: Slot, invitation: SyncInvitation, nonce: Data? = nil) throws -> SyncJSON {
        try validate(object, slot: slot)
        return try SyncCrypto.encrypt(key(invitation, slot), nonce: nonce, aad: Data(), plaintext: object.encoded())
    }

    public static func open(_ sealed: SyncJSON, slot: Slot, invitation: SyncInvitation) throws -> SyncJSON {
        try sealed.shape(["nonce", "ciphertext"])
        let object = try SyncJSON.parse(SyncCrypto.decrypt(key(invitation, slot), aad: Data(), sealed: sealed))
        try validate(object, slot: slot)
        return object
    }

    public static func check(_ join: SyncJSON) throws -> String {
        try validate(join, slot: .join)
        let hash = try SyncCrypto.hash(SyncCrypto.label + "check", join)
        let value = hash.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 1_000_000
        let digits = String(value)
        return String(repeating: "0", count: 6 - digits.count) + digits
    }

    public static func history(_ chain: [SyncJSON], genesis: String, workspace: String) throws -> SyncRosterPin {
        var pin = try SyncRosterPin(genesis: genesis)
        for (index, wire) in chain.enumerated() {
            let roster = try SyncRoster(wire)
            try syncRequire(roster.version == index + 1, "broken_chain")
            try syncRequire(roster.workspace == workspace, "wrong_workspace")
            try pin.observe(wire)
        }
        return pin
    }

    public static func verifyAcceptance(_ accept: SyncJSON, join: SyncJSON, pin: SyncRosterPin) throws {
        try validate(accept, slot: .accept)
        try validate(join, slot: .join)
        let id = accept["device"]!.text!
        guard let admission = pin.history[accept["roster"]!.number!], let latest = pin.latest else {
            throw SyncProtocolError("truncated_chain")
        }
        try syncRequire(accept["roster_hash"] == .string(admission.hash), "wrong_roster")
        for roster in [admission, latest] {
            guard let device = roster.devices[id], device.active else { throw SyncProtocolError("wrong_device") }
            // The roster records a viewer as a source entry.
            let requested = SyncJoinRole(rawValue: join["kind"]?.text ?? "")?.deviceKind
            try syncRequire(device.kind == requested, "wrong_device")
            try syncRequire(["signing", "agreement"].allSatisfy { device.wire[$0] == join[$0] }, "wrong_device")
        }
    }
}

/// Models the challenge lifetime in Relay time for protocol conformance.
public struct SyncRecoveryChallenge: Sendable {
    public let workspace: String
    public let challenge: Data
    public let issuedAt: Int64
    public private(set) var used = false

    public init(workspace: String, challenge: Data, issuedAt: Int64) {
        self.workspace = workspace
        self.challenge = challenge
        self.issuedAt = issuedAt
    }

    public mutating func authenticate(_ proof: SyncJSON, signing: SyncJSON?, now: Int64) throws {
        try syncRequire(!used, "challenge_used")
        try syncRequire(now >= issuedAt && now < issuedAt + 300, "challenge_expired")
        try SyncRecoveryKey.verifyAuth(proof, signing: signing, workspace: workspace, challenge: challenge)
        used = true
    }
}
