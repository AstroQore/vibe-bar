import Foundation

/// Everything the optional model-calling layer persists in `settings.json`,
/// under its own top-level `modelEndpoints` key.
///
/// This is the only place a remote model is described, and it never holds a
/// secret: every API key lives in the credential vault behind
/// `ModelEndpointCredentialStore`, and an endpoint here records only whether
/// one was stored (`apiKeyPresent`). Its own top-level key for the same reason
/// `einkSync` has one — `SettingsDocument` merges two clients' writes at
/// top-level-key granularity, so editing an endpoint must not rewrite any
/// unrelated setting.
///
/// Everything defaults to off. A fresh install, an upgrade, and a settings
/// file this build cannot read all decode to `.default`: the master switch
/// off, no endpoint, no route, and no data class permitted to leave the Mac.
public struct ModelEndpointSettings: Codable, Equatable, Sendable {
    /// Master switch. While it is off no caller reaches the network; only an
    /// explicit "Test connection" may, and it carries no user data.
    public var enabled: Bool
    public var generativeEndpoints: [GenerativeEndpointConfig]
    public var decisionProviders: [DecisionProviderConfig]
    public var routing: ModelPurposeRouting
    /// The data classes the user allowed to be sent. Empty by default: each
    /// one is opened separately in Settings.
    public var permittedDataClasses: Set<ModelDataClass>
    public var budget: ModelBudgetSettings
    /// The applications built on this layer (`InsightPurpose`): one switch
    /// each, all off by default, plus a per-purpose daily request cap.
    public var insights: ModelInsightSettings

    public init(
        enabled: Bool = false,
        generativeEndpoints: [GenerativeEndpointConfig] = [],
        decisionProviders: [DecisionProviderConfig] = [],
        routing: ModelPurposeRouting = .init(),
        permittedDataClasses: Set<ModelDataClass> = [],
        budget: ModelBudgetSettings = .default,
        insights: ModelInsightSettings = .default
    ) {
        self.enabled = enabled
        self.generativeEndpoints = generativeEndpoints
        self.decisionProviders = decisionProviders
        self.routing = routing
        self.permittedDataClasses = permittedDataClasses
        self.budget = budget
        self.insights = insights
    }

    public static let `default` = ModelEndpointSettings()

    public func generativeEndpoint(id: String?) -> GenerativeEndpointConfig? {
        guard let id else { return nil }
        return generativeEndpoints.first { $0.id == id }
    }

    public func decisionProvider(id: String?) -> DecisionProviderConfig? {
        guard let id else { return nil }
        return decisionProviders.first { $0.id == id }
    }

