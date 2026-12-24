import CoreFoundation
import Foundation

public struct CursorResponseShape: Codable, Equatable, Sendable {
    public enum JSONType: String, Codable, Sendable {
        case object, array, string, number, boolean, null, missing
    }

    public struct Key: Codable, Equatable, Sendable {
        public let name: String
        public let type: JSONType
        public var objectKeys: Keys? = nil
        public var arrayLength: Int? = nil
        public var firstElementType: JSONType? = nil
        public var firstElementKeys: Keys? = nil
    }

    public struct Keys: Codable, Equatable, Sendable {
        public let keys: [Key]
        public let redactedKeyCount: Int

        private enum CodingKeys: String, CodingKey {
            case keys
            case redactedKeyCount = "<redacted-key>"
        }
    }

    public struct TopLevelKey: Codable, Equatable, Sendable {
        public let name: String
        public let type: JSONType
        public let arrayLength: Int?
        public let firstElementType: JSONType?
        public let firstElementKeys: Keys?
        public let objectKeys: Keys?
    }

    public enum FirstByteCategory: String, Codable, Sendable {
        case html, unknown
    }

    public let contentType: String?
    public let responseBytes: Int
    public let declaredBytes: Int64?
    public let bodyComplete: Bool
    public let isJSON: Bool?
    public let topLevelType: JSONType?
    public let topLevelKeys: [TopLevelKey]?
    public let topLevelRedactedKeyCount: Int?
    public let firstByteCategory: FirstByteCategory?

    private enum CodingKeys: String, CodingKey {
        case contentType, responseBytes, declaredBytes, bodyComplete, isJSON
        case topLevelType, topLevelKeys, firstByteCategory
        case topLevelRedactedKeyCount = "<redacted-key>"
    }
}

public struct CursorDecodeFailure: Codable, Equatable, Sendable {
    public enum Layer: String, Codable, Sendable {
        case invalidJSON, topLevel, eventElement
    }

    public let layer: Layer
    public let field: String?
    public let expected: [CursorResponseShape.JSONType]?
    public let actual: CursorResponseShape.JSONType?
}

/// Bounded response data used only during a probe. Only the projected shape
/// and the typed decoder failure are eligible for the diagnostic response.
struct CursorDiagnosticBody {
    private typealias JSONType = CursorResponseShape.JSONType

    let http: HTTPURLResponse
    let data: Data
    let complete: Bool
    var observedBytes: Int? = nil

