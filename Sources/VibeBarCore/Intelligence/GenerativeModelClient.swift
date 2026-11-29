import Foundation

/// A model that returns text. Non-streaming: one request, one response.
public protocol GenerativeModelClient: Sendable {
    /// Throws `ModelCallError` only.
    func generate(_ request: GenerationRequest) async throws -> GenerationResult
}

extension GenerativeModelClient {
    /// The minimal call shape the rest of the app is written against.
    public func generate(
        system: String?,
        user: String,
        maxOutputTokens: Int,
        temperature: Double? = nil
    ) async throws -> GenerationResult {
        try await generate(GenerationRequest(
            system: system,
            user: user,
            maxOutputTokens: maxOutputTokens,
            temperature: temperature
        ))
    }
}

/// How large a response the model layer will read, whatever the endpoint.
/// Generation answers and decision answers are small; a megabyte is far
/// beyond any legitimate one and well below anything that strains memory.
public enum ModelResponseLimit {
    public static let maxBytes = 1 * 1024 * 1024
}

/// One configured generative endpoint, speaking one of the three wire
/// protocols over an injected transport.
///
/// The request builders and parsers are static and pure, so tests can check
/// exactly what goes on the wire without a network.
public struct HTTPGenerativeModelClient: GenerativeModelClient {
    public let wireProtocol: ModelWireProtocol
    public let baseURL: URL
    public let modelID: String
    private let apiKey: String
    private let transport: ModelHTTPTransport
    private let timeout: TimeInterval
    private let maxResponseBytes: Int

