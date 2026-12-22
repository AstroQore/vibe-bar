import CryptoKit
import Foundation

public enum SyncCrypto {
    public static let label = "vibebar/v2/"
    public static let sealFields: [SyncJSONKey] = ["ephemeral", "nonce", "ciphertext"]
    public static let order: [UInt8] = [
        0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84,
        0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63, 0x25, 0x51
    ]
    public static let halfOrder: [UInt8] = order.enumerated().map { i, byte in
        byte >> 1 | (i == 0 ? 0 : (order[i - 1] & 1) << 7)
    }

    public enum Field {
        case text(String)
        case bytes(Data)
        case number(UInt64)

        public var data: Data {
            switch self {
            case let .text(value): return Data(value.utf8)
            case let .bytes(value): return value
            case let .number(value): return SyncCrypto.bigEndian(value)
            }
        }
    }

    public static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    public static func fields(_ values: Field...) -> Data { fields(values) }

    public static func fields(_ values: [Field]) -> Data {
        var result = Data()
        for value in values {
            let data = value.data
            result.append(bigEndian(UInt32(data.count)))
            result.append(data)
        }
        return result
    }

    public static func message(_ label: String, _ object: SyncJSON) throws -> Data {
        Data(label.utf8) + Data([0]) + (try object.without(["signature", "recovery_signature"]).encoded())
    }

    public static func hash(_ label: String, _ object: SyncJSON) throws -> Data {
        sha(try message(label, object))
    }

    public static func sha(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    public static func random(_ count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    public static func b64(_ value: Data) -> String {
        value.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func binary(_ value: SyncJSON?, _ size: Int? = nil) throws -> Data {
        guard let text = value?.text, text.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) ||
            (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { throw SyncProtocolError("invalid_base64") }
        let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), b64(bytes) == text else {
            throw SyncProtocolError("invalid_base64")
        }
        try syncRequire(size == nil || size == bytes.count, "binary_length")
        return bytes
    }

    public static func tokenHash(_ raw: Data) throws -> String {
        try syncRequire(raw.count == 32, "token_length")
        return b64(sha(raw))
    }

    public static func point(_ encoded: SyncJSON?) throws -> Data {
        let bytes = try binary(encoded, 65)
        guard bytes.first == 4, (try? P256.KeyAgreement.PublicKey(x963Representation: bytes)) != nil else {
            throw SyncProtocolError("invalid_point")
        }
        return bytes
    }

    public static func sign(_ key: P256.Signing.PrivateKey, label: String, object: SyncJSON) throws -> SyncJSON {
        let raw = try key.signature(for: message(label, object)).rawRepresentation
        let s = Array(raw.suffix(32))
        let normalized = halfOrder.lexicographicallyPrecedes(s) ? subtract(order, s).bytes : s
        return .string(b64(Data(raw.prefix(32)) + Data(normalized)))
    }

    public static func verify(_ encoded: SyncJSON?, label: String, object: SyncJSON, signature: SyncJSON?) throws {
        let raw = try binary(signature, 64)
        let r = raw.prefix(32)
        let s = raw.suffix(32)
        try syncRequire(r.contains { $0 != 0 } && s.contains { $0 != 0 } &&
            r.lexicographicallyPrecedes(order) && s.lexicographicallyPrecedes(order), "invalid_signature")
        try syncRequire(!halfOrder.lexicographicallyPrecedes(s), "high_s")
        let key = try P256.Signing.PublicKey(x963Representation: point(encoded))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        try syncRequire(try key.isValidSignature(signature, for: message(label, object)), "invalid_signature")
    }

    public static func derive(_ ikm: SymmetricKey, info: Data, count: Int = 32) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Data("VibeBar Sync Protocol v2\0".utf8),
                               info: info, outputByteCount: count)
    }

