import Foundation
import Security

enum CursorSafeStorageResult: Sendable {
    case password(String)
    case denied
    case interactionRequired
    case notFound
    case failed
}

protocol CursorSafeStorageReading: Sendable {
    func read(allowInteraction: Bool) -> CursorSafeStorageResult
}

struct CursorSystemSafeStorage: CursorSafeStorageReading {
    func read(allowInteraction: Bool) -> CursorSafeStorageResult {
        guard !DemoMode.isEnabled, !KeychainAccessGate.isDisabled else { return .failed }
        // Match Electron's service, independent of the account label.
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Cursor Safe Storage",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        if !allowInteraction { KeychainNoUIQuery.apply(to: &query) }
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let bytes = result as? Data,
                  let password = String(data: bytes, encoding: .utf8),
                  !password.isEmpty else { return .failed }
            return .password(password)
        case errSecUserCanceled, errSecAuthFailed:
            return .denied
        case errSecInteractionNotAllowed:
            return .interactionRequired
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed
        }
    }
}

enum CursorDiagnosticCredential: Sendable {
    case usable(CursorAppAuthSession)
    case failure(CursorAccountEventsDiagnostic.State)
}

/// Serializes concurrent probes. Keeps Keychain failures and the interactive
/// allowance for this run. A successful read retains neither key nor token.
actor CursorDiagnosticAuth {
    private static let envelope = "cursor-safe-storage:v1:"
    private let keychain: any CursorSafeStorageReading
    private var failure: CursorAccountEventsDiagnostic.State?
    private var attemptedInteraction = false

    init(keychain: any CursorSafeStorageReading = CursorSystemSafeStorage()) {
        self.keychain = keychain
    }

    func retryKeychainAccess() {
        failure = nil
        attemptedInteraction = false
    }

    func resolve(_ token: String?, now: Date) -> CursorDiagnosticCredential {
        guard let token else { return .failure(.noCredential) }
        let plain = CursorAppAuthSession(accessToken: token)
        if Self.isCompactJWT(token), plain.isUsable(now: now) { return .usable(plain) }
        guard token.hasPrefix(Self.envelope) else {
            let encrypted = token.hasPrefix("cursor-safe-storage:") || CursorAppAuthStore.isEncryptedAtRest(token)
            return .failure(encrypted ? .unsupportedFormat : .noCredential)
        }
        let encoded = String(token.dropFirst(Self.envelope.count))
        guard let data = Data(base64Encoded: encoded), ChromiumSafeStorage.supports(data) else {
            return .failure(.unsupportedFormat)
        }
        if let failure { return .failure(failure) }
        let allowInteraction = !attemptedInteraction
        attemptedInteraction = true
        let state: CursorAccountEventsDiagnostic.State
        switch keychain.read(allowInteraction: allowInteraction) {
        case .password(let password):
            guard let token = ChromiumSafeStorage.decrypt(data, password: password),
                  Self.isCompactJWT(token),
                  let identity = try? CursorAppAuthIdentity(jwt: token),
                  let expiresAt = identity.expiresAt else { return .failure(.decryptionFailed) }
            guard expiresAt.timeIntervalSince(now) > 60 else { return .failure(.noCredential) }
            return .usable(CursorAppAuthSession(accessToken: token))
        case .denied: state = .keychainDenied
        case .interactionRequired: state = .keychainInteractionRequired
        case .notFound: state = .keychainNotFound
        case .failed: state = .keychainFailed
        }
        failure = state
        return .failure(state)
    }

    private static func isCompactJWT(_ token: String) -> Bool {
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        return segments.count == 3 && segments.allSatisfy { segment in
            !segment.isEmpty && segment.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                    || byte == 45 || byte == 95
            }
        }
    }
}
