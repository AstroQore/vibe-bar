import CommonCrypto
import Foundation

/// Reuses the macOS key derivation and CBC functions from SweetCookieKit
/// v0.5.2, ChromeCookieImporter.swift (MIT, Copyright 2026 Peter Steinberger).
/// Those helpers are internal to SweetCookieKit. Electron strings have no
/// Chromium v24 cookie domain digest.
enum ChromiumSafeStorage {
    private static let version = Data("v10".utf8)

    static func supports(_ data: Data) -> Bool {
        data.starts(with: version) && data.count > version.count
            && (data.count - version.count).isMultiple(of: kCCBlockSizeAES128)
    }

    static func decrypt(_ data: Data, password: String) -> String? {
        guard supports(data), let key = deriveKey(password) else { return nil }
        let payload = Data(data.dropFirst(version.count))
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        guard let decrypted = decryptCBC(payload, iv: iv, key: key) else { return nil }
        return String(data: decrypted, encoding: .utf8)
    }

    private static func deriveKey(_ password: String) -> Data? {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let keyLength = key.count
        let result = key.withUnsafeMutableBytes { keyBytes in
            password.utf8CString.withUnsafeBytes { passBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBytes.bindMemory(to: Int8.self).baseAddress,
                        passBytes.count - 1,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        1003,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress,
                        keyLength)
                }
            }
        }
        guard result == kCCSuccess else {
            return nil
        }

        return key
    }

    private static func decryptCBC(_ ciphertext: Data, iv: Data, key: Data) -> Data? {
        guard !ciphertext.isEmpty, ciphertext.count.isMultiple(of: kCCBlockSizeAES128) else {
            return nil
        }
        var out = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var outLength: size_t = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outBytes in
            ciphertext.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress,
                            ciphertext.count,
                            outBytes.baseAddress,
                            outCapacity,
                            &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLength
        return out
    }
}
