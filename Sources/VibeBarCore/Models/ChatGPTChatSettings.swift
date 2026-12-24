import Foundation

public struct ChatGPTChatSettings: Codable, Hashable, Sendable {
    /// Keep writing both flags for readers that default missing keys to true.
    public static let currentDefaultsVersion = 1
    public var enabled = false
    public var trackProModels = false
    public var defaultsVersion = ChatGPTChatSettings.currentDefaultsVersion
    public init() {}
    private enum CodingKeys: String, CodingKey { case enabled, trackProModels, defaultsVersion }
    public init(from decoder: Decoder) throws {
        self.init()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(false, forKey: .enabled)
        try container.encode(false, forKey: .trackProModels)
        try container.encode(Self.currentDefaultsVersion, forKey: .defaultsVersion)
    }

    public var sanitized: Self { Self() }
}

/// What one read of the saved history covered, so a count can say how much
/// of the window it actually saw.
public struct ChatGPTChatHistorySummary: Codable, Hashable, Sendable {
    public var queriedAt: Date
    public var observedFrom: Date
    /// Every conversation updated inside the window was read this round or
    /// was already cached at its current revision.
    public var complete: Bool
    public var conversationsRead: Int
    public var excludedWorkConversations: Int
    public var unclassifiedTurns: Int
    public var failedConversations: Int
    public init(queriedAt: Date, observedFrom: Date, complete: Bool, conversationsRead: Int,
                excludedWorkConversations: Int, unclassifiedTurns: Int, failedConversations: Int) {
        self.queriedAt = queriedAt; self.observedFrom = observedFrom; self.complete = complete
        self.conversationsRead = conversationsRead; self.excludedWorkConversations = excludedWorkConversations
        self.unclassifiedTurns = unclassifiedTurns; self.failedConversations = failedConversations
    }
}

public struct ChatGPTChatSummary: Codable, Hashable, Sendable {
    public var transport: String
    public var planVerified: Bool?
    public var accountIdentity: String?
    public var history: ChatGPTChatHistorySummary?
    public init(transport: String, planVerified: Bool? = nil, accountIdentity: String? = nil,
                history: ChatGPTChatHistorySummary? = nil) {
        self.transport = transport; self.planVerified = planVerified; self.accountIdentity = accountIdentity
        self.history = history
    }
}
