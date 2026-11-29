import Foundation
import XCTest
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

/// Holds requests open until the test lets them go.
final class ModelTestLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if released { return true }
                waiting.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            released = true
            defer { waiting.removeAll() }
            return waiting
        }
        pending.forEach { $0.resume() }
    }
}

/// A gateway environment a test can change while calls are running.
final class ModelTestEnvBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _env: ModelGatewayEnvironment
    init(_ env: ModelGatewayEnvironment) { _env = env }
    var env: ModelGatewayEnvironment {
        get { lock.withLock { _env } }
        set { lock.withLock { _env = newValue } }
    }
}

final class ModelTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    /// 1, 2, 3, …
    func next() -> Int { lock.withLock { value += 1; return value } }
}

func modelChatResponse(content: String, totalTokens: Int = 10) -> ModelHTTPResponse {
    let escaped = String(data: try! JSONEncoder().encode(content), encoding: .utf8)!
    return ModelHTTPResponse(status: 200, body: Data("""
    {"choices":[{"message":{"content":\(escaped)},"finish_reason":"stop"}],
     "usage":{"prompt_tokens":\(max(0, totalTokens - 1)),"completion_tokens":1,"total_tokens":\(totalTokens)}}
    """.utf8))
}

/// Polls `condition` for up to ~2.5 s.
func modelWaitUntil(
    _ condition: @escaping () async -> Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    for _ in 0..<500 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("condition never became true", file: file, line: line)
}
