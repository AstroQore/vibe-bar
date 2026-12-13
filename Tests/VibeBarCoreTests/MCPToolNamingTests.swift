import Darwin
import Foundation
import XCTest
@testable import VibeBarCore

/// Both spellings of every tool name (`quota.get` / `quota_get`), and the
/// per-request choice of which one a client is shown.
final class MCPToolNamingTests: XCTestCase {
    private func server(memory: Bool = true) -> MCPServer {
        let server = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        if memory {
            server.memory = MemoryMCPSurface { .opening("The bound vault is still opening.") }
        }
        return server
    }

    private static let underscoreMeta: MCPJSON = .object([
        "_meta": .object([MCPToolNaming.metaKey: .string("underscore")])
    ])

    private func params(_ fields: [String: MCPJSON], underscore: Bool) -> MCPJSON {
        var fields = fields
        if underscore { fields["_meta"] = Self.underscoreMeta["_meta"] }
        return .object(fields)
    }

    private func respond(_ server: MCPServer, method: String, params: MCPJSON?) async throws -> MCPJSON {
        try MCPTestSupport.decode(await server.handle(line: MCPTestSupport.line(id: 1, method: method, params: params)))
    }

    // MARK: - The mapping

    func testEveryToolHasAnUnambiguousUnderscoreSpelling() {
        let dotted = MCPToolNaming.dottedNames
        XCTAssertEqual(Set(dotted).count, dotted.count)
        let underscored = dotted.map { MCPToolNaming.spelled($0, .underscore) }
        XCTAssertEqual(Set(underscored).count, underscored.count, "Two tools would share one underscore name.")
        XCTAssertTrue(Set(underscored).isDisjoint(with: Set(dotted)), "An underscore name collides with a dotted one.")
        for name in dotted {
            let underscore = MCPToolNaming.spelled(name, .underscore)
            XCTAssertEqual(MCPToolNaming.canonicalName(for: name), name)
            XCTAssertEqual(MCPToolNaming.canonicalName(for: underscore), name)
            XCTAssertEqual(MCPToolNaming.spelled(name, .dotted), name)
        }
        XCTAssertNil(MCPToolNaming.canonicalName(for: "quota-get"))
        XCTAssertNil(MCPToolNaming.canonicalName(for: "memory_json"))
    }

    func testTheCatalogueAndTheMemoryToolsAreBothCovered() {
        let names = Set(MCPToolNaming.dottedNames)
        for tool in MCPToolCatalog.all { XCTAssertTrue(names.contains(tool.name), tool.name) }
        for tool in MemoryMCPSurface.tools { XCTAssertTrue(names.contains(tool.name), tool.name) }
    }

    /// Antigravity validates `mcp_<server>_<tool>` against
    /// `^[a-zA-Z0-9_-]{1,64}$`. The server name is the one the Library and
    /// the setup snippets write.
    func testUnderscoreNamesFitTheStrictestKnownClient() throws {
        let pattern = try NSRegularExpression(pattern: MCPToolNaming.strictNamePattern)
        for name in MCPToolNaming.dottedNames {
            let underscore = MCPToolNaming.spelled(name, .underscore)
            for candidate in [underscore, "mcp_\(MCPClientConfig.serverName)_\(underscore)"] {
                let range = NSRange(candidate.startIndex..., in: candidate)
                XCTAssertNotNil(pattern.firstMatch(in: candidate, range: range), candidate)
            }
        }
    }

    // MARK: - tools/list

    func testDefaultListKeepsDottedCatalogueAndMarksUpfrontTools() async throws {
        let response = try await respond(server(), method: "tools/list", params: nil)
        let listed = try XCTUnwrap(response["result"]?["tools"]?.arrayValue)
        let expected = MCPToolCatalog.all + MemoryMCPSurface.tools
        XCTAssertEqual(listed.count, expected.count)
        for (entry, tool) in zip(listed, expected) {
            var fields = try XCTUnwrap(entry.objectValue)
            assertUpfrontMetadata(fields.removeValue(forKey: "_meta"), for: tool.name)
            XCTAssertEqual(MCPJSON.object(fields), tool.json)
        }
    }

