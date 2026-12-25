import Foundation

/// Used only by the explicit v2 diagnostic. Only the principal type is
/// decoded. Billing IDs and meter values stay in memory for aggregate checks.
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
            let currency: Category?
        }

        struct Principal: Decodable {
            let type: Category?
        }

        let billingItemId: String?
        let eventTime: EventTime?
        let product: Category?
        let usageType: Category?
        let chargeCategory: Category?
        let principal: Principal?
        let hasTokenMeters: Category?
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
            if product?.text?.lowercased() == "grok-bot"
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
                ("billingItemId", billingItemId),
                ("product", product?.text), ("clientType", clientType), ("deviceId", deviceId),
                ("clientId", clientId), ("requestId", requestId), ("machineId", machineId),
                ("displayExtras.model", displayExtras?.model), ("pricing.contracted", pricing?.contracted)
            ]
            var result = labels.compactMap { label, value in value?.isEmpty == false ? label : nil }
            if eventTime != nil { result.append("eventTime") }
            if totalTokens != nil { result.append("totalTokens") }
            for (wire, alias, field) in Self.meters where usage?[wire] != nil || usage?[alias] != nil {
                result.append(field)
            }
            return result
        }

        var tokenTotalsMatch: Bool? {
            guard let total = totalTokens?.value else { return nil }
            let parts = Self.meters.compactMap { wire, alias, _ in (usage?[wire] ?? usage?[alias])?.value }
            guard parts.count == Self.meters.count else { return nil }
            var sum: UInt64 = 0
            for value in parts {
                let addition = sum.addingReportingOverflow(value)
                guard !addition.overflow else { return false }
                sum = addition.partialValue
            }
            return sum == total
        }

        // These output names are fixed, even if the server adds meters.
        static let meterKeys = Set(meters.flatMap { wire, alias, _ in [wire, alias] })

        private static let meters = [
            ("prompt-text-tokens", "Prompt text tokens", "usage.inputTokens"),
            ("cached-prompt-text-tokens", "Cached prompt text tokens", "usage.cacheReadTokens"),
            ("cache-write-text-tokens", "Cache write text tokens", "usage.cacheWriteTokens"),
            ("completion-text-tokens", "Completion text tokens", "usage.outputTokens")
        ]
    }

    enum Category: Decodable {
        case string(String)
        case boolean(Bool)
        case invalid

        var text: String? {
            if case .string(let value) = self { return value }
            return nil
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) { self = .string(text) }
            else if let value = try? container.decode(Bool.self) { self = .boolean(value) }
            else { self = .invalid }
        }
    }

    enum EventTime: Decodable {
        case text(String)
        case epoch(Double)
        case unrecognized

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) { self = .text(text) }
            else if let value = try? container.decode(Double.self) { self = .epoch(value) }
            else { self = .unrecognized }
        }
    }

    struct Meter: Decodable {
        let value: UInt64

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(UInt64.self) {
                value = number
            } else if let text = try? container.decode(String.self), let number = UInt64(text) {
                value = number
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid Cursor billing meter")
            }
        }
    }

    let data: [Item]
    let pagination: Pagination?
}
