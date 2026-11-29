import XCTest
@testable import VibeBarCore

/// Request construction, response parsing and error mapping for the three
/// generative wire protocols. Every exchange is served by `FakeModelTransport`.
final class ModelGenerativeClientTests: XCTestCase {
    private func client(
        _ wire: ModelWireProtocol,
        base: String? = nil,
        model: String = "test-model-1",
        key: String = syntheticModelKey,
        transport: ModelHTTPTransport
    ) throws -> HTTPGenerativeModelClient {
        try HTTPGenerativeModelClient(
            wireProtocol: wire,
            baseURL: base ?? wire.defaultBaseURL,
            modelID: model,
            apiKey: key,
            transport: transport,
            timeout: 12
        )
    }

    // MARK: - OpenAI-compatible

    func testOpenAIRequestShapeAndParse() async throws {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        let result = try await client(.openAIChat, transport: transport)
            .generate(system: "Be brief.", user: "Say hello.", maxOutputTokens: 64, temperature: 0.2)

        XCTAssertEqual(result.text, "Hello from OpenAI")
        XCTAssertEqual(result.usage?.inputTokens, 12)
        XCTAssertEqual(result.usage?.outputTokens, 5)
        XCTAssertEqual(result.usage?.total, 17)
        XCTAssertEqual(result.model, "test-model-1")
        XCTAssertFalse(result.truncated)

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers["Authorization"], "Bearer \(syntheticModelKey)")
        XCTAssertEqual(request.headers["Content-Type"], "application/json")
        XCTAssertEqual(transport.timeouts, [12])
        let body = try XCTUnwrap(ModelFixtures.json(request.body))
        XCTAssertEqual(body["model"], .string("test-model-1"))
        // api.openai.com gets the current parameter name.
        XCTAssertEqual(body["max_completion_tokens"], .number(64))
        XCTAssertNil(body["max_tokens"])
        XCTAssertEqual(body["temperature"], .number(0.2))
        XCTAssertEqual(body["messages"]?[0]?["role"], .string("system"))
        XCTAssertEqual(body["messages"]?[0]?["content"], .string("Be brief."))
        XCTAssertEqual(body["messages"]?[1]?["role"], .string("user"))
        XCTAssertEqual(body["messages"]?[1]?["content"], .string("Say hello."))
    }

    func testOpenAICompatibleServerGetsMaxTokensAndNoTemperatureWhenNil() async throws {
        let transport = FakeModelTransport(json: ModelFixtures.openAIChatOK)
        _ = try await client(.openAIChat, base: "http://127.0.0.1:11434/v1/", key: "", transport: transport)
            .generate(system: nil, user: "Hi", maxOutputTokens: 10)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
        XCTAssertNil(request.headers["Authorization"], "a keyless local endpoint sends no auth header")
        let body = try XCTUnwrap(ModelFixtures.json(request.body))
        XCTAssertEqual(body["max_tokens"], .number(10))
        XCTAssertNil(body["max_completion_tokens"])
        XCTAssertNil(body["temperature"])
        XCTAssertEqual(body["messages"]?.arrayValue?.count, 1, "no empty system message")
    }

    func testOpenAILengthAndRefusal() throws {
        let truncated = try HTTPGenerativeModelClient.parse(wireProtocol: .openAIChat, body: Data("""
        {"choices":[{"message":{"content":"partial"},"finish_reason":"length"}]}
        """.utf8))
        XCTAssertTrue(truncated.truncated)
        XCTAssertEqual(truncated.text, "partial")
        XCTAssertThrowsError(try HTTPGenerativeModelClient.parse(wireProtocol: .openAIChat, body: Data("""
        {"choices":[{"message":{"content":null,"refusal":"no"},"finish_reason":"stop"}]}
        """.utf8))) { XCTAssertEqual($0 as? ModelCallError, .refused) }
        XCTAssertThrowsError(try HTTPGenerativeModelClient.parse(wireProtocol: .openAIChat, body: Data("{}".utf8))) {
            XCTAssertEqual($0 as? ModelCallError, .invalidResponse)
        }
    }

    // MARK: - Anthropic-compatible

    func testAnthropicRequestShapeAndParse() async throws {
        let transport = FakeModelTransport(json: ModelFixtures.anthropicOK)
        let result = try await client(.anthropicMessages, transport: transport)
            .generate(system: "Be brief.", user: "Say hello.", maxOutputTokens: 256, temperature: 0.7)

        XCTAssertEqual(result.text, "Hello from Claude", "thinking blocks are skipped, text blocks joined")
        XCTAssertEqual(result.usage?.inputTokens, 23, "cache reads are counted as input")
        XCTAssertEqual(result.usage?.outputTokens, 7)
        XCTAssertEqual(result.model, "test-claude")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.headers["x-api-key"], syntheticModelKey)
        XCTAssertEqual(request.headers["anthropic-version"], HTTPGenerativeModelClient.anthropicVersion)
        XCTAssertNil(request.headers["Authorization"])
        let body = try XCTUnwrap(ModelFixtures.json(request.body))
        XCTAssertEqual(body["model"], .string("test-model-1"))
        XCTAssertEqual(body["max_tokens"], .number(256))
        XCTAssertEqual(body["system"], .string("Be brief."))
        XCTAssertEqual(body["messages"]?[0]?["role"], .string("user"))
        XCTAssertEqual(body["messages"]?[0]?["content"], .string("Say hello."))
        // The current API version rejects sampling parameters on every model.
        XCTAssertNil(body["temperature"])
    }

    func testAnthropicStopReasons() throws {
        XCTAssertThrowsError(try HTTPGenerativeModelClient.parse(wireProtocol: .anthropicMessages, body: Data("""
        {"content":[],"stop_reason":"refusal"}
        """.utf8))) { XCTAssertEqual($0 as? ModelCallError, .refused) }
        let truncated = try HTTPGenerativeModelClient.parse(wireProtocol: .anthropicMessages, body: Data("""
        {"content":[{"type":"text","text":"cut"}],"stop_reason":"max_tokens"}
        """.utf8))
        XCTAssertTrue(truncated.truncated)
    }

    // MARK: - Gemini

    func testGeminiRequestShapeAndParse() async throws {
        let transport = FakeModelTransport(json: ModelFixtures.geminiOK)
        let result = try await client(.geminiGenerateContent, model: "models/test-gemini", transport: transport)
            .generate(system: "Be brief.", user: "Say hello.", maxOutputTokens: 100, temperature: 0)

        XCTAssertEqual(result.text, "Hello from Gemini", "thought parts are skipped")
        XCTAssertEqual(result.usage?.total, 15)
        XCTAssertEqual(result.model, "test-gemini")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(
            request.url.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/models/test-gemini:generateContent"
        )
        XCTAssertEqual(request.headers["x-goog-api-key"], syntheticModelKey)
        XCTAssertFalse(request.url.absoluteString.contains(syntheticModelKey), "the key never goes in the URL")
        let body = try XCTUnwrap(ModelFixtures.json(request.body))
        XCTAssertEqual(body["systemInstruction"]?["parts"]?[0]?["text"], .string("Be brief."))
        XCTAssertEqual(body["contents"]?[0]?["role"], .string("user"))
        XCTAssertEqual(body["contents"]?[0]?["parts"]?[0]?["text"], .string("Say hello."))
        XCTAssertEqual(body["generationConfig"]?["maxOutputTokens"], .number(100))
        XCTAssertEqual(body["generationConfig"]?["temperature"], .number(0))
    }

    func testGeminiModelIDCannotEscapeItsPathSegment() throws {
        let request = try HTTPGenerativeModelClient.makeRequest(
            wireProtocol: .geminiGenerateContent,
            baseURL: URL(string: "https://generativelanguage.googleapis.com")!,
            modelID: "../evil?x=1#y",
            apiKey: "",
            request: GenerationRequest(user: "x", maxOutputTokens: 1)
        )
        XCTAssertNil(request.url.query)
        XCTAssertNil(request.url.fragment)
        XCTAssertTrue(request.url.path.hasPrefix("/v1beta/models/"))
        XCTAssertEqual(request.url.host, "generativelanguage.googleapis.com")
    }

    func testGeminiBlockedPromptIsRefused() {
        XCTAssertThrowsError(try HTTPGenerativeModelClient.parse(wireProtocol: .geminiGenerateContent, body: Data("""
        {"promptFeedback":{"blockReason":"SAFETY"}}
        """.utf8))) { XCTAssertEqual($0 as? ModelCallError, .refused) }
        XCTAssertThrowsError(try HTTPGenerativeModelClient.parse(wireProtocol: .geminiGenerateContent, body: Data("""
        {"candidates":[{"content":{"parts":[]},"finishReason":"SAFETY"}]}
        """.utf8))) { XCTAssertEqual($0 as? ModelCallError, .refused) }
    }

    // MARK: - Error mapping

    func testHTTPErrorsMapToCategories() async throws {
        let cases: [(Int, String, [String: String], ModelCallError)] = [
            (401, #"{"error":{"message":"Incorrect API key","code":"invalid_api_key"}}"#, [:], .authentication),
            (403, #"{"error":{"type":"permission_error"}}"#, [:], .authentication),
            (400, #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#, [:], .authentication),
            (429, #"{"error":{"type":"rate_limit_error"}}"#, ["retry-after": "7"], .rateLimited(retryAfter: 7)),
            (429, "{}", ["Retry-After-Ms": "1500"], .rateLimited(retryAfter: 1.5)),
            (529, #"{"type":"error","error":{"type":"overloaded_error"}}"#, [:], .rateLimited(retryAfter: nil)),
            (404, #"{"error":{"code":"model_not_found"}}"#, [:], .modelNotFound),
            (400, #"{"error":{"code":"model_not_found","message":"The model does not exist"}}"#, [:], .modelNotFound),
            (400, #"{"error":{"code":"context_length_exceeded"}}"#, [:], .contextLengthExceeded),
            (400, #"{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 300000 tokens > 200000 maximum"}}"#, [:], .contextLengthExceeded),
            (400, #"{"error":{"code":400,"message":"The input token count exceeds the maximum","status":"INVALID_ARGUMENT"}}"#, [:], .contextLengthExceeded),
            (413, "", [:], .contextLengthExceeded),
            (500, "oops", [:], .server(status: 500)),
            (503, "", [:], .server(status: 503)),
            (418, "", [:], .http(status: 418)),
        ]
        for (status, body, headers, expected) in cases {
            let transport = FakeModelTransport(status: status, json: body, headers: headers)
            do {
                _ = try await client(.openAIChat, transport: transport).generate(system: nil, user: "x", maxOutputTokens: 1)
                XCTFail("HTTP \(status) must throw")
            } catch {
                XCTAssertEqual(error as? ModelCallError, expected, "HTTP \(status) \(body)")
            }
        }
    }

    func testRetryAfterAcceptsHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let header = formatter.string(from: now.addingTimeInterval(30))
        let value = ModelHTTPErrorMapper.retryAfter(["retry-after": header], now: now)
        XCTAssertEqual(value ?? -1, 30, accuracy: 1)
    }

    func testErrorDescriptionsNeverCarryTheServerBody() async throws {
        let transport = FakeModelTransport(status: 400, json: #"{"error":{"message":"secret-ish server text \#(syntheticModelKey)"}}"#)
        do {
            _ = try await client(.openAIChat, transport: transport).generate(system: nil, user: "x", maxOutputTokens: 1)
            XCTFail("must throw")
        } catch {
            XCTAssertFalse(String(describing: error).contains("secret-ish"))
            XCTAssertFalse(error.localizedDescription.contains(syntheticModelKey))
        }
    }

    // MARK: - Construction guards

    func testInvalidConfigurationIsRejectedBeforeSending() {
        let transport = FakeModelTransport(json: "{}")
        XCTAssertThrowsError(try client(.openAIChat, base: "http://example.com/v1", transport: transport))
        XCTAssertThrowsError(try client(.openAIChat, model: "  ", transport: transport))
        XCTAssertTrue(transport.requests.isEmpty)
    }
}

/// `ModelEndpointURLPolicy`: https anywhere, http only on loopback.
final class ModelEndpointURLPolicyTests: XCTestCase {
    func testAcceptsHTTPSAndLoopbackHTTP() throws {
        XCTAssertEqual(try ModelEndpointURLPolicy.validatedBaseURL("https://api.example.com/v1/").absoluteString, "https://api.example.com/v1")
        XCTAssertNoThrow(try ModelEndpointURLPolicy.validatedBaseURL("http://localhost:11434"))
        XCTAssertNoThrow(try ModelEndpointURLPolicy.validatedBaseURL("http://127.0.0.1:8080/v1"))
        XCTAssertNoThrow(try ModelEndpointURLPolicy.validatedBaseURL("http://[::1]:8080"))
        XCTAssertNoThrow(try ModelEndpointURLPolicy.validatedBaseURL("HTTPS://API.EXAMPLE.COM"))
        XCTAssertTrue(ModelEndpointURLPolicy.isLoopback(baseURL: "http://[::1]:8080"))
        XCTAssertFalse(ModelEndpointURLPolicy.isLoopback(baseURL: "https://api.example.com"))
    }

    func testRejectsEverythingElse() {
        let rejected: [(String, ModelEndpointURLPolicy.Rejection)] = [
            ("http://example.com", .insecureScheme),
            ("http://192.168.1.10:8080", .insecureScheme),
            ("http://localhost.example.com", .insecureScheme),
            ("ftp://example.com", .insecureScheme),
            ("file:///Users/example/model", .malformed),
            ("https://user:pass@example.com", .embeddedCredentials),
            ("https://example.com/v1?key=abc", .queryOrFragment),
            ("https://example.com/v1#frag", .queryOrFragment),
            ("", .malformed),
            ("not a url", .malformed),
        ]
        for (raw, expected) in rejected {
            XCTAssertThrowsError(try ModelEndpointURLPolicy.validatedBaseURL(raw), raw) { error in
                XCTAssertEqual(error as? ModelEndpointURLPolicy.Rejection, expected, raw)
            }
        }
    }
}