    /// Throws `.invalidRequest` when the base URL fails `ModelEndpointURLPolicy`
    /// or the model id is empty — before anything is sent.
    public init(
        wireProtocol: ModelWireProtocol,
        baseURL: String,
        modelID: String,
        apiKey: String,
        transport: ModelHTTPTransport,
        timeout: TimeInterval,
        maxResponseBytes: Int = ModelResponseLimit.maxBytes
    ) throws {
        guard let url = try? ModelEndpointURLPolicy.validatedBaseURL(baseURL) else {
            throw ModelCallError.invalidRequest("base URL is not allowed")
        }
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw ModelCallError.invalidRequest("model id is empty") }
        self.wireProtocol = wireProtocol
        self.baseURL = url
        self.modelID = model
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transport = transport
        self.timeout = timeout
        self.maxResponseBytes = maxResponseBytes
    }

    public func generate(_ request: GenerationRequest) async throws -> GenerationResult {
        guard request.maxOutputTokens > 0 else {
            throw ModelCallError.invalidRequest("maxOutputTokens must be positive")
        }
        let httpRequest = try Self.makeRequest(
            wireProtocol: wireProtocol,
            baseURL: baseURL,
            modelID: modelID,
            apiKey: apiKey,
            request: request
        )
        let response = try await transport.send(httpRequest, timeout: timeout, maxResponseBytes: maxResponseBytes)
        guard (200..<300).contains(response.status) else {
            throw ModelHTTPErrorMapper.error(for: response)
        }
        return try Self.parse(wireProtocol: wireProtocol, body: response.body)
    }

    // MARK: - Requests

    /// Anthropic's current API version. On it, sampling parameters are
    /// rejected on every model, so the Anthropic request carries none.
    public static let anthropicVersion = "2026-10-21"

    public static func makeRequest(
        wireProtocol: ModelWireProtocol,
        baseURL: URL,
        modelID: String,
        apiKey: String,
        request: GenerationRequest
    ) throws -> ModelHTTPRequest {
        var headers = ModelWireJSON.jsonHeaders
        let body: JSONValue
        let url: URL
        switch wireProtocol {
        case .openAIChat:
            url = try endpointURL(baseURL, "/chat/completions")
            if !apiKey.isEmpty { headers["Authorization"] = "Bearer \(apiKey)" }
            var messages: [JSONValue] = []
            if let system = request.system, !system.isEmpty {
                messages.append(.object(["role": .string("system"), "content": .string(system)]))
            }
            messages.append(.object(["role": .string("user"), "content": .string(request.user)]))
            var object: [String: JSONValue] = [
                "model": .string(modelID),
                "messages": .array(messages),
            ]
            // OpenAI itself has replaced `max_tokens` with
            // `max_completion_tokens` and rejects the old name on reasoning
            // models; most compatible servers only know `max_tokens`.
            let tokenKey = isOpenAIHost(baseURL) ? "max_completion_tokens" : "max_tokens"
            object[tokenKey] = .number(Double(request.maxOutputTokens))
            if let temperature = request.temperature {
                object["temperature"] = .number(temperature)
            }
            body = .object(object)

        case .anthropicMessages:
            url = try endpointURL(baseURL, "/v1/messages")
            if !apiKey.isEmpty { headers["x-api-key"] = apiKey }
            headers["anthropic-version"] = anthropicVersion
            var object: [String: JSONValue] = [
                "model": .string(modelID),
                "max_tokens": .number(Double(request.maxOutputTokens)),
                "messages": .array([
                    .object(["role": .string("user"), "content": .string(request.user)]),
                ]),
            ]
            if let system = request.system, !system.isEmpty {
                object["system"] = .string(system)
            }
            body = .object(object)

        case .geminiGenerateContent:
            let model = modelID.hasPrefix("models/") ? String(modelID.dropFirst("models/".count)) : modelID
            url = try endpointURL(
                baseURL,
                "/v1beta/models/\(ModelEndpointURLPolicy.pathSegment(model)):generateContent"
            )
            if !apiKey.isEmpty { headers["x-goog-api-key"] = apiKey }
            var generationConfig: [String: JSONValue] = [
                "maxOutputTokens": .number(Double(request.maxOutputTokens)),
            ]
            if let temperature = request.temperature {
                generationConfig["temperature"] = .number(temperature)
            }
            var object: [String: JSONValue] = [
                "contents": .array([
                    .object([
                        "role": .string("user"),
                        "parts": .array([.object(["text": .string(request.user)])]),
                    ]),
                ]),
                "generationConfig": .object(generationConfig),
            ]
            if let system = request.system, !system.isEmpty {
                object["systemInstruction"] = .object([
                    "parts": .array([.object(["text": .string(system)])]),
                ])
            }
            body = .object(object)
        }
        return ModelHTTPRequest(url: url, method: "POST", headers: headers, body: try ModelWireJSON.encode(body))
    }

    static func endpointURL(_ base: URL, _ path: String) throws -> URL {
        do {
            return try ModelEndpointURLPolicy.url(base: base, path: path)
        } catch {
            throw ModelCallError.invalidRequest("endpoint URL could not be built")
        }
    }

    static func isOpenAIHost(_ url: URL) -> Bool {
        url.host?.lowercased() == "api.openai.com"
    }

    // MARK: - Responses

    public static func parse(wireProtocol: ModelWireProtocol, body: Data) throws -> GenerationResult {
        let json = try ModelWireJSON.decode(body)
        switch wireProtocol {
        case .openAIChat: return try parseOpenAI(json)
        case .anthropicMessages: return try parseAnthropic(json)
        case .geminiGenerateContent: return try parseGemini(json)
        }
    }

    static func parseOpenAI(_ json: JSONValue) throws -> GenerationResult {
        guard let choice = json["choices"]?[0], let message = choice["message"] else {
            throw ModelCallError.invalidResponse
        }
        let finish = choice["finish_reason"]?.stringValue
        let text: String
        if let content = message["content"]?.stringValue {
            text = content
        } else if let parts = message["content"]?.arrayValue {
            // Some compatible servers return content parts.
            text = parts.compactMap { $0["text"]?.stringValue }.joined()
        } else {
            text = ""
        }
        if text.isEmpty, message["refusal"]?.stringValue != nil || finish == "content_filter" {
            throw ModelCallError.refused
        }
        return GenerationResult(
            text: text,
            usage: usage(.openAIChat, in: json),
            model: json["model"]?.stringValue,
            truncated: finish == "length"
        )
    }

    static func parseAnthropic(_ json: JSONValue) throws -> GenerationResult {
        guard let content = json["content"]?.arrayValue else { throw ModelCallError.invalidResponse }
        let stop = json["stop_reason"]?.stringValue
        if stop == "refusal" { throw ModelCallError.refused }
        // Thinking blocks come first on current models and carry no answer.
        let text = content
            .filter { $0["type"]?.stringValue == "text" }
            .compactMap { $0["text"]?.stringValue }
            .joined()
        return GenerationResult(
            text: text,
            usage: usage(.anthropicMessages, in: json),
            model: json["model"]?.stringValue,
            truncated: stop == "max_tokens"
        )
    }

    static func parseGemini(_ json: JSONValue) throws -> GenerationResult {
        if json["promptFeedback"]?["blockReason"]?.stringValue != nil {
            throw ModelCallError.refused
        }
        guard let candidate = json["candidates"]?[0] else { throw ModelCallError.invalidResponse }
        let finish = candidate["finishReason"]?.stringValue
        let parts = candidate["content"]?["parts"]?.arrayValue ?? []
        let text = parts
            .filter { $0["thought"]?.boolValue != true }
            .compactMap { $0["text"]?.stringValue }
            .joined()
        if text.isEmpty, let finish, Self.geminiBlockReasons.contains(finish) {
            throw ModelCallError.refused
        }
        return GenerationResult(
            text: text,
            usage: usage(.geminiGenerateContent, in: json),
            model: json["modelVersion"]?.stringValue,
            truncated: finish == "MAX_TOKENS"
        )
    }

    /// The token counts a 2xx body reports, read on their own so the
    /// gateway can charge them for every response — including one whose
    /// text is then refused or unusable.
    public static func usage(wireProtocol: ModelWireProtocol, body: Data) -> ModelTokenUsage? {
        guard let json = try? ModelWireJSON.decode(body) else { return nil }
        return usage(wireProtocol, in: json)
    }

    static func usage(_ wireProtocol: ModelWireProtocol, in json: JSONValue) -> ModelTokenUsage? {
        switch wireProtocol {
        case .openAIChat:
            let usage = json["usage"]
            return ModelWireJSON.usage(input: usage?["prompt_tokens"], output: usage?["completion_tokens"], total: usage?["total_tokens"])
        case .anthropicMessages:
            let usage = json["usage"]
            guard var counted = ModelWireJSON.usage(input: usage?["input_tokens"], output: usage?["output_tokens"]) else {
                return nil
            }
            // `input_tokens` excludes cache reads and writes; the budget
            // counts everything the request consumed.
            let cached = (usage?["cache_read_input_tokens"]?.intValue ?? 0)
                + (usage?["cache_creation_input_tokens"]?.intValue ?? 0)
            if cached > 0 { counted.inputTokens = (counted.inputTokens ?? 0) + cached }
            return counted
        case .geminiGenerateContent:
            let usage = json["usageMetadata"]
            return ModelWireJSON.usage(input: usage?["promptTokenCount"], output: usage?["candidatesTokenCount"], total: usage?["totalTokenCount"])
        }
    }

    static let geminiBlockReasons: Set<String> = [
        "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY",
    ]
}
