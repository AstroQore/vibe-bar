import Foundation

/// Which configured endpoint a key belongs to.
public enum ModelCredentialOwner: Equatable, Hashable, Sendable {
    case generative(id: String)
    case decision(id: String)

    /// Vault account name. Endpoint ids are app-generated UUID strings; the
    /// account is derived from them and never from anything the user typed.
    var account: String {
        switch self {
        case let .generative(id): "generative.\(VibeBarLocalStore.safeFileComponent(id))"
        case let .decision(id): "decision.\(VibeBarLocalStore.safeFileComponent(id))"
        }
    }
}

/// What a vault read found. "Could not read" is kept apart from "nothing
/// stored", for the reason `EInkCredentialProbe` gives.
public enum ModelCredentialProbe: Equatable, Sendable {
    case key(String)
    case missing
    case unavailable
}

/// Where model API keys are kept. Injectable so the gateway's tests never
/// touch the Keychain.
public protocol ModelAPIKeyStore: Sendable {
    func probe(_ owner: ModelCredentialOwner) -> ModelCredentialProbe
    func write(_ key: String, for owner: ModelCredentialOwner) throws
    func delete(_ owner: ModelCredentialOwner) throws
}

/// Model API keys, in the credential vault and nowhere else.
///
/// `settings.json` records only each endpoint's `apiKeyPresent`. A key is read
/// through here for every request and handed straight to the request builder;
/// it is never copied into settings, `~/.vibebar/`, a log line, an error, or
/// MCP output.
public struct ModelEndpointCredentialStore: ModelAPIKeyStore {
    public static let service = "com.astroqore.VibeBar.model-endpoints"

    public init() {}

    public func probe(_ owner: ModelCredentialOwner) -> ModelCredentialProbe {
        do {
            let key = try VibeBarCredentialVault.readString(service: Self.service, account: owner.account)
            return key.isEmpty ? .missing : .key(key)
        } catch KeychainStore.KeychainError.itemNotFound {
            return .missing
        } catch {
            return .unavailable
        }
    }

    public func write(_ key: String, for owner: ModelCredentialOwner) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try VibeBarCredentialVault.writeString(service: Self.service, account: owner.account, value: trimmed)
    }

    public func delete(_ owner: ModelCredentialOwner) throws {
        do {
            try VibeBarCredentialVault.delete(service: Self.service, account: owner.account)
        } catch KeychainStore.KeychainError.itemNotFound {
            // Nothing stored is the state a delete wanted.
        }
    }
}
