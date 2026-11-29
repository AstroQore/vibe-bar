import Foundation

// Shared plumbing for the wire clients: JSON building and reading, and the
// one mapping from a non-2xx response to `ModelCallError`.

extension JSONValue {
    subscript(key: String) -> JSONValue? {
        if case let .object(object) = self { return object[key] }
        return nil
    }

    subscript(index: Int) -> JSONValue? {
        if case let .array(array) = self, array.indices.contains(index) { return array[index] }
        return nil
    }

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        if case let .number(value) = self { return value }
        return nil
    }

    var intValue: Int? {
        guard case let .number(value) = self, value.isFinite, value.rounded() == value,
              abs(value) < Double(Int.max) else { return nil }
        return Int(value)
    }

    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }
}

enum ModelWireJSON {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static func encode(_ value: JSONValue) throws -> Data {
        do {
            return try encoder.encode(value)
        } catch {
            throw ModelCallError.invalidRequest("body could not be encoded")
        }
    }

    /// Compact text of a JSON value, for prompts and text-only inputs.
    static func text(_ value: JSONValue) -> String {
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    static func decode(_ data: Data) throws -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw ModelCallError.invalidResponse
        }
    }

    static func usage(input: JSONValue?, output: JSONValue?, total: JSONValue? = nil) -> ModelTokenUsage? {
        let usage = ModelTokenUsage(inputTokens: input?.intValue, outputTokens: output?.intValue, reportedTotal: total?.intValue)
        if usage.inputTokens == nil, usage.outputTokens == nil, usage.reportedTotal == nil { return nil }
        return usage
    }

    static let jsonHeaders: [String: String] = [
        "Content-Type": "application/json",
        "Accept": "application/json",
    ]
}

/// Maps a non-2xx response to a category. The body is read only to tell
/// categories apart; nothing from it is kept, returned or logged.
enum ModelHTTPErrorMapper {
    static func error(for response: ModelHTTPResponse) -> ModelCallError {
        let status = response.status
        let body = (try? JSONDecoder().decode(JSONValue.self, from: response.body)) ?? .null
        let error = body["error"] ?? body
        let codes = [
            error["code"]?.stringValue,
            error["type"]?.stringValue,
            error["status"]?.stringValue,
            body["detail"]?.stringValue,
        ].compactMap { $0?.lowercased() }
        let message = (error["message"]?.stringValue ?? body["detail"]?.stringValue ?? "").lowercased()
        let reasons = (error["details"]?.arrayValue ?? []).compactMap { $0["reason"]?.stringValue?.lowercased() }
        let haystack = ([message] + codes + reasons).joined(separator: " ")

        if status == 401 || status == 403 { return .authentication }
        if haystack.contains("api_key_invalid") || haystack.contains("invalid_api_key")
            || haystack.contains("api key not valid") || haystack.contains("authentication_error") {
            return .authentication
        }
        if status == 429 || status == 529 || haystack.contains("overloaded_error") {
            return .rateLimited(retryAfter: retryAfter(response.headers))
        }
        if Self.blockCodes.contains(where: { codes.contains($0) }) {
            return .refused
        }
        if status == 413 || Self.contextMarkers.contains(where: { haystack.contains($0) }) {
            return .contextLengthExceeded
        }
        if status == 404 || haystack.contains("model_not_found") || haystack.contains("not_found_error") {
            return .modelNotFound
        }
        if (500...599).contains(status) { return .server(status: status) }
        return .http(status: status)
    }

    /// Phrases the four vendors use for "the input is too long".
    static let contextMarkers = [
        "context_length_exceeded",
        "max_tokens_exceeded",
        "prompt is too long",
        "maximum context length",
        "context window",
        "input token count",
        "too many tokens",
    ]

    /// Gemini Decisions' safety-block error codes.
    static let blockCodes = ["safety", "prohibited_content", "blocklist", "image_safety", "content_blocked"]

    /// `retry-after` in seconds or as an HTTP date; `retry-after-ms` first
    /// when present.
    static func retryAfter(_ headers: [String: String], now: Date = Date()) -> TimeInterval? {
        if let raw = headers["retry-after-ms"], let ms = Double(raw.trimmingCharacters(in: .whitespaces)), ms >= 0 {
            return ms / 1000
        }
        guard let raw = headers["retry-after"]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if let seconds = Double(raw), seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) { return max(0, date.timeIntervalSince(now)) }
        return nil
    }
}
