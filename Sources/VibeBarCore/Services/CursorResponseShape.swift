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
        return object.isEmpty || (object.count == 1 && object["totalUsageEventsCount"] != nil)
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
            let keys = Self.visibleKeys(object)
            let fields = keys.names.map { name in
                let value = object[name]
                let array = value as? [Any]
                return CursorResponseShape.TopLevelKey(
                    name: name, type: Self.jsonType(value),
                    arrayLength: array?.count,
                    firstElementType: array.flatMap { $0.first }.map { Self.jsonType($0) },
                    firstElementKeys: (array?.first as? [String: Any]).map {
                        Self.keyList($0, expandChildren: billingItems)
                    },
                    objectKeys: (value as? [String: Any]).map { Self.keyList($0) }
                )
            }
            return (fields, keys.redacted)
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

    private static func isSafeKey(_ name: String, allowMeterPunctuation: Bool = false) -> Bool {
        func initial(_ byte: UInt8) -> Bool {
            (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
        }
        let bytes = name.utf8
        guard let first = bytes.first, bytes.count <= 64, initial(first) else { return false }
        return bytes.dropFirst().allSatisfy {
            initial($0) || (48...57).contains($0) || (allowMeterPunctuation && ($0 == 45 || $0 == 46))
        }
    }

    private static func visibleKeys(
        _ object: [String: Any], allowMeterPunctuation: Bool = false
    ) -> (names: [String], redacted: Int) {
        let allowed = object.keys.filter { isSafeKey($0, allowMeterPunctuation: allowMeterPunctuation) }
        return (Array(allowed.sorted().prefix(40)), object.count - allowed.count)
    }

    private static func keyList(
        _ object: [String: Any], expandChildren: Bool = false, allowMeterPunctuation: Bool = false
    ) -> CursorResponseShape.Keys {
        let keys = visibleKeys(object, allowMeterPunctuation: allowMeterPunctuation)
        return .init(keys: keys.names.map { name in
            let value = object[name]
            var key = CursorResponseShape.Key(name: name, type: jsonType(value))
            if expandChildren {
                key.objectKeys = (value as? [String: Any]).map {
                    keyList($0, allowMeterPunctuation: name == "usage")
                }
                if let array = value as? [Any] {
                    key.arrayLength = array.count
                    key.firstElementType = array.first.map { jsonType($0) }
                    key.firstElementKeys = (array.first as? [String: Any]).map { keyList($0) }
                }
            }
            return key
        }, redactedKeyCount: keys.redacted)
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
        let field = path.last.flatMap { key in
            key.intValue == nil ? (isSafeKey(key.stringValue) && !isMeter ? key.stringValue : "<redacted-key>") : nil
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