    /// Drops duplicate ids, clamps the budget, and clears a route that points
    /// at an endpoint that no longer exists — a dangling route must read as
    /// "off", never as "whichever endpoint happens to be first".
    public var sanitized: ModelEndpointSettings {
        var copy = self
        var seenGenerative = Set<String>()
        copy.generativeEndpoints = generativeEndpoints
            .filter { !$0.id.isEmpty && seenGenerative.insert($0.id).inserted }
        var seenDecision = Set<String>()
        copy.decisionProviders = decisionProviders
            .filter { !$0.id.isEmpty && seenDecision.insert($0.id).inserted }
            .map { provider in
                var provider = provider
                if provider.kind == .generativeFallback,
                   let target = provider.fallbackEndpointID,
                   !seenGenerative.contains(target) {
                    provider.fallbackEndpointID = nil
                }
                return provider
            }
        if let id = copy.routing.generationEndpointID, !seenGenerative.contains(id) {
            copy.routing.generationEndpointID = nil
        }
        if let id = copy.routing.decisionProviderID, !seenDecision.contains(id) {
            copy.routing.decisionProviderID = nil
        }
        copy.budget = budget.clamped
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, generativeEndpoints, decisionProviders, routing, permittedDataClasses, budget, insights
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Unknown data classes from a newer build are dropped rather than
        // failing the whole block: a permission this build cannot name is a
        // permission it cannot grant.
        let rawClasses = c.lenient([String].self, .permittedDataClasses, [])
        self.init(
            enabled: c.lenient(Bool.self, .enabled, false),
            generativeEndpoints: c.lenient([LossyGenerativeEndpoint].self, .generativeEndpoints, []).compactMap(\.value),
            decisionProviders: c.lenient([LossyDecisionProvider].self, .decisionProviders, []).compactMap(\.value),
            routing: c.lenient(ModelPurposeRouting.self, .routing, .init()),
            permittedDataClasses: Set(rawClasses.compactMap(ModelDataClass.init(rawValue:))),
            budget: c.lenient(ModelBudgetSettings.self, .budget, .default),
            insights: c.lenient(ModelInsightSettings.self, .insights, .default)
        )
        self = sanitized
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(generativeEndpoints, forKey: .generativeEndpoints)
        try c.encode(decisionProviders, forKey: .decisionProviders)
        try c.encode(routing, forKey: .routing)
        try c.encode(permittedDataClasses.map(\.rawValue).sorted(), forKey: .permittedDataClasses)
        try c.encode(budget.clamped, forKey: .budget)
        try c.encode(insights, forKey: .insights)
    }

    private struct LossyGenerativeEndpoint: Decodable {
        let value: GenerativeEndpointConfig?
        init(from decoder: Decoder) throws { value = try? GenerativeEndpointConfig(from: decoder) }
    }

    private struct LossyDecisionProvider: Decodable {
        let value: DecisionProviderConfig?
        init(from decoder: Decoder) throws { value = try? DecisionProviderConfig(from: decoder) }
    }
}

// MARK: - Generative endpoints

/// The three wire protocols a generative endpoint can speak. Each is a
/// request/response shape, not a vendor: a local server or a proxy that
/// implements OpenAI's Chat Completions is configured as `.openAIChat`.
public enum ModelWireProtocol: String, Codable, CaseIterable, Sendable, Identifiable {
    /// `POST {base}/chat/completions`, `Authorization: Bearer`. The base URL
    /// includes the version segment, as OpenAI's own SDKs expect
    /// (`https://api.openai.com/v1`).
    case openAIChat = "openai-chat"
    /// `POST {base}/v1/messages`, `x-api-key` + `anthropic-version`.
    case anthropicMessages = "anthropic-messages"
    /// `POST {base}/v1beta/models/{model}:generateContent`, `x-goog-api-key`.
    /// Gemini's OpenAI-compatible entry is reached with `.openAIChat` and the
    /// base URL `https://generativelanguage.googleapis.com/v1beta/openai`.
    case geminiGenerateContent = "gemini-generate-content"

    public var id: String { rawValue }

    /// The base URL a new endpoint of this protocol starts with.
    public var defaultBaseURL: String {
        switch self {
        case .openAIChat: "https://api.openai.com/v1"
        case .anthropicMessages: "https://api.anthropic.com"
        case .geminiGenerateContent: "https://generativelanguage.googleapis.com"
        }
    }
}

public struct GenerativeEndpointConfig: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var wireProtocol: ModelWireProtocol
    public var baseURL: String
    public var modelID: String
    /// Mirrors the vault: `true` once a key was stored. Never the key.
    public var apiKeyPresent: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        wireProtocol: ModelWireProtocol,
        baseURL: String? = nil,
        modelID: String,
        apiKeyPresent: Bool = false
    ) {
        self.id = id
        self.name = name
        self.wireProtocol = wireProtocol
        self.baseURL = baseURL ?? wireProtocol.defaultBaseURL
        self.modelID = modelID
        self.apiKeyPresent = apiKeyPresent
    }
}

// MARK: - Decision providers

