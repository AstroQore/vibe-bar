import VibeBarCore

/// Picks the catalogue string for a Models settings value — protocol,
/// provider kind, data class, unavailable reason or call error. Every
/// string comes from `L10n`; this only chooses the key.
enum ModelEndpointLabels {
    static func protocolName(_ value: ModelWireProtocol) -> String {
        switch value {
        case .openAIChat: L10n.Settings.Models.Protocols.openAIChat
        case .anthropicMessages: L10n.Settings.Models.Protocols.anthropicMessages
        case .geminiGenerateContent: L10n.Settings.Models.Protocols.geminiGenerateContent
        }
    }

    static func kindName(_ kind: DecisionProviderKind) -> String {
        switch kind {
        case .typeSafe: L10n.Settings.Models.Decision.Kind.typeSafe
        case .openAIDecisions: L10n.Settings.Models.Decision.Kind.openAI
        case .geminiDecisions: L10n.Settings.Models.Decision.Kind.gemini
        case .generativeFallback: L10n.Settings.Models.Decision.Kind.fallback
        }
    }

    static func dataClassName(_ value: ModelDataClass) -> String {
        switch value {
        case .metadataOnly: L10n.Settings.Models.Data.metadataOnly
        case .memoryNote: L10n.Settings.Models.Data.memoryNote
        case .sessionExcerpt: L10n.Settings.Models.Data.sessionExcerpt
        }
    }

    static func dataClassDetail(_ value: ModelDataClass) -> String {
        switch value {
        case .metadataOnly: L10n.Settings.Models.Data.metadataOnlyDetail
        case .memoryNote: L10n.Settings.Models.Data.memoryNoteDetail
        case .sessionExcerpt: L10n.Settings.Models.Data.sessionExcerptDetail
        }
    }

    static func reason(_ value: ModelUnavailableReason) -> String {
        switch value {
        case .disabled: L10n.Settings.Models.Reason.disabled
        case .notConfigured: L10n.Quota.Misc.notConfigured
        case .notPermitted: L10n.Settings.Models.Reason.notPermitted
        case .privacyMode: L10n.Settings.Models.Reason.privacyMode
        case .demoMode: L10n.Settings.Models.Reason.demoMode
        case .budgetExhausted: L10n.Settings.Models.Reason.budgetExhausted
        case .missingAPIKey: L10n.Settings.Models.Reason.missingAPIKey
        case .credentialUnavailable: L10n.Settings.Models.Reason.credentialUnavailable
        case .usageStateUnreadable: L10n.Settings.Models.Reason.usageStateUnreadable
        case .invalidConfiguration: L10n.Settings.Models.Reason.invalidConfiguration
        }
    }

    /// One label per `ModelCallError.category`; also reads the category
    /// string persisted in `model_usage.json`. An unknown category is shown
    /// as stored.
    static func errorCategory(_ category: String, status: Int? = nil) -> String {
        switch category {
        case "authentication": L10n.Settings.Models.Error.authentication
        case "rateLimited": L10n.Quota.Empty.RateLimited.headline
        case "modelNotFound": L10n.Settings.Models.Error.modelNotFound
        case "contextLengthExceeded": L10n.Settings.Models.Error.contextLengthExceeded
        case "refused": L10n.Settings.Models.Error.refused
        case "timeout": L10n.Settings.Models.Error.timeout
        case "cancelled": L10n.Settings.Models.Error.cancelled
        case "responseTooLarge": L10n.Settings.Models.Error.responseTooLarge
        case "redirectRefused": L10n.Settings.Models.Error.redirectRefused
        case "network": L10n.Error.network
        case "server": L10n.Settings.Models.Error.server(status: status ?? 500)
        case "http": L10n.Settings.Models.Error.http(status: status ?? 0)
        case "invalidResponse": L10n.Settings.Models.Error.invalidResponse
        case "invalidRequest": L10n.Settings.Models.Error.invalidRequest
        default: category
        }
    }

    static func error(_ value: ModelCallError) -> String {
        errorCategory(value.category, status: value.status)
    }
}
