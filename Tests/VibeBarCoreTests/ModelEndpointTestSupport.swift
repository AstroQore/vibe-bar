import Foundation
@testable import VibeBarCore

// Test doubles for the model layer. Nothing here reaches the network, the
// Keychain or the real home directory.

/// A synthetic key that is obviously not real. Tests assert it never appears
/// in a log line, an error, a state file or encoded settings.
let syntheticModelKey = "sk-test-SYNTHETIC-0000-not-a-real-key"

/// Scripted transport: records every request and answers from a handler.
final class FakeModelTransport: ModelHTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (ModelHTTPRequest) async throws -> ModelHTTPResponse

    private let lock = NSLock()
    private var _requests: [ModelHTTPRequest] = []
    private var _timeouts: [TimeInterval] = []
    private var _maxBytes: [Int] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    convenience init(status: Int = 200, json: String, headers: [String: String] = [:]) {
        let body = Data(json.utf8)
        self.init { _ in ModelHTTPResponse(status: status, headers: headers, body: body) }
    }

    var requests: [ModelHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var timeouts: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return _timeouts
    }

    func send(_ request: ModelHTTPRequest, timeout: TimeInterval, maxResponseBytes: Int) async throws -> ModelHTTPResponse {
        lock.withLock {
            _requests.append(request)
            _timeouts.append(timeout)
            _maxBytes.append(maxResponseBytes)
        }
        return try await handler(request)
    }
}

/// In-memory key store.
final class FakeModelKeyStore: ModelAPIKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [ModelCredentialOwner: String] = [:]
    var unavailable = false

    init(_ keys: [ModelCredentialOwner: String] = [:]) {
        self.keys = keys
    }

    func probe(_ owner: ModelCredentialOwner) -> ModelCredentialProbe {
        lock.lock()
        defer { lock.unlock() }
        if unavailable { return .unavailable }
        return keys[owner].map(ModelCredentialProbe.key) ?? .missing
    }

    func write(_ key: String, for owner: ModelCredentialOwner) throws {
        lock.lock()
        keys[owner] = key
        lock.unlock()
    }

    func delete(_ owner: ModelCredentialOwner) throws {
        lock.lock()
        keys[owner] = nil
        lock.unlock()
    }
}

/// Collects the gateway's log lines.
final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _lines
    }

    func append(_ line: String) {
        lock.lock()
        _lines.append(line)
        lock.unlock()
    }
}

/// A mutable clock for budget-rollover tests.
final class ModelTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

/// A temporary directory standing in for the home directory.
func makeTemporaryModelHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("VibeBarModelTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

enum ModelFixtures {
    static func json(_ body: Data?) -> JSONValue? {
        guard let body else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: body)
    }

    static let openAIChatOK = """
    {"id":"chatcmpl-test","object":"chat.completion","model":"test-model-1",
     "choices":[{"index":0,"message":{"role":"assistant","content":"Hello from OpenAI"},"finish_reason":"stop"}],
     "usage":{"prompt_tokens":12,"completion_tokens":5,"total_tokens":17}}
    """

    static let anthropicOK = """
    {"id":"msg_test","type":"message","role":"assistant","model":"test-claude",
     "content":[{"type":"thinking","thinking":"","signature":"sig"},{"type":"text","text":"Hello "},{"type":"text","text":"from Claude"}],
     "stop_reason":"end_turn","usage":{"input_tokens":20,"output_tokens":7,"cache_read_input_tokens":3}}
    """

    static let geminiOK = """
    {"candidates":[{"content":{"role":"model","parts":[{"text":"thinking","thought":true},{"text":"Hello from Gemini"}]},"finishReason":"STOP"}],
     "usageMetadata":{"promptTokenCount":9,"candidatesTokenCount":4,"totalTokenCount":15},"modelVersion":"test-gemini"}
    """
}
