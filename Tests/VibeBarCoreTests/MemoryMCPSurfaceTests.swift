import SQLite3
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
        XCTAssertTrue(boundInit["result"]?["instructions"]?.stringValue?.hasPrefix("Shared memory: call memory.context once") ?? false)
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
        XCTAssertTrue(text(saved).hasSuffix("everyday wording)."))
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
        let context = try T.decode(await server.handle(line: T.call(id: 6, tool: "memory.context", arguments: .object(["task": .string("MCP socket")]))))
        XCTAssertTrue(text(context).contains("## Relevant to the task"))
        XCTAssertFalse(text(context).contains("obsidian://"), "a brief item carries its id, not the link")
        // A Codex-sized budget is still accepted, and raised to the floor.
        let small = try T.decode(await server.handle(line: T.call(id: 60, tool: "memory.context", arguments: .object([
            "task": .string("MCP socket"), "maxChars": .int(300)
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
        let second = try T.decode(await server.handle(line: T.call(id: 10, tool: "memory.save", arguments: .object([
            "text": .string("Completely different penguin fact."),
            "aliases": .array([.string("flightless bird")])
        ]))))
        XCTAssertFalse(text(second).contains("addAliases"))
        let secondID = try XCTUnwrap(text(second).components(separatedBy: "\n").dropFirst().first?.split(separator: " ").dropFirst().first)
        let secondPath = try XCTUnwrap(vault.markdownFiles().first { vault.read($0).contains(String(secondID)) })
        XCTAssertTrue(vault.read(secondPath).contains("author: unknown"))
    }

    private func call(
        _ server: MCPServer, _ tool: String, _ args: [String: MCPJSON] = [:], client: String = "fixture-client"
    ) async throws -> MCPJSON {
        let line = T.line(id: 1, method: "tools/call", params: .object([
            "name": .string(tool), "arguments": .object(args),
            "_meta": .object([MCPToolNameTagger.clientMetaKey: .string(client)])
        ]))
        return try T.decode(await server.handle(line: line))
    }

    func testSearchListsAllRanksBeforeOpeningLongNotes() async throws {
        let vault = try V()
        let titles = ["Orion beacon setup", "Orion beacon diagnostics", "Orion beacon inventory"]
        for (offset, title) in titles.enumerated() {
            let body = offset == 0
                ? String(repeating: "Orion beacon radiation and calibration details. ", count: 35)
                : "Short excerpt for \(title)."
            try vault.write("notes/orion-\(offset).md", V.note(
                id: V.ulid(offset + 1), title: title, extra: offset == 0 ? ["pinned: true"] : [], body: body
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        let budget = 415
        let args: [String: MCPJSON] = ["query": .string("Orion beacon"), "maxChars": .int(Int64(budget))]
        let compact = try await call(server, "memory.search", args)
        let answer = text(compact)
        let lines = answer.split(separator: "\n")
        for (offset, title) in titles.enumerated() {
            let line = try XCTUnwrap(lines.prefix(3).first { $0.contains(title) })
            XCTAssertTrue(line.contains(V.ulid(offset + 1)), answer)
            XCTAssertTrue(line.contains("matched: orion, beacon"), answer)
        }
        XCTAssertTrue(answer.hasPrefix("[1] \(titles[0])"), answer)
        XCTAssertFalse(answer.contains("did not fit"), answer)
        XCTAssertLessThanOrEqual(answer.count, budget)

        let json = try await call(server, "memory.search", args.merging(["format": .string("json")]) { _, new in new })
        let result = try T.structured(json)
        let items = try XCTUnwrap(result["items"]?.arrayValue)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(result["omitted"], .int(0))
        XCTAssertNil(result["retryHint"])
        XCTAssertTrue(items.contains { $0["flags"]?.arrayValue?.contains(.string("headline")) == true && $0["text"] == .string("") })
        let expanded = try await call(server, "memory.search", ["query": .string("Orion beacon"), "maxChars": .int(650)])
        XCTAssertTrue(text(expanded).contains("## Excerpts"), text(expanded))
        XCTAssertTrue(text(expanded).contains("radiation and calibration"), text(expanded))
        XCTAssertTrue(text(expanded).contains("Use memory.read for the full note."), text(expanded))

        let limited = try await call(server, "memory.search", ["query": .string("Orion beacon"), "limit": .int(2)])
        XCTAssertTrue(text(limited).contains("1 more match(es) did not fit"))
    }

    func testLexicalHintUsesVisibleAliasesAndEntryPagesOnly() async throws {
        let vault = try V()
        try vault.write("notes/astronomy.md", V.note(
            id: V.ulid(1), title: "Telescope checks", extra: ["aliases: [Orionis]"], body: "Clean the mirror."
        ))
        try vault.write("hubs/orion-index.md", V.note(
            id: V.ulid(2), title: "Orionis index", kind: "hub", scope: "project:orion-index", body: "Keep notes about the equipment."
        ))
        try vault.write("company/notes/astronomy.md", V.note(
            id: V.ulid(3), title: "Private instrument", scope: "company",
            extra: ["aliases: [Orionyx]"], body: "Company-only maintenance."
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        let response = try await call(server, "memory.search", ["query": .string("Orionex"), "format": .string("json")])
        let result = try T.structured(response)
        XCTAssertEqual(result["items"]?.arrayValue, [])
        let hint = try XCTUnwrap(result["retryHint"]?.stringValue)
        XCTAssertTrue(hint.contains("Terms absent from the searched index: orionex"), hint)
        XCTAssertTrue(hint.contains("Orionis"), hint)
        XCTAssertTrue(hint.contains("Entry pages: orion-index"), hint)
        XCTAssertFalse(hint.contains("Orionyx"), hint)
        XCTAssertLessThanOrEqual(hint.count, 400)
    }

    func testQueryLogAndReviewUseTaskScopeAndKeepSecretsOut() async throws {
        let vault = try V()
        try vault.write("company/hubs/company-lab.md", V.note(
            id: V.ulid(1), title: "Company lab", kind: "hub", scope: "project:company-lab", body: "Project state."
        ))
        try vault.write("notes/telescope.md", V.note(id: V.ulid(2), title: "Telescope guide", body: "Use an eyepiece."))
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        let miss = "unlisted rotorprobe"
        _ = try await call(server, "memory.search", ["query": .string(miss)])
        _ = try await call(server, "memory.context", ["task": .string(miss)])
        _ = try await call(server, "memory.search", ["query": .string("telescope rotorprobe")])
        _ = try await call(server, "memory.search", ["query": .string("telescope")])
        let confidentialQuery = "confidential rotorprobe"
        _ = try await call(server, "memory.search", ["query": .string(confidentialQuery), "scope": .string("company")])
        _ = try await call(server, "memory.context", [
            "task": .string(confidentialQuery), "cwd": .string("/Users/example/work/company-lab")
        ])
        let longQuery = String(repeating: "q", count: 220)
        _ = try await call(server, "memory.search", ["query": .string(longQuery)])
        let fakeSecret = "ghp_" + String(repeating: "1", count: 36)
        _ = try await call(server, "memory.search", ["query": .string(longQuery + " " + fakeSecret)])
        _ = try await call(server, "memory.context")

        let review = try await call(server, "memory.review")
        let publicText = text(review)
        XCTAssertTrue(publicText.contains("[query-miss] \(miss) · 2 time(s) · zero 2 · weak 0"), publicText)
        XCTAssertTrue(publicText.contains("[query-miss] telescope rotorprobe · 1 time(s) · zero 0 · weak 1"), publicText)
        XCTAssertTrue(publicText.contains("query-miss: find the note that should have matched, then use memory.tag"), publicText)
        XCTAssertFalse(publicText.contains(confidentialQuery), publicText)
        XCTAssertFalse(publicText.contains(fakeSecret), publicText)
        let company = try await call(server, "memory.review", ["scope": .string("company")])
        XCTAssertTrue(text(company).contains("\(confidentialQuery) · 2 time(s)"), text(company))
        XCTAssertFalse(text(company).contains(miss), text(company))
        let ordinary = await engine.review()
        XCTAssertNil(ordinary.counts["query-miss"])

        let db = try XCTUnwrap(TimelineSQLite(url: vault.sidecar.appendingPathComponent("usage.sqlite3")))
        defer { db.close() }
        let statement = try XCTUnwrap(db.prepare("SELECT tool, query, scope, domain, grade, hit_ids, client FROM query_log ORDER BY id"))
        defer { sqlite3_finalize(statement) }
        var rows: [[String?]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((0..<7).map { db.columnText(statement, Int32($0)) })
        }
        XCTAssertEqual(rows.count, 8)
        guard rows.count == 8 else { return }
        XCTAssertEqual(rows[0], ["memory.search", miss, nil, "", "zero", "[]", "fixture-client"])
        XCTAssertEqual(rows[1][0], "memory.context")
        XCTAssertEqual(rows[2][4], "weak")
        XCTAssertEqual(rows[3][4], "ok")
        XCTAssertEqual(rows[3][5], "[\"\(V.ulid(2))\"]")
        XCTAssertEqual(rows[4][2], "company")
        XCTAssertEqual(rows[5][3], "company")
        XCTAssertEqual(rows[6][1]?.count, 200)
        XCTAssertNil(rows[7][1])
    }

    func testReadNeedsAnExplicitDomainAndResolvesBasenameWithinIt() async throws {
        let vault = try V()
        try vault.write("company/notes/private.md", V.note(
            id: V.ulid(1), title: "Private fixture", scope: "company", body: "Segregated test content."
        ))
        try vault.write("notes/common.md", "# Public fixture\n\nPublic test content.")
        try vault.write("company/notes/common.md", "# Company fixture\n\nOther segregated content.")
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        for scope in [nil, "global", "-company"] as [String?] {
            var arguments: [String: MCPJSON] = ["id": .string(V.ulid(1))]
            if let scope { arguments["scope"] = .string(scope) }
            let refused = try await call(server, "memory.read", arguments)
            XCTAssertTrue(T.isError(refused), text(refused))
            XCTAssertTrue(text(refused).contains("scope: \"company\""), text(refused))
            XCTAssertFalse(text(refused).contains("Segregated test content."), text(refused))
        }
        let admitted = try await call(server, "memory.read", ["id": .string(V.ulid(1)), "scope": .string("company")])
        XCTAssertFalse(T.isError(admitted), text(admitted))
        XCTAssertTrue(text(admitted).contains("Segregated test content."), text(admitted))
        let publicNote = try await call(server, "memory.read", ["id": .string("common")])
        XCTAssertTrue(text(publicNote).contains("Public test content."), text(publicNote))
        let companyNote = try await call(server, "memory.read", ["id": .string("common"), "scope": .string("company")])
        XCTAssertTrue(text(companyNote).contains("Other segregated content."), text(companyNote))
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