    public static func secret(_ key: P256.KeyAgreement.PrivateKey, peer: SyncJSON?, info: Data) throws -> SymmetricKey {
        let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: point(peer))
        let shared = try key.sharedSecretFromKeyAgreement(with: publicKey)
        return derive(shared.withUnsafeBytes { SymmetricKey(data: $0) }, info: info)
    }

    public static func encrypt(_ key: SymmetricKey, nonce: Data?, aad: Data, plaintext: Data) throws -> SyncJSON {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce.map { try AES.GCM.Nonce(data: $0) },
                                   authenticating: aad)
        return .object(["nonce": .string(b64(Data(box.nonce))), "ciphertext": .string(b64(box.ciphertext + box.tag))])
    }

    public static func decrypt(_ key: SymmetricKey, aad: Data, sealed: SyncJSON) throws -> Data {
        let nonce = try binary(sealed["nonce"], 12)
        let ciphertext = try binary(sealed["ciphertext"])
        try syncRequire(ciphertext.count >= 16, "binary_length")
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                       ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
        do { return try AES.GCM.open(box, using: key, authenticating: aad) }
        catch { throw SyncProtocolError("authentication_failed") }
    }

    public static func validateSeal(_ sealed: SyncJSON) throws {
        try sealed.shape(sealFields)
        _ = try point(sealed["ephemeral"])
        _ = try binary(sealed["nonce"], 12)
        try syncRequire(try binary(sealed["ciphertext"]).count >= 16, "binary_length")
    }

    public static func seal(_ peer: SyncJSON?, info: Data, aad: Data, plaintext: Data,
                     ephemeral: P256.KeyAgreement.PrivateKey = .init(), nonce: Data? = nil) throws -> SyncJSON {
        let key = try secret(ephemeral, peer: peer, info: info)
        return try encrypt(key, nonce: nonce, aad: aad, plaintext: plaintext)
            .setting("ephemeral", .string(b64(ephemeral.publicKey.x963Representation)))
    }

    public static func open(_ key: P256.KeyAgreement.PrivateKey, info: Data, aad: Data, sealed: SyncJSON) throws -> Data {
        try validateSeal(sealed)
        return try decrypt(secret(key, peer: sealed["ephemeral"], info: info), aad: aad, sealed: sealed)
    }

    public static func recordKey(_ secret: Data, _ id: String) throws -> String {
        try syncRequire(secret.count == 32, "secret_length")
        return b64(Data(HMAC<SHA256>.authenticationCode(for: Data(id.utf8), using: SymmetricKey(data: secret))))
    }

    /// Recovery reduction is fixed-width, with one conditional subtraction
    /// per input bit. Both operands are big endian and include a carry byte.
    public static func recoveryScalar(seed: Data, purpose: String) -> Data {
        let material = derive(SymmetricKey(data: seed), info: fields(.text(label + purpose)), count: 48)
        let modulus = [0] + Array(order.dropLast()) + [order[31] - 1]
        var value = [UInt8](repeating: 0, count: 33)
        material.withUnsafeBytes { input in
            for byte in input {
                for shift in (0..<8).reversed() {
                    var carry = (byte >> shift) & 1
                    for index in value.indices.reversed() {
                        let next = value[index] >> 7
                        value[index] = (value[index] << 1) | carry
                        carry = next
                    }
                    let reduced = subtract(value, modulus)
                    let mask = UInt8(0) &- reduced.borrow
                    for index in value.indices {
                        value[index] = (value[index] & mask) | (reduced.bytes[index] & ~mask)
                    }
                }
            }
        }
        var carry: UInt16 = 1
        for index in value.indices.reversed() {
            let sum = UInt16(value[index]) + carry
            value[index] = UInt8(truncatingIfNeeded: sum)
            carry = sum >> 8
        }
        return Data(value.dropFirst())
    }

    private static func subtract(_ lhs: [UInt8], _ rhs: [UInt8]) -> (bytes: [UInt8], borrow: UInt8) {
        var result = lhs
        var borrow: UInt16 = 0
        for index in result.indices.reversed() {
            let difference = UInt16(lhs[index]) &- UInt16(rhs[index]) &- borrow
            result[index] = UInt8(truncatingIfNeeded: difference)
            borrow = difference >> 15
        }
        return (result, UInt8(borrow))
    }
}

extension SyncJSON {
    public func uuid() throws -> String {
        guard let value = text, UUID(uuidString: value)?.uuidString.lowercased() == value else {
            throw SyncProtocolError("invalid_uuid")
        }
        return value
    }

    public func collection() throws -> String {
        guard let name = text, let first = name.utf8.first, (97...122).contains(first),
              name.utf8.count <= 32, name.utf8.allSatisfy({
                  (97...122).contains($0) || (48...57).contains($0) || $0 == 45
              }) else { throw SyncProtocolError("invalid_collection") }
        return name
    }

    public func checkVersion() throws { try syncRequire(self["v"] == .int(2), "protocol_version") }
}
