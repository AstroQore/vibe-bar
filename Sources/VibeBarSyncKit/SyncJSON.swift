import Foundation

public struct SyncProtocolError: Error, Equatable, Sendable {
    public let code: String

    public init(_ code: String) { self.code = code }
}

public func syncRequire(_ condition: @autoclosure () throws -> Bool, _ code: String) throws {
    guard try condition() else { throw SyncProtocolError(code) }
}

/// Swift String equality folds canonical equivalents. Wire keys and string
/// values retain their exact UTF-8 spelling.
public struct SyncJSONKey: Hashable, Sendable, ExpressibleByStringLiteral {
    public let bytes: Data

    public init(_ value: String) { bytes = Data(value.utf8) }
    public init(stringLiteral value: String) { self.init(value) }
    public var text: String { String(decoding: bytes, as: UTF8.self) }
}

public indirect enum SyncJSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case string(String)
    case array([Self])
    case object([SyncJSONKey: Self])

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case let (.bool(a), .bool(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.string(a), .string(b)): return a.utf8.elementsEqual(b.utf8)
        case let (.array(a), .array(b)): return a == b
        case let (.object(a), .object(b)): return a == b
        default: return false
        }
    }

    public subscript(_ key: String) -> Self? { dictionary?[SyncJSONKey(key)] }
    public var text: String? { if case let .string(v) = self { return v }; return nil }
    public var number: Int64? { if case let .int(v) = self { return v }; return nil }
    public var boolean: Bool? { if case let .bool(v) = self { return v }; return nil }
    public var items: [Self]? { if case let .array(v) = self { return v }; return nil }
    public var dictionary: [SyncJSONKey: Self]? { if case let .object(v) = self { return v }; return nil }

    public func shape(_ required: [SyncJSONKey], optional: [SyncJSONKey] = [], open: Bool = false) throws {
        guard let dictionary else { throw SyncProtocolError("object_required") }
        if !open {
            let allowed = Set(required + optional)
            try syncRequire(dictionary.keys.allSatisfy(allowed.contains), "unknown_field")
        }
        try syncRequire(required.allSatisfy { dictionary[$0] != nil }, "missing_field")
    }

    public func integer(_ min: Int64 = 0, _ max: Int64 = Self.limit) throws -> Int64 {
        guard let number, number >= min, number <= max else { throw SyncProtocolError("integer_range") }
        return number
    }

    public func nonempty() throws -> String {
        guard let text, !text.isEmpty else { throw SyncProtocolError("invalid_text") }
        return text
    }

    public func list(_ reason: String) throws -> [Self] {
        guard let items else { throw SyncProtocolError(reason) }
        return items
    }

    public func map(_ reason: String = "object_required") throws -> [SyncJSONKey: Self] {
        guard let dictionary else { throw SyncProtocolError(reason) }
        return dictionary
    }

    public func without(_ keys: [SyncJSONKey]) -> Self {
        .object((dictionary ?? [:]).filter { !keys.contains($0.key) })
    }

    public func setting(_ key: SyncJSONKey, _ value: Self?) -> Self {
        var fields = dictionary ?? [:]
        fields[key] = value
        return .object(fields)
    }

    public func merging(_ other: Self) -> Self {
        .object((dictionary ?? [:]).merging(other.dictionary ?? [:]) { _, new in new })
    }

    public static let limit: Int64 = (1 << 53) - 1

    public func encoded() throws -> Data {
        var output = Data()
        try append(to: &output, depth: 0)
        return output
    }

    private func append(to output: inout Data, depth: Int) throws {
        try syncRequire(depth <= 512, "invalid_json")
        switch self {
        case .null: output.append(contentsOf: "null".utf8)
        case let .bool(value): output.append(contentsOf: (value ? "true" : "false").utf8)
        case .int: output.append(contentsOf: String(try integer(-Self.limit)).utf8)
        case let .string(value): Self.quote(value.utf8, to: &output)
        case let .array(values):
            output.append(91)
            for (index, value) in values.enumerated() {
                if index > 0 { output.append(44) }
                try value.append(to: &output, depth: depth + 1)
            }
            output.append(93)
        case let .object(values):
            output.append(123)
            for (index, entry) in values.sorted(by: { $0.key.bytes.lexicographicallyPrecedes($1.key.bytes) }).enumerated() {
                if index > 0 { output.append(44) }
                Self.quote(entry.key.bytes, to: &output)
                output.append(58)
                try entry.value.append(to: &output, depth: depth + 1)
            }
            output.append(125)
        }
    }

    private static func quote(_ bytes: some Sequence<UInt8>, to output: inout Data) {
        let hex = Array("0123456789abcdef".utf8)
        output.append(34)
        for byte in bytes {
            switch byte {
            case 34, 92: output.append(contentsOf: [92, byte])
            case 0..<32: output.append(contentsOf: [92, 117, 48, 48, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
            default: output.append(byte)
            }
        }
        output.append(34)
    }

    public static func parse(_ data: Data) throws -> Self {
        let result = try decode(data)
        try syncRequire(try result.encoded() == data, "noncanonical_json")
        return result
    }

    /// Used for fixture wrappers only. Wire objects always go through parse.
    public static func decode(_ data: Data) throws -> Self {
        let utf8 = data.starts(with: [239, 187, 191]) ? Data(data.dropFirst(3)) : data
        guard String(data: utf8, encoding: .utf8) != nil else { throw SyncProtocolError("invalid_unicode") }
        var parser = Parser(bytes: Array(utf8))
        let result = try parser.value(depth: 0)
        parser.space()
        try syncRequire(parser.index == parser.bytes.count, "invalid_json")
        return result
    }

    private struct Parser {
        public let bytes: [UInt8]
        public var index = 0
        public var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        public mutating func take(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            index += 1
            return true
        }

        public mutating func space() {
            while let next, [9, 10, 13, 32].contains(next) { index += 1 }
        }

        public mutating func expect(_ byte: UInt8) throws {
            guard take(byte) else { throw SyncProtocolError("invalid_json") }
        }

        public mutating func literal(_ text: String, _ value: SyncJSON) throws -> SyncJSON {
            for byte in text.utf8 { try expect(byte) }
            return value
        }

        public mutating func value(depth: Int) throws -> SyncJSON {
            try syncRequire(depth <= 512, "invalid_json")
            space()
            switch next {
            case 34: return .string(try string())
            case let byte? where byte == 45 || (48...57).contains(byte): return try integer()
            case 110: return try literal("null", .null)
            case 116: return try literal("true", .bool(true))
            case 102: return try literal("false", .bool(false))
            case 78, 73: throw SyncProtocolError("invalid_json_type")
            case 91:
                index += 1
                space()
                var result: [SyncJSON] = []
                if take(93) { return .array(result) }
                repeat {
                    result.append(try value(depth: depth + 1))
                    space()
                } while take(44)
                try expect(93)
                return .array(result)
            case 123:
                index += 1
                space()
                var result: [SyncJSONKey: SyncJSON] = [:]
                if take(125) { return .object(result) }
                repeat {
                    space()
                    let key = SyncJSONKey(try string())
                    space()
                    try expect(58)
                    let item = try value(depth: depth + 1)
                    try syncRequire(result[key] == nil, "duplicate_key")
                    result[key] = item
                    space()
                } while take(44)
                try expect(125)
                return .object(result)
            default: throw SyncProtocolError("invalid_json")
            }
        }

        public mutating func integer() throws -> SyncJSON {
            let start = index
            if take(45), next == 73 { throw SyncProtocolError("invalid_json_type") }
            if !take(48) {
                guard let next, (49...57).contains(next) else { throw SyncProtocolError("invalid_json") }
                while let next = self.next, (48...57).contains(next) { index += 1 }
            }
            if let next, [46, 69, 101].contains(next) { throw SyncProtocolError("invalid_json_type") }
            guard let value = Int64(String(decoding: bytes[start..<index], as: UTF8.self)),
                  (-SyncJSON.limit...SyncJSON.limit).contains(value)
            else { throw SyncProtocolError("integer_range") }
            return .int(value)
        }

        public mutating func string() throws -> String {
            try expect(34)
            var result: [UInt8] = []
            while let byte = next {
                index += 1
                if byte == 34 { return String(decoding: result, as: UTF8.self) }
                try syncRequire(byte >= 32, "invalid_json")
                if byte != 92 {
                    result.append(byte)
                    continue
                }
                guard let escape = next else { throw SyncProtocolError("invalid_json") }
                index += 1
                switch escape {
                case 34, 47, 92: result.append(escape)
                case 98: result.append(8)
                case 102: result.append(12)
                case 110: result.append(10)
                case 114: result.append(13)
                case 116: result.append(9)
                case 117:
                    var code = try hexScalar()
                    if (0xD800...0xDBFF).contains(code) {
                        guard take(92), take(117) else { throw SyncProtocolError("invalid_unicode") }
                        let low = try hexScalar()
                        try syncRequire((0xDC00...0xDFFF).contains(low), "invalid_unicode")
                        code = 0x10000 + (code - 0xD800) * 1024 + low - 0xDC00
                    }
                    guard let scalar = Unicode.Scalar(code) else { throw SyncProtocolError("invalid_unicode") }
                    result.append(contentsOf: String(scalar).utf8)
                default: throw SyncProtocolError("invalid_json")
                }
            }
            throw SyncProtocolError("invalid_json")
        }

        public mutating func hexScalar() throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0..<4 {
                guard let byte = next else { throw SyncProtocolError("invalid_json") }
                index += 1
                let nibble: UInt8
                switch byte {
                case 48...57: nibble = byte - 48
                case 65...70: nibble = byte - 55
                case 97...102: nibble = byte - 87
                default: throw SyncProtocolError("invalid_json")
                }
                value = value * 16 + UInt32(nibble)
            }
            return value
        }
    }
}
