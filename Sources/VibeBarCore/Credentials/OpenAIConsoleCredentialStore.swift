import CryptoKit
import Foundation

/// A Platform session bearer and the organization it reads.
struct OpenAIConsoleSession: Sendable, Equatable {
    let token: String
    let organization: String?
    /// Obtained from a browser login, so it can be obtained again. A pasted
    /// session is never replaced on its own.
    let isImported: Bool

    init(token: String, organization: String? = nil, isImported: Bool = false) {
        self.token = token
        self.organization = organization
        self.isImported = isImported
    }

    /// Process-local. A renewed session for the same organization is the same
    /// source, so a failed read after a renewal keeps the last balance.
    var identity: Int {
        guard isImported, let organization else { return token.hashValue }
        return organization.hashValue
    }

    static func validatedOrganization(_ id: String) -> String? {
        guard id.hasPrefix("org-"), id.utf8.count > 4, id.utf8.count <= 128,
              id.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                      || byte == 45 || byte == 95
              }) else { return nil }
        return id
    }
}

struct OpenAIConsoleSessionStore: Sendable {
    let read: @Sendable () throws -> OpenAIConsoleSession
    let write: @Sendable (OpenAIConsoleSession) throws -> Void

    static let vault = Self(
        read: { try OpenAIConsoleCredentialStore.readSession() },
        write: { try OpenAIConsoleCredentialStore.write($0) }
    )
}

/// Spaces out the exchanges that replace an expired imported session, since
/// each may open another session at OpenAI. An import the person starts is
/// not limited by it.
actor OpenAIConsoleRenewalLimit {
    static let shared = OpenAIConsoleRenewalLimit()

    private static let interval: TimeInterval = 30 * 60
    private var nextAllowedAt = Date.distantPast
    private var streak = 0

    func claim(at now: Date = Date()) -> Bool {
        guard now >= nextAllowedAt else { return false }
        nextAllowedAt = now.addingTimeInterval(Self.interval * Double(1 << min(streak, 5)))
        streak += 1
        return true
    }

    func recordImport(at now: Date = Date()) {
        streak = 0
        nextAllowedAt = now.addingTimeInterval(Self.interval)
    }

    /// The next wait is short again; the current one still runs out.
    func recordHealthyRead() { streak = 0 }
}

/// The OpenAI Platform session bearer stays in the credential vault.
package enum OpenAIConsoleCredentialStore {
    private static let service = "com.astroqore.VibeBar.console-credits"
    private static let account = "openai-platform"
    private static let importAccount = "openai-platform-import"

    /// What an import adds to the token. It names the token it belongs to, so
    /// it stops counting once another one is pasted, by any build.
    private struct ImportRecord: Codable {
        let tokenDigest: String
        let organization: String?
    }

    package static let sessionPrefix = "sess-"
    /// The site whose signed-in session an import reads.
    package static let site = "platform.openai.com"

    static func validatedToken(_ input: String) throws(APICreditReadFailure) -> String {
        let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw .noCredential }
        guard token.hasPrefix(sessionPrefix), token.utf8.count > sessionPrefix.utf8.count,
              token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw .requiresConsoleSession
        }
        return token
    }

    package static func read() throws -> String {
        try VibeBarCredentialVault.readString(service: service, account: account)
    }

    package static func write(_ input: String) throws {
        let token = try validatedToken(input)
        try VibeBarCredentialVault.writeString(service: service, account: account, value: token)
    }

    static func readSession() throws -> OpenAIConsoleSession {
        let token = try read()
        let record: ImportRecord?
        do {
            let json = try VibeBarCredentialVault.readString(service: service, account: importAccount)
            record = try? JSONDecoder().decode(ImportRecord.self, from: Data(json.utf8))
        } catch KeychainStore.KeychainError.itemNotFound {
            record = nil
        }
        guard let record, record.tokenDigest == digest(token) else { return OpenAIConsoleSession(token: token) }
        return OpenAIConsoleSession(
            token: token,
            organization: record.organization.flatMap(OpenAIConsoleSession.validatedOrganization),
            isImported: true
        )
    }

    static func write(_ session: OpenAIConsoleSession) throws {
        if session.isImported {
            let token = try validatedToken(session.token)
            let record = ImportRecord(tokenDigest: digest(token), organization: session.organization)
            try VibeBarCredentialVault.writeString(
                service: service, account: importAccount,
                value: String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
            )
        }
        try write(session.token)
    }

    package static func clear() throws {
        for account in [account, importAccount] {
            do {
                try VibeBarCredentialVault.delete(service: service, account: account)
            } catch KeychainStore.KeychainError.itemNotFound {
                // Already clear.
            }
        }
    }

    private static func digest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
