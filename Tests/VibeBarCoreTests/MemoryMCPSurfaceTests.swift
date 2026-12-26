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
        XCTAssertEqual(MemoryMCPSurface.toolNames.count, 12)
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
        let instructions = try XCTUnwrap(boundInit["result"]?["instructions"]?.stringValue)
        XCTAssertTrue(instructions.hasPrefix("Shared memory: call memory.context once"))
        XCTAssertTrue(instructions.contains("Call memory.save in the same turn when the user states a lasting preference or fact"))
        XCTAssertTrue(instructions.contains("Use memory.correction for task-only corrections and reassess them in memory.wrapup"))
        XCTAssertTrue(MemoryMCPSurface.correction.description.contains("Call memory.save in the same turn"))
        XCTAssertTrue(MemoryMCPSurface.correction.description.contains("task-only corrections and reassess them in memory.wrapup"))
        XCTAssertTrue(instructions.contains("first call memory.context again"))
        XCTAssertTrue(MemoryMCPSurface.context.description.contains("compacted summary"))
        XCTAssertTrue(MemoryMCPSurface.context.description.contains("earlier conversations in the same client"))
        XCTAssertTrue(MemoryMCPSurface.context.description.contains("memory.correction with withdraw"))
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
        XCTAssertTrue(searchText.contains("## Excerpts"), searchText)
        XCTAssertFalse(searchText.contains("obsidian://"), searchText)
        XCTAssertNil(search["result"]?["structuredContent"])

        let json = try T.decode(await server.handle(line: T.call(id: 4, tool: "memory.search", arguments: .object(["query": .string("socket"), "format": .string("json")]))))
        let items = try XCTUnwrap(T.structured(json)["items"]?.arrayValue)
        let id = try XCTUnwrap(items.first?["id"]?.stringValue)
        XCTAssertEqual(items.first?["trust"]?.stringValue, "[verified 2026-11-30]")
        XCTAssertTrue(items.first?["link"]?.stringValue?.hasPrefix("obsidian://open?vault=\(vault.vaultID)&file=") == true)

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

    func testWrapupUsesSaveRulesAndLeavesVaultAndIndexUnchanged() async throws {
        let vault = try V()
        try vault.write("notes/routing.md", V.note(
            id: V.ulid(1), title: "Relay routing", scope: "project:orbit", body: "Relay routing is enabled."
        ))
        try vault.write("company/notes/routing.md", V.note(
            id: V.ulid(2), title: "Private routing", scope: "project:orbit", body: "Relay routing is disabled."
        ))
        try vault.write("notes/document-preference.md", V.note(
            id: V.ulid(3), title: "默认创建在线文档并放到个人文档库", kind: "preference",
            body: "遇到交付文档的请求，先建在线版本，保存到自己的文档库。"
        ))
        try vault.write("company/notes/document-preference.md", V.note(
            id: V.ulid(4), title: "请默认创建在线文档，放到个人文档库", kind: "preference",
            body: "Company-only fixture."
        ))
        // A configured judge that calls everything a conflict must not be
        // used by this read-only, local preflight.
        let engine = try vault.engine(judge: ScriptedJudge(relation: .contradicts))
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: false))
        let server = server(box)
        func snapshot(_ url: URL) throws -> [String: Data] {
            var contents: [String: Data] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
                let file = url.appendingPathComponent(path)
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                   !path.hasSuffix("-shm") {
                    contents[path] = try Data(contentsOf: file)
                }
            }
            return contents
        }
        // Usage database startup creates its query-log schema asynchronously.
        // Drain its queue before comparing the sidecar's bytes.
        _ = await engine.usageCounts()
        let beforeVault = try snapshot(vault.root)
        let beforeIndex = try snapshot(vault.sidecar)
        let syntheticCredential = "ghp_" + String(repeating: "X", count: 36)
        let response = try await call(server, "memory.wrapup", [
            "points": .array([
                .string("Relay routing is enabled."),
                .string("The glossary describes local typography."),
                .string("Relay routing is disabled."),
                .string(syntheticCredential),
                .string("请默认创建在线文档，放到个人文档库")
            ]),
            "project": .string("orbit"),
            "format": .string("json")
        ])
        XCTAssertFalse(T.isError(response), text(response))
        let entries = try XCTUnwrap(T.structured(response)["entries"]?.arrayValue)
        XCTAssertEqual(entries.compactMap { $0["outcome"]?.stringValue }, ["already-known", "new", "conflict", "credential", "possibly-known"])
        XCTAssertEqual(entries[0]["id"]?.stringValue, V.ulid(1))
        XCTAssertEqual(entries[0]["title"]?.stringValue, "Relay routing")
        XCTAssertEqual(entries[1]["next"]?.stringValue, "memory.save")
        XCTAssertEqual(entries[2]["id"]?.stringValue, V.ulid(1))
        XCTAssertTrue(entries[2]["next"]?.stringValue?.hasPrefix("memory.supersede " + V.ulid(1)) ?? false)
        XCTAssertFalse(text(response).contains(syntheticCredential))
        XCTAssertFalse(text(response).contains("Private routing"))

        XCTAssertEqual(entries[0]["related"]?.arrayValue, [])
        XCTAssertEqual(entries[2]["title"]?.stringValue, "Relay routing")
        XCTAssertEqual(entries[2]["related"]?.arrayValue, [])
        XCTAssertEqual(entries[3]["related"]?.arrayValue, [])
        let related = try XCTUnwrap(entries[4]["related"]?.arrayValue)
        XCTAssertEqual(related.compactMap { $0["id"]?.stringValue }, [V.ulid(3)])
        XCTAssertEqual(related.first?["title"]?.stringValue, "默认创建在线文档并放到个人文档库")
        let compare = try await call(server, "memory.wrapup", [
            "points": .array([.string("请默认创建在线文档，放到个人文档库")]),
            "project": .string("orbit")
        ])
        XCTAssertTrue(text(compare).contains("Possibly already recorded"), text(compare))
        XCTAssertTrue(text(compare).contains("memory.read"), text(compare))
        XCTAssertTrue(text(compare).contains("memory.supersede"), text(compare))
        XCTAssertTrue(text(compare).contains(V.ulid(3)), text(compare))

        let company = try await call(server, "memory.wrapup", [
            "points": .array([.string("Relay routing is disabled.")]),
            "project": .string("orbit"), "scope": .string("company")
        ])
        XCTAssertTrue(text(company).contains("Private routing"), text(company))
        for points in [[], Array(repeating: MCPJSON.string("a"), count: 13), [.string(String(repeating: "a", count: 401))]] {
            let invalid = try await call(server, "memory.wrapup", ["points": .array(points), "project": .string("orbit")])
            XCTAssertNotNil(invalid["error"])
        }
        let malformed: [MCPJSON] = [.string("point"), .array([.string("point"), .int(7)])]
        for value in malformed {
            let invalid = try await call(server, "memory.wrapup", ["points": value, "project": .string("orbit")])
            XCTAssertNotNil(invalid["error"])
        }
        let missingProject = try await call(server, "memory.wrapup", ["points": .array([.string("point")])])
        XCTAssertNotNil(missingProject["error"])
        // Include any usage writes the calls might have enqueued.
        _ = await engine.usageCounts()
        XCTAssertEqual(try snapshot(vault.root), beforeVault)
        XCTAssertEqual(try snapshot(vault.sidecar), beforeIndex)
    }

    func testWrapupRequiresExactNormalizationBeforeItSkipsSaving() async throws {
        let vault = try V()
        let original = "The production relay service health check timeout for all incoming requests is configured to 30 seconds."
        let changedNumber = original.replacingOccurrences(of: "30 seconds", with: "60 seconds")
        let changedPolarity = original.replacingOccurrences(of: "is configured", with: "is not configured")
        XCTAssertTrue(MemoryRuleJudge.isSameFact(original, changedNumber), "fixture is a fuzzy match")
        XCTAssertTrue(MemoryRuleJudge.isSameFact(original, changedPolarity), "fixture is a fuzzy match")
        try vault.write("notes/timeout.md", V.note(
            id: V.ulid(1), title: "Relay timeout", scope: "project:orbit", body: original
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: false))
        let server = server(box)
        let response = try await call(server, "memory.wrapup", [
            "project": .string("orbit"), "format": .string("json"),
            "points": .array([
                .string(changedNumber), .string(changedPolarity), .string(original),
                .string("  " + original.uppercased().replacingOccurrences(of: " ", with: "   ").dropLast() + "!  ")
            ])
        ])
        let entries = try XCTUnwrap(T.structured(response)["entries"]?.arrayValue)
        XCTAssertEqual(entries.compactMap { $0["outcome"]?.stringValue }, ["possibly-known", "possibly-known", "already-known", "already-known"])
        for entry in entries.prefix(2) {
            XCTAssertEqual(entry["related"]?.arrayValue?.compactMap { $0["id"]?.stringValue }, [V.ulid(1)])
            XCTAssertTrue(entry["next"]?.stringValue?.contains("memory.read") == true)
            XCTAssertTrue(entry["next"]?.stringValue?.contains("memory.supersede") == true)
        }
        XCTAssertEqual(entries.suffix(2).compactMap { $0["id"]?.stringValue }, [V.ulid(1), V.ulid(1)])
    }

    func testWrapupNormalizesNegatedToggleStatesInEnglishAndChinese() async throws {
        let vault = try V()
        try vault.write("notes/relay.md", V.note(
            id: V.ulid(1), title: "Relay state", scope: "project:orbit", body: "The example relay is disabled."
        ))
        try vault.write("notes/mode.md", V.note(
            id: V.ulid(2), title: "示例模式", scope: "project:orbit", body: "示例模式已禁用。"
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let result = try await engine.wrapup(points: [
            "The example relay is not disabled.", "示例模式未禁用。", "示例模式没有禁用。",
            "The example relay is not enabled."
        ], cwd: nil, project: "orbit", scope: nil)
        XCTAssertEqual(result.entries.map(\.outcome), [.conflict, .conflict, .conflict, .possiblyKnown])
        XCTAssertEqual(result.entries.prefix(3).compactMap(\.id), [V.ulid(1), V.ulid(2), V.ulid(2)])
        XCTAssertEqual(result.entries.last?.related.map(\.id), [V.ulid(1)])
    }

    func testWrapupKeepsPointsIndependentAndUsesCurrentInDomainEvidence() async throws {
        let vault = try V(config: #"{"format":2,"restricted":["company","lab"],"cold":["archive"]}"#)
        try vault.write("company/hubs/orbit.md", V.note(
            id: V.ulid(1), title: "Orbit", kind: "hub", body: "# Orbit"
        ))
        try vault.write("hubs/compass.md", V.note(
            id: V.ulid(2), title: "Compass", kind: "hub", body: "# Compass\n\nTorque calibration procedure."
        ))
        try vault.write("archive/notes/sprocket.md", V.note(
            id: V.ulid(3), title: "Sprocket vibration threshold", body: "The threshold is one."
        ))
        try vault.write("notes/public.md", V.note(
            id: V.ulid(4), title: "Default paper size", scope: "project:orbit",
            body: "Choose the default setting on the printer."
        ))
        try vault.write("company/notes/private.md", V.note(
            id: V.ulid(5), title: "Default paper size for labels", scope: "project:orbit",
            body: "The label printer uses a different default."
        ))
        try vault.write("lab/hubs/internal.md", V.note(
            id: V.ulid(6), title: "Internal", kind: "hub", body: "# Internal"
        ))
        try vault.write("notes/dotted.md", V.note(
            id: V.ulid(7), title: "Version fixture", body: "v2.0 is enabled."
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: false))
        let server = server(box)
        let result = try await call(server, "memory.wrapup", [
            "cwd": .string("/Users/example/projects/orbit"), "format": .string("json"),
            "points": .array([
                .string("Compass version tags arrive in timestamp order"),
                .string("Use the sprocket vibration threshold for this request"),
                .string("Check the default paper size for labels"),
                .string("Link the internal page [[lab/hubs/internal]]"),
                .string("Nobody has written the glossary"),
                .string("Compass torque calibration")
            ])
        ])
        let entries = try XCTUnwrap(T.structured(result)["entries"]?.arrayValue)
        XCTAssertEqual(entries.compactMap { $0["outcome"]?.stringValue }, ["new", "new", "possibly-known", "error", "new", "possibly-known"])
        XCTAssertEqual(entries[5]["related"]?.arrayValue?.first?["id"]?.stringValue, V.ulid(2))
        let related = try XCTUnwrap(entries[2]["related"]?.arrayValue)
        XCTAssertEqual(Set(related.compactMap { $0["id"]?.stringValue }), [V.ulid(4), V.ulid(5)])
        let overridden = try await call(server, "memory.wrapup", [
            "project": .string("orbit"), "scope": .string("global"),
            "points": .array([.string("Check the default paper size for labels")]), "format": .string("json")
        ])
        let scoped = try XCTUnwrap(T.structured(overridden)["entries"]?.arrayValue?.first)
        XCTAssertEqual(scoped["related"]?.arrayValue?.compactMap { $0["id"]?.stringValue }, [V.ulid(4)])
        let dotted = try await call(server, "memory.wrapup", [
            "cwd": .string("/Users/example/projects/public"), "points": .array([.string("v2.0 is disabled.")])
        ])
        XCTAssertTrue(text(dotted).contains("Conflicts with Version fixture"), text(dotted))
    }

    func testReviewMissingAliasesIsToolOnlyAndFollowsQueryMisses() async throws {
        let vault = try V()
        func note(
            _ path: String, _ id: Int, _ kind: String, status: String = "active",
            updated: String = "2026-11-01T09:00:00+08:00", aliases: Bool = false
        ) throws {
            let original = V.note(
                id: V.ulid(id), title: "Fixture \(id)", kind: kind, status: status,
                extra: aliases ? ["aliases: [Other name]"] : [], body: "Enough fixture content."
            )
            try vault.write(path, original.replacingOccurrences(
                of: "updated: 2026-11-01T09:00:00+08:00", with: "updated: \(updated)"
            ))
        }
        try note("hubs/example.md", 1, "hub")
        try note("notes/older.md", 2, "runbook")
        try note("notes/newer.md", 3, "runbook", updated: "2026-11-19T09:00:00+08:00")
        try note("notes/capability.md", 4, "capability")
        try note("notes/decision.md", 5, "decision")
        try note("notes/preference.md", 6, "preference")
        try note("notes/retired.md", 7, "runbook", status: "archived")
        try note("notes/named.md", 8, "runbook", aliases: true)
        try note("archive/notes/cold.md", 9, "hub")
        try note("company/notes/private.md", 10, "runbook")
        for id in 11...40 {
            try note("notes/preference-\(id).md", id, "preference")
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let queue = await engine.review(limit: 200)
        XCTAssertNil(queue.counts["missing-alias"])
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: false))
        let server = server(box)
        _ = try await call(server, "memory.search", ["query": .string("nonexistent marigold")])
        let response = try await call(server, "memory.review", [
            "limit": .int(200), "format": .string("json")
        ])
        let output = try T.structured(response)
        let entries = try XCTUnwrap(output["entries"]?.arrayValue)
        let allCategories = entries.compactMap { $0["category"]?.stringValue }
        let firstMissing = try XCTUnwrap(allCategories.firstIndex(of: "missing-alias"))
        XCTAssertLessThan(try XCTUnwrap(allCategories.firstIndex(of: "query-miss")), firstMissing)
        let missing = entries.filter { $0["category"]?.stringValue == "missing-alias" }.compactMap { $0["id"]?.stringValue }
        XCTAssertEqual(missing.count, 30)
        XCTAssertEqual(Array(missing.prefix(5)), [1, 3, 2, 4, 5].map(V.ulid))
        XCTAssertTrue(Set(missing).isDisjoint(with: Set([7, 8, 9, 10].map(V.ulid))))
        XCTAssertTrue(output["next"]?["missing-alias"]?.stringValue?.contains("memory.tag with addAliases") ?? false)
        let company = try await call(server, "memory.review", ["scope": .string("company"), "format": .string("json")])
        let companyEntries = try T.structured(company)["entries"]?.arrayValue ?? []
        let companyMissing = companyEntries.filter { $0["category"]?.stringValue == "missing-alias" }
        XCTAssertEqual(companyMissing.compactMap { $0["id"]?.stringValue }, [V.ulid(10)])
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

    func testMCPArchiveFallbackUsesItsOwnScoreFloor() async throws {
        let vault = try V()
        try vault.write("notes/warm.md", V.note(
            id: V.ulid(1), title: "Gyrocoil", extra: ["pinned: true"], body: "Current testing procedure."
        ))
        try vault.write("archive/cold.md", V.note(
            id: V.ulid(2), title: "Bench procedure", body: "The gyrocoil was tested after assembly."
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        let response = try await call(server, "memory.search", ["query": .string("gyrocoil"), "format": .string("json")])
        let items = try XCTUnwrap(T.structured(response)["items"]?.arrayValue)
        XCTAssertEqual(items.compactMap { $0["id"]?.stringValue }, [V.ulid(1), V.ulid(2)])
        XCTAssertTrue(items.last?["flags"]?.arrayValue?.contains(.string("archive")) == true)
        let warmScore = try XCTUnwrap(items.first?["score"]?.doubleValue)
        let coldScore = try XCTUnwrap(items.last?["score"]?.doubleValue)
        XCTAssertLessThan(coldScore, warmScore * MemoryRetrievalOptions.relativeScoreFloor)
        let answer = try await call(server, "memory.search", ["query": .string("gyrocoil")])
        XCTAssertTrue(text(answer).contains("id \(V.ulid(2))"), text(answer))
    }

    func testMCPZeroListsOnlyFiveWeakHeadlinesAndRecordsNoHits() async throws {
        let vault = try V()
        for i in 1...24 {
            try vault.write("notes/atlas-\(i).md", V.note(
                id: V.ulid(i), title: "Atlas index \(i)", body: "Unrelated excerpt sentinel."
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        let response = try await call(server, "memory.search", ["query": .string("atlas"), "format": .string("json")])
        let result = try T.structured(response)
        let weak = try XCTUnwrap(result["weakCandidates"]?.arrayValue)
        XCTAssertEqual(weak.count, 5)
        XCTAssertTrue(weak.allSatisfy { $0["text"] == .string("") && $0["flags"]?.arrayValue?.contains(.string("headline")) == true })
        XCTAssertEqual(result["items"]?.arrayValue, [])
        XCTAssertEqual(result["omitted"], .int(0))

        let formatted = try await call(server, "memory.search", ["query": .string("atlas")])
        let output = text(formatted)
        let weakRange = try XCTUnwrap(output.range(of: "## Weak matches (below the relevance floor)"))
        XCTAssertTrue(output[weakRange.upperBound...].contains("Try another name"), output)
        XCTAssertFalse(output.contains("excerpt sentinel"), output)
        XCTAssertFalse(output.contains("## Excerpts"), output)
        let counts = await engine.usageCounts()
        XCTAssertTrue(counts.isEmpty)

        let db = try XCTUnwrap(TimelineSQLite(url: vault.sidecar.appendingPathComponent("usage.sqlite3")))
        defer { db.close() }
        let statement = try XCTUnwrap(db.prepare("SELECT grade, hit_ids FROM query_log LIMIT 1"))
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(db.columnText(statement, 0), "zero")
        XCTAssertEqual(db.columnText(statement, 1), "[]")
    }

    func testTightSearchBudgetKeepsFirstIDAndOnlyExpandedTextCounts() async throws {
        let vault = try V()
        let title = "Gyrocoil setup " + String(repeating: "Long title details ", count: 22) + "ending"
        try vault.write("notes/gyrocoil.md", V.note(id: V.ulid(1), title: title, kind: "runbook",
                                                  body: "Calibrate the gyrocoil against the reference weight."))
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)

        let query: [String: MCPJSON] = ["query": .string("gyrocoil"), "maxChars": .int(200)]
        let compact = try await call(server, "memory.search", query)
        XCTAssertTrue(text(compact).hasPrefix("[1] Gyrocoil setup "), text(compact))
        XCTAssertTrue(text(compact).contains("…"), text(compact))
        XCTAssertTrue(text(compact).contains("id \(V.ulid(1))"), text(compact))
        XCTAssertFalse(text(compact).contains("## Excerpts"), text(compact))
        XCTAssertLessThanOrEqual(text(compact).count, 200)
        let json = try await call(server, "memory.search", query.merging(["format": .string("json")]) { _, new in new })
        let item = try XCTUnwrap(T.structured(json)["items"]?.arrayValue?.first)
        XCTAssertEqual(item["title"]?.stringValue, title)
        let before = await engine.usageCounts()
        XCTAssertTrue(before.isEmpty)
        let expanded = try await call(server, "memory.search", ["query": .string("gyrocoil")])
        XCTAssertTrue(text(expanded).contains("Calibrate the gyrocoil"), text(expanded))
        let after = await engine.usageCounts()
        XCTAssertEqual(after[V.ulid(1)], 1)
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
        let oversized = String(repeating: "q", count: 60)
        let long = try await call(server, "memory.search", [
            "query": .string(oversized + " Orionex"), "format": .string("json")
        ])
        let longHint = try XCTUnwrap(T.structured(long)["retryHint"]?.stringValue)
        XCTAssertTrue(longHint.contains("Terms absent from the searched index: orionex"), longHint)
        XCTAssertFalse(longHint.contains(String(oversized.prefix(10))), longHint)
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
        _ = try await call(server, "memory.search", ["query": .string("  \(miss)\n")])
        _ = try await call(server, "memory.context", ["task": .string("\n\(miss)  ")])
        _ = try await call(server, "memory.search", ["query": .string("telescope rotorprobe")])
        _ = try await call(server, "memory.search", ["query": .string("telescope")])
        let confidentialQuery = "confidential rotorprobe"
        _ = try await call(server, "memory.search", ["query": .string(confidentialQuery), "scope": .string("\n company \t")])
        _ = try await call(server, "memory.context", [
            "task": .string(confidentialQuery), "cwd": .string("/Users/example/work/company-lab")
        ])
        let longQuery = String(repeating: "q", count: 220)
        _ = try await call(server, "memory.search", ["query": .string(longQuery), "scope": .string(" \n\t")])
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
        XCTAssertEqual(rows[1][1], miss)
        XCTAssertEqual(rows[2][4], "weak")
        XCTAssertEqual(rows[3][4], "ok")
        XCTAssertEqual(rows[3][5], "[\"\(V.ulid(2))\"]")
        XCTAssertEqual(rows[4][2], "company")
        XCTAssertEqual(rows[5][3], "company")
        XCTAssertEqual(rows[6][1]?.count, 200)
        XCTAssertNil(rows[6][2])
        XCTAssertNil(rows[7][1])
    }

    func testRetiredCompanyHubsKeepContextQueriesInTheirDomain() async throws {
        let vault = try V()
        for (offset, status) in ["archived", "superseded"].enumerated() {
            try vault.write("company/hubs/\(status)-lab.md", V.note(
                id: V.ulid(offset + 1), title: "Company \(status) lab", kind: "hub", status: status,
                scope: "project:\(status)-lab", body: "Company project state."
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        for status in ["archived", "superseded"] {
            let cwd = "/Users/example/work/\(status)-lab"
            let task = "private \(status) rotorprobe"
            let reference = await engine.context(cwd: nil, task: task)
            let scoped = try await call(server, "memory.context", [
                "task": .string(task), "cwd": .string(cwd), "format": .string("json")
            ])
            XCTAssertEqual(try T.structured(scoped), try MCPJSON.encoding(reference))
        }

        let company = try await call(server, "memory.review", ["scope": .string("company")])
        let publicReview = try await call(server, "memory.review")
        for status in ["archived", "superseded"] {
            let once = "private \(status) rotorprobe · 1 time(s) · zero 1"
            XCTAssertTrue(text(company).contains(once), text(company))
            XCTAssertFalse(text(publicReview).contains("private \(status) rotorprobe"), text(publicReview))
        }
    }

    func testQueryMissesFollowWeaklyLinkedAndAreCappedInRecentOrder() async throws {
        let vault = try V()
        try vault.write("notes/untagged.md", V.note(id: V.ulid(1), title: "Untagged fixture", body: "Example text."))
        let engine = try vault.engine()
        await engine.reconcile()
        let box = Box()
        box.availability = .ready(engine, MemoryMCPPolicy(allowWriteTools: true))
        let server = server(box)
        let sidecarUsage = await engine.usage
        let usage = try XCTUnwrap(sidecarUsage)
        let now = V.fixedNow
        func log(_ query: String, secondsAgo: TimeInterval = 0) {
            usage.record(MemoryQueryEvent(
                date: now.addingTimeInterval(-secondsAgo), tool: .search, query: query, scope: nil, domain: nil,
                grade: .zero, ids: [], client: "test"
            ))
        }
        log("newest")
        for i in 0..<11 { log("miss \(i)", secondsAgo: 60) }
        log("older but inserted last", secondsAgo: 120)
        let review = try await call(server, "memory.review", ["format": .string("json")])
        let entries = try XCTUnwrap(T.structured(review)["entries"]?.arrayValue)
        XCTAssertEqual(entries.first?["category"]?.stringValue, "weakly-linked")
        let misses = entries.filter { $0["category"]?.stringValue == "query-miss" }
        XCTAssertEqual(misses.compactMap { $0["title"]?.stringValue }, ["newest"] + (2...10).reversed().map { "miss \($0)" })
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
            let missing = try await call(server, "memory.read", ["id": .string(V.ulid(2))])
            XCTAssertEqual(text(refused).replacingOccurrences(of: V.ulid(1), with: V.ulid(2)), text(missing))
            XCTAssertTrue(text(refused).contains("name that domain in 'scope'"), text(refused))
            XCTAssertFalse(text(refused).contains("company"), text(refused))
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
