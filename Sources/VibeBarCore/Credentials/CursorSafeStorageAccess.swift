import Foundation
import Security

enum CursorSafeStorageResult: Equatable, Sendable {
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
    static func query(account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Cursor Safe Storage"
        ]
        if let account {
            query[kSecAttrAccount as String] = account
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecReturnData as String] = true
        } else {
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            query[kSecReturnAttributes as String] = true
        }
        return query
    }

    static func selectAccount(_ accounts: [String]) -> String? {
        let unique = Set(accounts.filter { !$0.isEmpty })
        // Electron's reported current label, followed by the legacy label.
        if unique.contains("Cursor Key") { return "Cursor Key" }
        if unique.contains("Cursor") { return "Cursor" }
        return unique.count == 1 ? unique.first : nil
    }

    static func mapStatus(_ status: OSStatus) -> CursorSafeStorageResult {
        switch status {
        case errSecUserCanceled, errSecAuthFailed: return .denied
        case errSecInteractionNotAllowed: return .interactionRequired
        case errSecItemNotFound: return .notFound
        default: return .failed
        }
    }

    func read(allowInteraction: Bool) -> CursorSafeStorageResult {
        guard !DemoMode.isEnabled, !KeychainAccessGate.isDisabled else { return .failed }
        var metadata = Self.query(account: nil)
        KeychainNoUIQuery.apply(to: &metadata)
        var result: CFTypeRef?
        let metadataStatus = SecItemCopyMatching(metadata as CFDictionary, &result)
        guard metadataStatus == errSecSuccess else { return Self.mapStatus(metadataStatus) }
        let items = result as? [[String: Any]] ?? []
        let accounts = items.compactMap { $0[kSecAttrAccount as String] as? String }
        guard let account = Self.selectAccount(accounts) else { return accounts.isEmpty ? .notFound : .failed }

        var query = Self.query(account: account)
        if !allowInteraction { KeychainNoUIQuery.apply(to: &query) }
        result = nil
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return Self.mapStatus(status) }
        guard let bytes = result as? Data,
              let password = String(data: bytes, encoding: .utf8),
              !password.isEmpty else { return .failed }
        return .password(password)
    }
}

enum CursorDiagnosticCredential: Sendable {
    case usable(CursorAppAuthSession)
    case failure(CursorAccountEventsDiagnostic.State)
}

/// Coalesces concurrent reads and moves Security.framework's synchronous
/// wait onto a GCD queue. A denial or authentication failure stays sticky until retry.
actor CursorDiagnosticAuth {
    private static let envelope = "cursor-safe-storage:v1:"
    private let keychain: any CursorSafeStorageReading
    private let keychainQueue = DispatchQueue(label: "com.astroqore.VibeBar.cursor-keychain")
    private var denied = false
    private var authorized = false
    private var pendingRead: Task<CursorSafeStorageResult, Never>?

    init(keychain: any CursorSafeStorageReading = CursorSystemSafeStorage()) {
        self.keychain = keychain
    }

    func retryKeychainAccess() {
        denied = false
        authorized = false
    }

    func resolve(_ token: String?, now: Date) async -> CursorDiagnosticCredential {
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
        switch await readKeychain() {
        case .password(let password):
            guard let token = ChromiumSafeStorage.decrypt(data, password: password),
                  Self.isCompactJWT(token),
                  let identity = try? CursorAppAuthIdentity(jwt: token),
                  let expiresAt = identity.expiresAt else { return .failure(.decryptionFailed) }
            guard expiresAt.timeIntervalSince(now) > 60 else { return .failure(.noCredential) }
            return .usable(CursorAppAuthSession(accessToken: token))
        case .denied: return .failure(.keychainDenied)
        case .interactionRequired: return .failure(.keychainInteractionRequired)
        case .notFound: return .failure(.keychainNotFound)
        case .failed: return .failure(.keychainFailed)
        }
    }

    private func readKeychain() async -> CursorSafeStorageResult {
        if denied { return .denied }
        if let pendingRead { return await pendingRead.value }

        let readSilently = authorized
        let queue = keychainQueue
        let reader = keychain
        let task = Task {
            await withCheckedContinuation { (continuation: CheckedContinuation<CursorSafeStorageResult, Never>) in
                queue.async {
                    let result = reader.read(allowInteraction: !readSilently)
                    if readSilently, result == .interactionRequired {
                        continuation.resume(returning: reader.read(allowInteraction: true))
                    } else {
                        continuation.resume(returning: result)
                    }
                }
            }
        }
        pendingRead = task
        let result = await task.value
        if result == .denied { denied = true }
        if case .password = result { authorized = true }
        pendingRead = nil
        return result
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
