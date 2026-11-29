import Foundation

/// Token counts a provider reported for one request. Every field is optional
/// because providers report different subsets; `total` falls back to the sum.
public struct ModelTokenUsage: Equatable, Sendable, Codable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var reportedTotal: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, reportedTotal: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.reportedTotal = reportedTotal
    }

    /// What the daily token budget is charged.
    public var total: Int {
        if let reportedTotal { return max(0, reportedTotal) }
        return max(0, inputTokens ?? 0) + max(0, outputTokens ?? 0)
    }
}

/// Why a call was not made. Every caller must be able to live with any of
/// these: it is the normal answer while the feature is off, and it never
/// reaches the UI as an error.
public enum ModelUnavailableReason: Equatable, Sendable {
    /// The master switch is off.
    case disabled
    /// No provider is routed for this use, or the routed one no longer exists.
    case notConfigured
    /// The caller's data class is not permitted to leave the Mac.
    case notPermitted
    /// Cost data privacy mode is on; nothing is sent while it is.
    case privacyMode
    /// Demo mode never reaches the network.
    case demoMode
    /// The day's request or token budget is spent.
    case budgetExhausted(ModelBudgetKind)
    /// The routed endpoint needs a key and none is stored.
    case missingAPIKey
    /// The vault could not be read (locked Keychain, kill switch).
    case credentialUnavailable
    /// `model_usage.json` exists but could not be read, so today's counts
    /// are unknown; budgeted calls are refused until the next local day.
    case usageStateUnreadable
    /// The endpoint's configuration is not one this layer will send to
    /// (non-HTTPS remote URL, malformed URL, empty model id).
    case invalidConfiguration

    /// Stable identifier for logs and the state file.
    public var code: String {
        switch self {
        case .disabled: "disabled"
        case .notConfigured: "notConfigured"
        case .notPermitted: "notPermitted"
        case .privacyMode: "privacyMode"
        case .demoMode: "demoMode"
        case let .budgetExhausted(kind): "budgetExhausted.\(kind.rawValue)"
        case .missingAPIKey: "missingAPIKey"
        case .credentialUnavailable: "credentialUnavailable"
        case .usageStateUnreadable: "usageStateUnreadable"
        case .invalidConfiguration: "invalidConfiguration"
        }
    }
}

public enum ModelBudgetKind: String, Equatable, Sendable, Codable {
    case requests
    case tokens
}

/// A request that was sent (or tried to be) and failed. The cases are the
/// categories a caller can act on; none carries a response body, a header
/// value or a URL, so a description of one is always safe to log or show.
public enum ModelCallError: Error, Equatable, Sendable {
    /// 401/403, or a provider's "invalid key" body.
    case authentication
    /// 429 (or an overload status). `retryAfter` is the server's hint in
    /// seconds when it sent one.
    case rateLimited(retryAfter: TimeInterval?)
    case modelNotFound
    case contextLengthExceeded
    /// The provider declined to answer (a refusal, a safety block).
    case refused
    case timeout
    case cancelled
    /// The body passed `maxResponseBytes`; the transfer was cut off.
    case responseTooLarge(limit: Int)
    /// A redirect to another host or scheme was refused.
    case redirectRefused
    /// Connection-level failure: DNS, TLS, offline, reset.
    case network
    /// 5xx other than overload.
    case server(status: Int)
    /// Any other non-2xx.
    case http(status: Int)
    /// A 2xx whose body could not be read as the documented shape.
    case invalidResponse
    /// The request could not be built (bad URL, invalid question set).
    case invalidRequest(String)

    /// Stable category for logs, the state file and the Settings page.
    public var category: String {
        switch self {
        case .authentication: "authentication"
        case .rateLimited: "rateLimited"
        case .modelNotFound: "modelNotFound"
        case .contextLengthExceeded: "contextLengthExceeded"
        case .refused: "refused"
        case .timeout: "timeout"
        case .cancelled: "cancelled"
        case .responseTooLarge: "responseTooLarge"
        case .redirectRefused: "redirectRefused"
        case .network: "network"
        case .server: "server"
        case .http: "http"
        case .invalidResponse: "invalidResponse"
        case .invalidRequest: "invalidRequest"
        }
    }