    var isOmittedLegacyPage: Bool {
        guard complete, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return false
        }
        return object.isEmpty
    }

    func diagnostic(
        _ state: CursorAccountEventsDiagnostic.State,
        coverage: [CursorAccountEventsDiagnostic.SourceCoverage]? = nil,
        decodingError: (any Error)? = nil,
        billingItems: Bool = false
    ) -> CursorAccountEventsDiagnostic {
        let root = complete ? try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) : nil
        let object = root as? [String: Any]
        let top = object.map { object in
            let keys = Self.keyList(object, schema: billingItems ? .billingPage : .legacyPage)
            return (keys.keys.map {
                CursorResponseShape.TopLevelKey(
                    name: $0.name, type: $0.type, arrayLength: $0.arrayLength,
                    firstElementType: $0.firstElementType, firstElementKeys: $0.firstElementKeys,
                    objectKeys: $0.objectKeys
                )
            }, keys.redactedKeyCount)
        }
        let shape = CursorResponseShape(
            contentType: Self.mediaType(http.mimeType),
            responseBytes: observedBytes ?? data.count,
            declaredBytes: http.expectedContentLength >= 0 ? http.expectedContentLength : nil,
            bodyComplete: complete,
            isJSON: complete ? root != nil : nil,
            topLevelType: root.map { Self.jsonType($0) },
            topLevelKeys: top?.0,
            topLevelRedactedKeyCount: top?.1,
            firstByteCategory: root == nil ? data.first.map { $0 == 60 ? .html : .unknown } : nil
        )
        return .init(
            state, httpStatus: http.statusCode, coverage: coverage, responseShape: shape,
            decodeFailure: decodingError.map { Self.failure($0, root: root, billingItems: billingItems) }
        )
    }

    private static func mediaType(_ value: String?) -> String? {
        guard let media = value?.lowercased() else { return nil }
        // Header parameters and arbitrary MIME tokens can carry user data.
        switch media {
        case "application/json", "application/problem+json", "text/json",
             "text/html", "text/plain", "application/octet-stream",
             "application/xml", "text/xml", "application/xhtml+xml":
            return media
        default: return "<redacted-content-type>"
        }
    }

    private enum Schema: CaseIterable {
        case legacyPage, legacyEvent, tokenUsage
        case billingPage, billingItem, pagination, displayExtras, pricing, principal, meters

        var names: Set<String> {
            switch self {
            case .legacyPage: ["totalUsageEventsCount", "usageEventsDisplay"]
            case .legacyEvent:
                ["timestamp", "model", "tokenUsage", "kind", "isHeadless", "clientType",
                 "id", "eventId", "usageEventId", "requestId", "deviceId", "machineId", "clientId"]
            case .tokenUsage: ["inputTokens", "outputTokens", "cacheWriteTokens", "cacheReadTokens", "totalCents"]
            case .billingPage: ["data", "pagination"]
            case .billingItem:
                ["billingItemId", "eventTime", "product", "usageType", "chargeCategory", "principal",
                 "hasTokenMeters", "clientType", "deviceId", "clientId", "requestId", "machineId",
                 "displayExtras", "pricing", "totalTokens", "usage"]
            case .pagination: ["hasMore", "nextCursor"]
            case .displayExtras: ["model"]
            case .pricing: ["contracted", "currency"]
            case .principal: ["type"]
            case .meters: CursorBillingItemsPage.Item.meterKeys
            }
        }

        func child(for name: String) -> Schema? {
            switch (self, name) {
            case (.legacyPage, "usageEventsDisplay"): .legacyEvent
            case (.legacyEvent, "tokenUsage"): .tokenUsage
            case (.billingPage, "data"): .billingItem
            case (.billingPage, "pagination"): .pagination
            case (.billingItem, "displayExtras"): .displayExtras
            case (.billingItem, "pricing"): .pricing
            case (.billingItem, "principal"): .principal
            case (.billingItem, "usage"): .meters
            default: nil
            }
        }

        static let knownNames = allCases.reduce(into: Set<String>()) { $0.formUnion($1.names) }
    }

    private static func keyList(_ object: [String: Any], schema: Schema) -> CursorResponseShape.Keys {
        let names = schema.names.filter { object[$0] != nil }.sorted()
        return .init(keys: names.map { name in
            let value = object[name]
            var key = CursorResponseShape.Key(name: name, type: jsonType(value))
            let child = schema.child(for: name)
            if let child, let object = value as? [String: Any] {
                key.objectKeys = keyList(object, schema: child)
            }
            if let array = value as? [Any] {
                key.arrayLength = array.count
                key.firstElementType = array.first.map { jsonType($0) }
                if let child, let first = array.first as? [String: Any] {
                    key.firstElementKeys = keyList(first, schema: child)
                }
            }
            return key
        }, redactedKeyCount: object.count - names.count)
    }

    private static func jsonType(_ value: Any?) -> JSONType {
        guard let value else { return .missing }
        if value is NSNull { return .null }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? .boolean : .number
        }
        if value is String { return .string }
        if value is [Any] { return .array }
        return .object
    }

    private static func failure(_ error: any Error, root: Any?, billingItems: Bool) -> CursorDecodeFailure {
        guard let root else { return .init(layer: .invalidJSON, field: nil, expected: nil, actual: nil) }
        let path: [any CodingKey]
        switch error {
        case DecodingError.keyNotFound(let key, let context): path = context.codingPath + [key]
        case DecodingError.typeMismatch(_, let context),
             DecodingError.valueNotFound(_, let context),
             DecodingError.dataCorrupted(let context): path = context.codingPath
        default: path = []
        }
        let eventKey = billingItems ? "data" : "usageEventsDisplay"
        let isEvent = path.first?.stringValue == eventKey && path.dropFirst().first?.intValue != nil
        let isMeter = billingItems && path.dropLast().last?.stringValue == "usage"
        let field: String? = path.last.flatMap { key in
            guard key.intValue == nil else { return nil }
            if isMeter { return "<redacted-key>" }
            return Schema.knownNames.first { $0 == key.stringValue } ?? "<redacted-key>"
        }
        let value: Any? = path.reduce(Optional(root)) { value, key in
            if let index = key.intValue, let array = value as? [Any], array.indices.contains(index) {
                return array[index]
            }
            return (value as? [String: Any])?[key.stringValue]
        }
        let expected: [JSONType]?
        switch field {
        case nil, "tokenUsage", "usage", "pricing", "pagination", "displayExtras", "principal": expected = [.object]
        case "usageEventsDisplay", "data": expected = [.array]
        case "model", "kind", "clientType", "nextCursor", "billingItemId", "product",
             "usageType", "chargeCategory", "type", "currency",
             "deviceId", "clientId", "requestId", "machineId", "contracted": expected = [.string]
        case "isHeadless", "hasMore", "hasTokenMeters": expected = [.boolean]
        case "totalTokens", "eventTime": expected = [.number, .string]
        case "totalUsageEventsCount", "timestamp", "inputTokens", "outputTokens", "cacheWriteTokens",
             "cacheReadTokens", "totalCents": expected = [.number, .string]
        default: expected = billingItems && path.dropLast().last?.stringValue == "usage" ? [.number, .string] : nil
        }
        return .init(layer: isEvent ? .eventElement : .topLevel, field: field, expected: expected, actual: jsonType(value))
    }
}
