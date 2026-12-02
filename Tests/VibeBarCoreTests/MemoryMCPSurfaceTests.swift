import XCTest
@testable import VibeBarCore

final class MemoryMCPSurfaceTests: XCTestCase {
    private typealias V = MemoryTestVault
    private typealias T = MCPTestSupport

    private final class Box: @unchecked Sendable {
        var availability: MemoryMCPAvailability = .unavailable("No Obsidian vault is bound. Pick one in Vibe Bar → Workbench → Memory.")
    }

    private func server(_ box: Box) -> MCPServer {
        let server = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        server.memory = MemoryMCPSurface { box.availability }
        return server
    }

    private func text(_ response: MCPJSON) -> String {
        response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
    }

    func testToolDescriptionsAreShortAndNamesUnique() {
        for tool in MemoryMCPSurface.tools {
            XCTAssertLessThanOrEqual(tool.description.count, 500, tool.name)
        }
        XCTAssertEqual(MemoryMCPSurface.toolNames.count, 10)
        XCTAssertTrue(MemoryMCPSurface.toolNames.isDisjoint(with: Set(MCPToolCatalog.all.map(\.name))))
    }

    func testToolsListedOnlyWhenSurfaceAttachedAndInstructionsOnlyWhenBound() async throws {
        let plain = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        let plainList = try T.decode(await plain.handle(line: T.line(id: 1, method: "tools/list")))
        XCTAssertFalse(plainList["result"]?["tools"]?.arrayValue?.contains { $0["name"]?.stringValue == "memory.search" } ?? true)

        let box = Box()
        let server = server(box)
        let list = try T.decode(await server.handle(line: T.line(id: 1, method: "tools/list")))
        XCTAssertTrue(list["result"]?["tools"]?.arrayValue?.contains { $0["name"]?.stringValue == "memory.save" } ?? false)
        let unboundInit = try T.decode(await server.handle(line: T.line(id: 2, method: "initialize")))
        XCTAssertFalse(unboundInit["result"]?["instructions"]?.stringValue?.contains("memory.context") ?? true)

        let vault = try V()
        let engine = try vault.engine()
        await engine.reconcile()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: false))
        let boundInit = try T.decode(await server.handle(line: T.line(id: 3, method: "initialize")))
        XCTAssertTrue(boundInit["result"]?["instructions"]?.stringValue?.contains("call memory.context once") ?? false)
    }

    func testUnboundAnswersClearlyAndWriteToolsAreGated() async throws {
        let box = Box()
        let server = server(box)
        let unbound = try T.decode(await server.handle(line: T.call(id: 1, tool: "memory.search", arguments: .object(["query": .string("x")]))))
        XCTAssertTrue(T.isError(unbound))
        XCTAssertTrue(text(unbound).hasPrefix("Shared memory is unavailable: No Obsidian vault is bound"))

        let vault = try V()
        let engine = try vault.engine()
        await engine.reconcile()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: false))
        let refused = try T.decode(await server.handle(line: T.call(id: 2, tool: "memory.save", arguments: .object(["text": .string("A fact.")]))))
        XCTAssertTrue(T.isError(refused))
        XCTAssertTrue(text(refused).contains("write tools are off"))
        XCTAssertTrue(vault.markdownFiles().isEmpty)

        let bad = try T.decode(await server.handle(line: T.call(id: 3, tool: "memory.search", arguments: .object(["query": .string("x"), "bogus": .bool(true)]))))
        XCTAssertNotNil(bad["error"], "unknown arguments stay JSON-RPC errors")
    }

    func testSaveSearchReadInTextAndJSONWithClientAuthor() async throws {
        let box = Box()
        let server = server(box)
        let vault = try V()
        let engine = try vault.engine()
        await engine.reconcile()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        _ = await server.handle(line: T.line(id: 1, method: "initialize", params: .object([
            "clientInfo": .object(["name": .string("claude-code"), "version": .string("1")])
        ])))
        let saved = try T.decode(await server.handle(line: T.call(id: 2, tool: "memory.save", arguments: .object([
            "text": .string("The MCP socket is ~/.vibebar/mcp.sock and is mode 0600."),
            "project": .string("vibe-bar"),
            "evidence": .array([.string("AGENTS.md § 5.1")]),
            "source": .string("verified")
        ]))))
        XCTAssertFalse(T.isError(saved), text(saved))
        XCTAssertTrue(text(saved).hasPrefix("created: "))
        let path = try XCTUnwrap(vault.markdownFiles().first)
        XCTAssertTrue(vault.read(path).contains("author: claude-code"))

        let search = try T.decode(await server.handle(line: T.call(id: 3, tool: "memory.search", arguments: .object(["query": .string("socket")]))))
        let searchText = text(search)
        XCTAssertTrue(searchText.hasPrefix("[1] The MCP socket is ~/.vibebar/mcp.sock and is mode 0600. · fact · project:vibe-bar [verified 2026-11-30]"), searchText)
        XCTAssertTrue(searchText.contains("obsidian://open?vault=\(vault.vaultID)&file=notes%2F2026%2F"))
        XCTAssertNil(search["result"]?["structuredContent"])

        let json = try T.decode(await server.handle(line: T.call(id: 4, tool: "memory.search", arguments: .object(["query": .string("socket"), "format": .string("json")]))))
        let items = try XCTUnwrap(T.structured(json)["items"]?.arrayValue)
        let id = try XCTUnwrap(items.first?["id"]?.stringValue)
        XCTAssertEqual(items.first?["trust"]?.stringValue, "[verified 2026-11-30]")

        let read = try T.decode(await server.handle(line: T.call(id: 5, tool: "memory.read", arguments: .object(["id": .string(id)]))))
        XCTAssertTrue(text(read).contains("id \(id)"))
        let context = try T.decode(await server.handle(line: T.call(id: 6, tool: "memory.context", arguments: .object(["task": .string("socket permissions")]))))
        XCTAssertTrue(text(context).contains("## Relevant to the task"))
        XCTAssertFalse(text(context).contains("obsidian://"), "a brief item carries its id, not the link")
        // A Codex-sized budget is still accepted, and raised to the floor.
        let small = try T.decode(await server.handle(line: T.call(id: 60, tool: "memory.context", arguments: .object([
            "task": .string("socket permissions"), "maxChars": .int(300)
        ]))))
        XCTAssertFalse(T.isError(small), text(small))
        XCTAssertTrue(text(small).contains("## Relevant to the task"), text(small))
        XCTAssertTrue(text(small).contains("maxChars 300 raised to \(MemoryEngine.contextMinimumMaxChars)"), text(small))
        let schema = MemoryMCPSurface.context.inputSchema["properties"]?["maxChars"]?["description"]?.stringValue ?? ""
        XCTAssertTrue(schema.hasPrefix("Omit it"), schema)
        let review = try T.decode(await server.handle(line: T.call(id: 7, tool: "memory.review")))
        XCTAssertEqual(text(review), "The review queue is empty.")
        let missing = try T.decode(await server.handle(line: T.call(id: 8, tool: "memory.read", arguments: .object(["id": .string("nope")]))))
        XCTAssertTrue(T.isError(missing))

        // A second distinct client makes the author ambiguous.
        _ = await server.handle(line: T.line(id: 9, method: "initialize", params: .object(["clientInfo": .object(["name": .string("codex")])])))
        let second = try T.decode(await server.handle(line: T.call(id: 10, tool: "memory.save", arguments: .object(["text": .string("Completely different penguin fact.")]))))
        let secondID = try XCTUnwrap(text(second).components(separatedBy: "\n").dropFirst().first?.split(separator: " ").dropFirst().first)
        let secondPath = try XCTUnwrap(vault.markdownFiles().first { vault.read($0).contains(String(secondID)) })
        XCTAssertTrue(vault.read(secondPath).contains("author: unknown"))
    }

    func testClientNameTracking() {
        var names = MemoryMCPClientNames()
        XCTAssertNil(names.unambiguousName)
        names.record("claude-code")
        names.record("claude-code")
        XCTAssertEqual(names.unambiguousName, "claude-code")
        names.record("codex")
        XCTAssertNil(names.unambiguousName)
    }
}