    /// The HTTP status, when the failure has one.
    public var status: Int? {
        switch self {
        case let .server(status), let .http(status): status
        default: nil
        }
    }
}

extension ModelCallError: LocalizedError {
    /// English, fixed, and free of anything the server sent. The Settings
    /// page localizes by `category`; this exists so a `String(describing:)`
    /// of the error in some log line can never carry more than this.
    public var errorDescription: String? {
        switch self {
        case .authentication: "The endpoint rejected the API key."
        case let .rateLimited(retryAfter):
            if let retryAfter { "Rate limited; retry after \(Int(retryAfter.rounded(.up))) s." } else { "Rate limited." }
        case .modelNotFound: "The model was not found."
        case .contextLengthExceeded: "The request is longer than the model's context."
        case .refused: "The model declined to answer."
        case .timeout: "The request timed out."
        case .cancelled: "The request was cancelled."
        case let .responseTooLarge(limit): "The response exceeded \(limit) bytes."
        case .redirectRefused: "A redirect to another host was refused."
        case .network: "The network request failed."
        case let .server(status): "The server failed (HTTP \(status))."
        case let .http(status): "The request failed (HTTP \(status))."
        case .invalidResponse: "The response could not be read."
        case let .invalidRequest(reason): "The request is invalid: \(reason)."
        }
    }
}

/// What every public call on `ModelGateway` returns. It never throws, so no
/// caller — and no view — has an error path it can forget.
public enum ModelResult<Value: Sendable>: Sendable {
    case success(Value)
    case unavailable(ModelUnavailableReason)
    case failed(ModelCallError)

    public var value: Value? {
        if case let .success(value) = self { return value }
        return nil
    }

    public var unavailableReason: ModelUnavailableReason? {
        if case let .unavailable(reason) = self { return reason }
        return nil
    }

    public var error: ModelCallError? {
        if case let .failed(error) = self { return error }
        return nil
    }
}

extension ModelResult: Equatable where Value: Equatable {}

/// The text a generative endpoint returned.
public struct GenerationResult: Equatable, Sendable {
    public var text: String
    public var usage: ModelTokenUsage?
    /// The model id the provider says answered, when it says.
    public var model: String?
    /// `true` when the provider stopped at `maxOutputTokens`.
    public var truncated: Bool

    public init(text: String, usage: ModelTokenUsage? = nil, model: String? = nil, truncated: Bool = false) {
        self.text = text
        self.usage = usage
        self.model = model
        self.truncated = truncated
    }
}

/// A generation request. `system` and `user` are the only content fields;
/// nothing else the layer sends carries user data.
public struct GenerationRequest: Equatable, Sendable {
    public var system: String?
    public var user: String
    public var maxOutputTokens: Int
    /// `nil` sends no sampling parameter at all, which every protocol
    /// accepts. Anthropic's current API rejects sampling parameters, so the
    /// Anthropic client never sends one.
    public var temperature: Double?

    public init(system: String? = nil, user: String, maxOutputTokens: Int, temperature: Double? = nil) {
        self.system = system
        self.user = user
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
    }
}

/// The result of a Settings "Test connection".
public struct ModelConnectionTestResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case succeeded
        case unavailable(ModelUnavailableReason)
        case failed(ModelCallError)
    }

    public var outcome: Outcome
    public var elapsed: TimeInterval
    /// `true` when nothing was sent because demo mode answered instead.
    public var simulated: Bool

    public init(outcome: Outcome, elapsed: TimeInterval, simulated: Bool = false) {
        self.outcome = outcome
        self.elapsed = elapsed
        self.simulated = simulated
    }
}