/// The decision-model vendors this build can talk to, plus the fallback that
/// approximates the three primitives with a generative endpoint.
public enum DecisionProviderKind: String, Codable, CaseIterable, Sendable, Identifiable {
    /// TypeSafe System One (`POST /v1/systemone`), model Jev.
    case typeSafe = "typesafe"
    /// OpenAI Decisions (`POST /v1/decisions`).
    case openAIDecisions = "openai-decisions"
    /// Gemini Decisions (`POST /v1beta/decisions`), model Gemini Decision 1.
    case geminiDecisions = "gemini-decisions"
    /// Any configured generative endpoint asked for strict JSON. Its
    /// probabilities are the model's own guesses and are reported with
    /// `calibrated == false`.
    case generativeFallback = "generative-fallback"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .typeSafe: "TypeSafe"
        case .openAIDecisions: "OpenAI"
        case .geminiDecisions: "Google AI"
        case .generativeFallback: "Generative fallback"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .typeSafe: "https://api.typesafe.ai"
        case .openAIDecisions: "https://api.openai.com/v1"
        case .geminiDecisions: "https://generativelanguage.googleapis.com"
        case .generativeFallback: ""
        }
    }

    public var defaultModelID: String {
        switch self {
        case .typeSafe: "jev-latest"
        case .openAIDecisions: "gpt-6-luna"
        case .geminiDecisions: "gemini-decision-1"
        case .generativeFallback: ""
        }
    }

    /// Whether the vendor documents its probabilities as calibrated. The
    /// fallback never is; OpenAI's documentation calls the values
    /// probabilities without claiming calibration, so they are not marked
    /// calibrated either.
    public var isCalibrated: Bool {
        switch self {
        case .typeSafe, .geminiDecisions: true
        case .openAIDecisions, .generativeFallback: false
        }
    }

    /// `false` only for the fallback, which borrows its endpoint's key.
    public var needsOwnCredential: Bool { self != .generativeFallback }
}

public struct DecisionProviderConfig: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var kind: DecisionProviderKind
    public var baseURL: String
    public var modelID: String
    public var apiKeyPresent: Bool
    /// `.generativeFallback` only: the generative endpoint it borrows.
    public var fallbackEndpointID: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        kind: DecisionProviderKind,
        baseURL: String? = nil,
        modelID: String? = nil,
        apiKeyPresent: Bool = false,
        fallbackEndpointID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL ?? kind.defaultBaseURL
        self.modelID = modelID ?? kind.defaultModelID
        self.apiKeyPresent = apiKeyPresent
        self.fallbackEndpointID = fallbackEndpointID
    }
}

// MARK: - Routing

/// Which configured provider answers each use. `nil` is "off": callers of
/// that use get `.unavailable(.notConfigured)`.
public struct ModelPurposeRouting: Codable, Equatable, Sendable {
    public var decisionProviderID: String?
    public var generationEndpointID: String?

    public init(decisionProviderID: String? = nil, generationEndpointID: String? = nil) {
        self.decisionProviderID = decisionProviderID
        self.generationEndpointID = generationEndpointID
    }
}

/// The two uses a caller can ask for.
public enum ModelUse: String, Codable, CaseIterable, Sendable {
    case decision
    case generation
}

// MARK: - Data classes

/// What kind of content a call carries off the Mac. Every caller must name
/// one, and each is permitted separately in Settings; none is permitted by
/// default.
public enum ModelDataClass: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Counts, names of tools, timestamps, model ids — no text the user or
    /// an agent wrote.
    case metadataOnly
    /// A note the memory feature derived and the user can read.
    case memoryNote
    /// Text quoted from an agent session log.
    case sessionExcerpt

    public var id: String { rawValue }
}

/// Who is calling and with what. Both fields are required, so a call site
/// cannot reach the network without saying what it sends.
public struct ModelCallPurpose: Equatable, Sendable {
    /// A short code identifier such as `memory.summarize`. Logged (sanitized)
    /// with the call's counts; never shown to a model.
    public let purpose: String
    public let dataClass: ModelDataClass