    func testStrictListUsesUnderscoreNamesAndKeepsEverythingElse() async throws {
        let response = try await respond(server(), method: "tools/list", params: Self.underscoreMeta)
        let listed = try XCTUnwrap(response["result"]?["tools"]?.arrayValue)
        let catalogue = MCPToolCatalog.all + MemoryMCPSurface.tools
        XCTAssertEqual(listed.count, catalogue.count, "One spelling per tool, never both.")
        let pattern = try NSRegularExpression(pattern: "^[A-Za-z0-9_-]+$")
        for (entry, tool) in zip(listed, catalogue) {
            let name = try XCTUnwrap(entry["name"]?.stringValue)
            XCTAssertEqual(name, MCPToolNaming.spelled(tool.name, .underscore))
            XCTAssertNotNil(pattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)), name)
            XCTAssertEqual(entry["inputSchema"], tool.inputSchema)
            XCTAssertEqual(entry["title"]?.stringValue, tool.title)
            assertUpfrontMetadata(entry["_meta"], for: tool.name)
            let description = try XCTUnwrap(entry["description"]?.stringValue)
            XCTAssertEqual(
                MCPToolNaming.respell(description, style: .underscore),
                description,
                "\(name)'s description still names a tool in dotted form."
            )
        }
    }

    private func assertUpfrontMetadata(_ metadata: MCPJSON?, for tool: String) {
        if ["memory.context", "memory.search", "memory.read"].contains(tool) {
            XCTAssertEqual(metadata, .object(["anthropic/alwaysLoad": .bool(true)]), tool)
        } else {
            XCTAssertNil(metadata, tool)
        }
    }

    // MARK: - tools/call

    /// Both spellings reach the same tool and produce the same answer, for
    /// every tool — including ones whose call fails for want of arguments.
    func testEveryToolAnswersIdenticallyUnderEitherSpelling() async throws {
        for name in MCPToolNaming.dottedNames {
            let underscore = MCPToolNaming.spelled(name, .underscore)
            let dotted = try MCPTestSupport.decode(
                await server().handle(line: MCPTestSupport.call(id: 1, tool: name))
            )
            let other = try MCPTestSupport.decode(
                await server().handle(line: MCPTestSupport.call(id: 1, tool: underscore))
            )
            XCTAssertEqual(dotted, other, name)
            let message = dotted["error"]?["message"]?.stringValue ?? MCPTestSupport.errorText(dotted) ?? ""
            XCTAssertFalse(message.contains("Unknown tool"), "\(name): \(message)")
        }
    }

    func testUnderscoreCallReturnsTheSameData() async throws {
        let response = try MCPTestSupport.decode(
            await server().handle(line: MCPTestSupport.call(id: 1, tool: "quota_get"))
        )
        XCTAssertFalse(MCPTestSupport.isError(response))
        let accounts = try MCPTestSupport.structured(response)["accounts"]?.arrayValue
        XCTAssertEqual(accounts?.count, 2)
    }

    func testUnknownToolIsStillUnknown() async throws {
        let response = try MCPTestSupport.decode(
            await server().handle(line: MCPTestSupport.call(id: 1, tool: "quota_gets"))
        )
        XCTAssertEqual(response["error"]?["message"]?.stringValue, "Unknown tool 'quota_gets'.")
    }

    func testErrorsNameToolsInTheRequestedSpelling() async throws {
        let call = params(
            ["name": .string("cost_history"), "arguments": .object([:])],
            underscore: true
        )
        let strict = try await respond(server(), method: "tools/call", params: call)
        let strictMessage = try XCTUnwrap(strict["error"]?["message"]?.stringValue)
        XCTAssertTrue(strictMessage.hasPrefix("cost_history:"), strictMessage)

        let plain = try await respond(
            server(),
            method: "tools/call",
            params: .object(["name": .string("cost_history"), "arguments": .object([:])])
        )
        let plainMessage = try XCTUnwrap(plain["error"]?["message"]?.stringValue)
        XCTAssertTrue(plainMessage.hasPrefix("cost.history:"), plainMessage)
    }

    func testMemoryToolErrorsAreRespelledButDataIsNot() async throws {
        let strict = try await respond(
            server(memory: false),
            method: "tools/call",
            params: params(["name": .string("memory_search"), "arguments": .object([:])], underscore: true)
        )
        XCTAssertEqual(strict["error"]?["message"]?.stringValue, "Unknown tool 'memory_search'.")

        // A successful answer is data and passes through untouched.
        let success: MCPJSON = .object([
            "content": .array([.object(["type": .string("text"), "text": .string("call quota.get")])]),
            "isError": .bool(false)
        ])
        XCTAssertEqual(MCPToolNaming.respellingErrorResult(success, style: .underscore), success)
        let failure = MCPServer.errorResult("call quota.get first")
        XCTAssertEqual(
            MCPToolNaming.respellingErrorResult(failure, style: .underscore),
            MCPServer.errorResult("call quota_get first")
        )
    }

    // MARK: - initialize and resources

    func testInstructionsFollowTheRequestedSpelling() async throws {
        let plain = try await respond(server(), method: "initialize", params: .object([:]))
        let plainText = try XCTUnwrap(plain["result"]?["instructions"]?.stringValue)
        XCTAssertTrue(plainText.contains("sessions.search"))
        XCTAssertTrue(plainText.contains("memory.context"))

        let strict = try await respond(server(), method: "initialize", params: Self.underscoreMeta)
        let strictText = try XCTUnwrap(strict["result"]?["instructions"]?.stringValue)
        XCTAssertTrue(strictText.contains("sessions_search"))
        XCTAssertTrue(strictText.contains("sessions_transcript"))
        XCTAssertTrue(strictText.contains("memory_context"))
        XCTAssertFalse(strictText.contains("sessions.search"))
        XCTAssertTrue(strictText.contains("vibebar://naming-spec"), "Resource URIs are not tool names.")
    }

    func testResourcesFollowTheRequestedSpelling() async throws {
        for uri in [MCPResourceCatalog.toolsGuideURI, MCPResourceCatalog.namingSpecURI] {
            let plain = try await respond(server(), method: "resources/read", params: .object(["uri": .string(uri)]))
            let plainText = try XCTUnwrap(plain["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue)
            XCTAssertEqual(plainText, MCPResourceCatalog.contents(of: uri)?.text, "Default text is unchanged.")

            let strict = try await respond(
                server(),
                method: "resources/read",
                params: params(["uri": .string(uri)], underscore: true)
            )
            let strictText = try XCTUnwrap(strict["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue)
            for name in MCPToolNaming.dottedNames {
                XCTAssertFalse(strictText.contains("`\(name)`"), "\(uri) still shows `\(name)`.")
            }
            XCTAssertTrue(strictText.contains("quota_get"), uri)
        }
    }

    // MARK: - Respelling prose

    func testRespellTouchesOnlyWholeToolNames() {
        XCTAssertEqual(
            MCPToolNaming.respell("Call quota.get. Then usage.summary, or `usage.*`.", style: .underscore),
            "Call quota_get. Then usage_summary, or `usage_*`."
        )
        XCTAssertEqual(
            MCPToolNaming.respell("_system/memory.json, muse.ai, quota.getter, xquota.get, a.quota.get", style: .underscore),
            "_system/memory.json, muse.ai, quota.getter, xquota.get, a.quota.get"
        )
        XCTAssertEqual(MCPToolNaming.respell("quota.get", style: .dotted), "quota.get")
        XCTAssertEqual(MCPToolNaming.respell("sessions.transcript", style: .underscore), "sessions_transcript")
    }

    // MARK: - Choosing a style

    func testStyleFromParamsDefaultsToDotted() {
        XCTAssertEqual(MCPToolNaming.style(params: nil), .dotted)
        XCTAssertEqual(MCPToolNaming.style(params: .object([:])), .dotted)
        XCTAssertEqual(
            MCPToolNaming.style(params: .object(["_meta": .object([MCPToolNaming.metaKey: .string("bogus")])])),
            .dotted
        )
        XCTAssertEqual(MCPToolNaming.style(params: Self.underscoreMeta), .underscore)
    }

    func testStyleFromClientName() {
        XCTAssertEqual(MCPToolNaming.style(clientName: "antigravity-client"), .underscore)
        for name in ["claude-code", "codex-mcp-client", "cursor-vscode", "gemini-cli-mcp-client", nil] {
            XCTAssertNil(MCPToolNaming.style(clientName: name), name ?? "nil")
        }
    }

    func testStyleFromArguments() throws {
        XCTAssertNil(try MCPToolNaming.style(arguments: ["VibeBar", "--mcp-stdio"]))
        XCTAssertEqual(
            try MCPToolNaming.style(arguments: ["VibeBar", "--mcp-stdio", "--tool-names=underscore"]),
            .underscore
        )
        XCTAssertEqual(
            try MCPToolNaming.style(arguments: ["VibeBar", "--mcp-stdio", "--tool-names", "dotted"]),
            .dotted
        )
        XCTAssertThrowsError(try MCPToolNaming.style(arguments: ["VibeBar", "--tool-names=snake"]))
    }

    // MARK: - The tagger

    private func line(_ value: MCPJSON) throws -> Data { try value.serialized() }

    private func initialize(client: String) throws -> Data {
        try line(.object([
            "jsonrpc": .string("2.0"), "id": .int(0), "method": .string("initialize"),
            "params": .object(["clientInfo": .object(["name": .string(client), "version": .string("v1.0.0")])])
        ]))
    }

    func testTaggerLeavesOrdinaryClientsByteForByte() throws {
        var tagger = MCPToolNameTagger()
        let hello = try initialize(client: "claude-code")
        XCTAssertEqual(tagger.process(line: hello), hello)
        XCTAssertEqual(tagger.style, .dotted)
        let list = MCPTestSupport.line(id: 1, method: "tools/list")
        XCTAssertEqual(tagger.process(line: list), list)
    }

    func testTaggerMarksEveryRequestOfAStrictClient() throws {
        var tagger = MCPToolNameTagger()
        let hello = try JSONDecoder().decode(MCPJSON.self, from: tagger.process(line: try initialize(client: "antigravity-client")))
        XCTAssertEqual(tagger.style, .underscore)
        XCTAssertEqual(MCPToolNaming.style(params: hello["params"]), .underscore)
        XCTAssertEqual(hello["params"]?["clientInfo"]?["name"]?.stringValue, "antigravity-client")

        let list = try JSONDecoder().decode(
            MCPJSON.self,
            from: tagger.process(line: MCPTestSupport.line(id: 1, method: "tools/list"))
        )
        XCTAssertEqual(MCPToolNaming.style(params: list["params"]), .underscore)

        let call = try JSONDecoder().decode(
            MCPJSON.self,
            from: tagger.process(line: MCPTestSupport.call(id: 2, tool: "quota_get", arguments: .object(["tools": .array([.string("codex")])])))
        )
        XCTAssertEqual(call["params"]?["name"]?.stringValue, "quota_get")
        XCTAssertEqual(call["params"]?["arguments"]?["tools"]?.arrayValue?.first?.stringValue, "codex")
        XCTAssertEqual(MCPToolNaming.style(params: call["params"]), .underscore)

        let notification = MCPTestSupport.line(id: nil, method: "notifications/initialized")
        XCTAssertEqual(tagger.process(line: notification), notification)
        let garbage = Data("not json".utf8)
        XCTAssertEqual(tagger.process(line: garbage), garbage)
    }

    func testEveryToolCallCarriesTheBridgesOwnClient() throws {
        var tagger = MCPToolNameTagger()
        let hello = try initialize(client: "codex-mcp-client")
        XCTAssertEqual(tagger.process(line: hello), hello, "initialize of an ordinary client passes untouched")
        let list = MCPTestSupport.line(id: 1, method: "tools/list")
        XCTAssertEqual(tagger.process(line: list), list)
        let call = try JSONDecoder().decode(
            MCPJSON.self,
            from: tagger.process(line: MCPTestSupport.call(id: 2, tool: "memory.save", arguments: .object(["text": .string("x")])))
        )
        XCTAssertEqual(call["params"]?["_meta"]?[MCPToolNameTagger.clientMetaKey]?.stringValue, "codex-mcp-client")
        XCTAssertNotEqual(MCPToolNaming.style(params: call["params"]), .underscore, "a dotted client is not told to use underscores")
        XCTAssertEqual(call["params"]?["arguments"]?["text"]?.stringValue, "x")

        var strict = MCPToolNameTagger()
        _ = strict.process(line: try initialize(client: "antigravity-client"))
        let strictCall = try JSONDecoder().decode(
            MCPJSON.self,
            from: strict.process(line: MCPTestSupport.call(id: 3, tool: "memory_save", arguments: .object([:])))
        )
        XCTAssertEqual(strictCall["params"]?["_meta"]?[MCPToolNameTagger.clientMetaKey]?.stringValue, "antigravity-client")

        let escaped = Data(#"{"jsonrpc":"2.0","id":4,"method":"tools\/call","params":{"name":"memory.save","arguments":{}}}"#.utf8)
        let escapedCall = try JSONDecoder().decode(MCPJSON.self, from: tagger.process(line: escaped))
        XCTAssertEqual(escapedCall["params"]?["_meta"]?[MCPToolNameTagger.clientMetaKey]?.stringValue, "codex-mcp-client",
                       "a serializer that escapes slashes still gets the stamp")

        var forcedDotted = MCPToolNameTagger(forced: .dotted)
        _ = forcedDotted.process(line: try initialize(client: "grok-cli"))
        let forcedCall = try JSONDecoder().decode(
            MCPJSON.self,
            from: forcedDotted.process(line: MCPTestSupport.call(id: 5, tool: "memory.save", arguments: .object([:])))
        )
        XCTAssertEqual(forcedCall["params"]?["_meta"]?[MCPToolNameTagger.clientMetaKey]?.stringValue, "grok-cli")
        XCTAssertEqual(MCPToolNaming.style(params: strictCall["params"]), .underscore)
    }

    func testTaggerKeepsOneSessionIDPerBridgeAndPreservesClientMeta() throws {
        var bridge = MCPToolNameTagger()
        var otherBridge = MCPToolNameTagger()
        let hello = try initialize(client: "codex-mcp-client")
        XCTAssertEqual(bridge.process(line: hello), hello)
        let unrelated = Data(#" { "id": 9, "method": "ping", "params": {"label":"tools/call"} } "#.utf8)
        XCTAssertEqual(bridge.process(line: unrelated), unrelated)
        let response = Data(#" { "id": 10, "result": "tools/call" } "#.utf8)
        XCTAssertEqual(bridge.process(line: response), response)

        func meta(_ data: Data) throws -> MCPJSON {
            try XCTUnwrap(JSONDecoder().decode(MCPJSON.self, from: data)["params"]?["_meta"])
        }

        let first = MCPTestSupport.line(id: 1, method: "tools/call", params: .object([
            "name": .string("memory.context"),
            "_meta": .object(["threadId": .string("thread-a"), "sessionId": .string("host-session")])
        ]))
        let second = MCPTestSupport.call(id: 2, tool: "memory.context", arguments: .object([:]))
        let firstMeta = try meta(bridge.process(line: first))
        let secondMeta = try meta(bridge.process(line: second))
        let unicode = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools\u002fcall","params":{"name":"memory.context"}}"#.utf8)
        XCTAssertEqual(bridge.process(line: unicode), unicode)
        let otherMeta = try meta(otherBridge.process(line: second))
        let session = try XCTUnwrap(firstMeta[MCPToolNameTagger.sessionMetaKey]?.stringValue)
        XCTAssertNotNil(UUID(uuidString: session))
        XCTAssertEqual(firstMeta["threadId"], .string("thread-a"))
        XCTAssertEqual(firstMeta["sessionId"], .string("host-session"))
        XCTAssertEqual(secondMeta[MCPToolNameTagger.sessionMetaKey], .string(session))
        let otherID = try XCTUnwrap(otherMeta[MCPToolNameTagger.sessionMetaKey]?.stringValue)
        XCTAssertNotEqual(otherID, session)

        var strict = MCPToolNameTagger(forced: .underscore)
        XCTAssertNil(try meta(strict.process(line: hello))[MCPToolNameTagger.sessionMetaKey])
        XCTAssertNotNil(try meta(strict.process(line: second))[MCPToolNameTagger.sessionMetaKey])
    }

    func testOrdinaryTaggerPassesUnicodePayloadsThroughAndTagsToolCalls() throws {
        var tagger = MCPToolNameTagger(forced: .dotted)
        let ping = Data(#" { "id": 1, "method": "ping", "params": {"label":"\u4efb\u52a1"} } "#.utf8)
        XCTAssertEqual(tagger.process(line: ping), ping)
        let tool = Data(#"{"id":2,"method":"tools\/call","params":{"name":"memory.context","arguments":{"task":"\u4efb\u52a1"}}}"#.utf8)
        let tagged = try JSONDecoder().decode(MCPJSON.self, from: tagger.process(line: tool))
        XCTAssertNotNil(tagged["params"]?["_meta"]?[MCPToolNameTagger.sessionMetaKey]?.stringValue)
        XCTAssertEqual(tagged["params"]?["arguments"]?["task"]?.stringValue, "任务")
    }

    func testTaggerPreservesMalformedMetaAndStampsNullMeta() throws {
        for style in [MCPToolNameStyle.dotted, .underscore] {
            var bridge = MCPToolNameTagger(forced: style)
            for raw in [#"["value"]"#, #""value""#, "false", "7"] {
                let malformed = Data(" { \"id\": 1, \"method\": \"tools/call\", \"params\": {\"name\": \"memory.context\", \"_meta\": \(raw)}} ".utf8)
                XCTAssertEqual(bridge.process(line: malformed), malformed)
            }
            let nullMeta = Data(#"{"id":1,"method":"tools/call","params":{"name":"memory.context","_meta":null}}"#.utf8)
            let stamped = try JSONDecoder().decode(MCPJSON.self, from: bridge.process(line: nullMeta))
            XCTAssertNotNil(stamped["params"]?["_meta"]?[MCPToolNameTagger.sessionMetaKey]?.stringValue)
        }
    }

    func testForcedStyleWinsOverTheClientName() throws {
        var forcedUnderscore = MCPToolNameTagger(forced: .underscore)
        let tagged = try JSONDecoder().decode(
            MCPJSON.self,
            from: forcedUnderscore.process(line: try initialize(client: "claude-code"))
        )
        XCTAssertEqual(MCPToolNaming.style(params: tagged["params"]), .underscore)

        var forcedDotted = MCPToolNameTagger(forced: .dotted)
        let hello = try initialize(client: "antigravity-client")
        XCTAssertEqual(forcedDotted.process(line: hello), hello)
    }

    // MARK: - End to end through the bridge

    func testAStrictClientSeesUnderscoreNamesThroughTheBridge() throws {
        signal(SIGPIPE, SIG_IGN)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vbmcpn-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socketPath = directory.appendingPathComponent("s.sock").path
        let socket = MCPSocketServer(server: server(memory: false), socketPath: socketPath)
        try socket.start()
        defer { socket.stop() }

        let toBridge = Pipe()
        let fromBridge = Pipe()
        let finished = expectation(description: "bridge exits")
        let inputFD = toBridge.fileHandleForReading.fileDescriptor
        let outputFD = fromBridge.fileHandleForWriting.fileDescriptor
        Thread.detachNewThread {
            let code = MCPToolNameBridge.run(arguments: ["VibeBar", "--mcp-stdio"], socketPath: socketPath, input: inputFD, output: outputFD)
            XCTAssertEqual(code, MCPStdioBridge.ExitCode.ok)
            try? fromBridge.fileHandleForWriting.close()
            finished.fulfill()
        }

        func send(_ data: Data) throws {
            var framed = data
            framed.append(0x0A)
            try toBridge.fileHandleForWriting.write(contentsOf: framed)
        }
        let reader = NamingLineReader(fd: fromBridge.fileHandleForReading.fileDescriptor)

        try send(try initialize(client: "antigravity-client"))
        let hello = try reader.next()
        XCTAssertTrue(hello["result"]?["instructions"]?.stringValue?.contains("sessions_search") ?? false)

        try send(MCPTestSupport.line(id: 1, method: "tools/list"))
        let names = try reader.next()["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        XCTAssertTrue(names.contains("quota_get"), "\(names)")
        XCTAssertFalse(names.contains { $0.contains(".") }, "\(names)")

        try send(MCPTestSupport.call(id: 2, tool: "quota_get"))
        let call = try reader.next()
        XCTAssertFalse(MCPTestSupport.isError(call))
        XCTAssertEqual(try MCPTestSupport.structured(call)["accounts"]?.arrayValue?.count, 2)

        try toBridge.fileHandleForWriting.close()
        wait(for: [finished], timeout: 10)
    }
}

/// Blocking newline reader over a raw descriptor.
private final class NamingLineReader {
    private let fd: Int32
    private var buffer = Data()

    init(fd: Int32) { self.fd = fd }

    func next() throws -> MCPJSON {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                return try JSONDecoder().decode(MCPJSON.self, from: line)
            }
            var chunk = [UInt8](repeating: 0, count: 8_192)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { throw MCPTestError("The bridge closed before answering.") }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}
