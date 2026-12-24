import Foundation

/// Used only by the explicit v2 diagnostic. Account and principal fields
/// are intentionally absent. Identifiers and meter values never enter a DTO.
struct CursorBillingItemsPage: Decodable {
    struct Pagination: Decodable {
        let hasMore: Bool
        let nextCursor: String?
    }

    struct Item: Decodable {
        struct DisplayExtras: Decodable {
            let model: String?
        }

        struct Pricing: Decodable {
            let contracted: String?
        }

        let billingItemId: String?
        let eventTime: String?
        let product: String?
        let clientType: String?
        let deviceId: String?
        let clientId: String?
        let requestId: String?
        let machineId: String?
        let displayExtras: DisplayExtras?
        let pricing: Pricing?
        let totalTokens: Meter?
        let usage: [String: Meter]?

        var source: CursorAccountEventsDiagnostic.SourceCoverage.Source {
            let model = displayExtras?.model ?? ""
            if product?.lowercased() == "grok-bot"
                || CursorCostUsageFetcher.isGrokBot(clientType: clientType, model: model) {
                return .botOrCloud
            }
            // The product "cursor" alone does not distinguish an editor,
            // CLI, or cloud client. Use only an explicit client hint.
            switch clientType?.lowercased() {
            case "cli", "cursor-cli", "grok-cli": return .cli
            case "desktop", "cursor-desktop", "grok-desktop", "editor": return .desktop
            case "cloud", "cloud-agent", "background-agent", "bot": return .botOrCloud
            default: return .unknown
            }
        }

        var coveredFields: [String] {
            let labels: [(String, String?)] = [
                ("billingItemId", billingItemId), ("eventTime", eventTime),
                ("product", product), ("clientType", clientType), ("deviceId", deviceId),
                ("clientId", clientId), ("requestId", requestId), ("machineId", machineId),
                ("displayExtras.model", displayExtras?.model), ("pricing.contracted", pricing?.contracted)
            ]
            var result = labels.compactMap { label, value in value?.isEmpty == false ? label : nil }
            if totalTokens != nil { result.append("totalTokens") }
            // Keep these output names fixed, even if the server adds meters.
            let meters = [
                ("prompt-text-tokens", "Prompt text tokens", "usage.inputTokens"),
                ("cached-prompt-text-tokens", "Cached prompt text tokens", "usage.cacheReadTokens"),
                ("cache-write-text-tokens", "Cache write text tokens", "usage.cacheWriteTokens"),
                ("completion-text-tokens", "Completion text tokens", "usage.outputTokens")
            ]
            for (wire, alias, field) in meters where usage?[wire] != nil || usage?[alias] != nil {
                result.append(field)
            }
            return result
        }
    }

    struct Meter: Decodable {
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if (try? container.decode(UInt64.self)) != nil { return }
            if let text = try? container.decode(String.self), UInt64(text) != nil { return }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid Cursor billing meter")
        }
    }

    let data: [Item]
    let pagination: Pagination?
}