    public init(purpose: String, dataClass: ModelDataClass) {
        self.purpose = purpose
        self.dataClass = dataClass
    }
}

// MARK: - Budget

public struct ModelBudgetSettings: Codable, Equatable, Sendable {
    public static let `default` = ModelBudgetSettings()

    public static let requestLimitRange = 1...10_000
    public static let tokenLimitRange = 1_000...50_000_000
    public static let concurrencyRange = 1...8
    public static let timeoutRange = 5...300

    /// Requests sent per local calendar day, failed ones included.
    public var dailyRequestLimit: Int
    /// Input plus output tokens reported per local calendar day.
    public var dailyTokenLimit: Int
    public var maxConcurrentRequests: Int
    /// Wall-clock ceiling for one HTTP request, in seconds.
    public var requestTimeoutSeconds: Int

    public init(
        dailyRequestLimit: Int = 200,
        dailyTokenLimit: Int = 200_000,
        maxConcurrentRequests: Int = 2,
        requestTimeoutSeconds: Int = 30
    ) {
        self.dailyRequestLimit = dailyRequestLimit
        self.dailyTokenLimit = dailyTokenLimit
        self.maxConcurrentRequests = maxConcurrentRequests
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    public var clamped: ModelBudgetSettings {
        ModelBudgetSettings(
            dailyRequestLimit: Self.clamp(dailyRequestLimit, Self.requestLimitRange),
            dailyTokenLimit: Self.clamp(dailyTokenLimit, Self.tokenLimitRange),
            maxConcurrentRequests: Self.clamp(maxConcurrentRequests, Self.concurrencyRange),
            requestTimeoutSeconds: Self.clamp(requestTimeoutSeconds, Self.timeoutRange)
        )
    }

    private static func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private enum CodingKeys: String, CodingKey {
        case dailyRequestLimit, dailyTokenLimit, maxConcurrentRequests, requestTimeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Self.default
        self.init(
            dailyRequestLimit: c.lenient(Int.self, .dailyRequestLimit, fallback.dailyRequestLimit),
            dailyTokenLimit: c.lenient(Int.self, .dailyTokenLimit, fallback.dailyTokenLimit),
            maxConcurrentRequests: c.lenient(Int.self, .maxConcurrentRequests, fallback.maxConcurrentRequests),
            requestTimeoutSeconds: c.lenient(Int.self, .requestTimeoutSeconds, fallback.requestTimeoutSeconds)
        )
        self = clamped
    }
}

// MARK: - Connection-test identity

extension ModelEndpointSettings {
    /// What a connection test of the generative endpoint `id` depends on:
    /// protocol, base URL and model id. `nil` once the endpoint is gone. A
    /// test still running when this changes is testing something the user
    /// no longer has, so Settings cancels it; a rename does not change it.
    public func connectionTestSignature(generativeID id: String) -> String? {
        guard let endpoint = generativeEndpoint(id: id) else { return nil }
        return Self.signature(endpoint)
    }

    /// As `connectionTestSignature(generativeID:)`, for a decision provider;
    /// a generative fallback also depends on the endpoint it borrows.
    public func connectionTestSignature(decisionID id: String) -> String? {
        guard let provider = decisionProvider(id: id) else { return nil }
        var parts = [provider.kind.rawValue, provider.baseURL, provider.modelID]
        if provider.kind == .generativeFallback {
            parts.append(provider.fallbackEndpointID.flatMap { connectionTestSignature(generativeID: $0) } ?? "-")
        }
        return parts.joined(separator: "\u{1F}")
    }

    private static func signature(_ endpoint: GenerativeEndpointConfig) -> String {
        [endpoint.wireProtocol.rawValue, endpoint.baseURL, endpoint.modelID].joined(separator: "\u{1F}")
    }
}
