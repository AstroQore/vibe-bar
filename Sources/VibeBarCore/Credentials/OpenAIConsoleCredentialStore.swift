import Foundation

/// The OpenAI Platform session bearer stays in the credential vault.
package enum OpenAIConsoleCredentialStore {
    private static let service = "com.astroqore.VibeBar.console-credits"
    private static let account = "openai-platform"

    package static let sessionPrefix = "sess-"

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

    package static func clear() throws {
        do {
            try VibeBarCredentialVault.delete(service: service, account: account)
        } catch KeychainStore.KeychainError.itemNotFound {
            // Already clear.
        }
    }
}
