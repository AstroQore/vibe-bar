import XCTest
@testable import VibeBarCore

/// Antigravity's extra rule files, Gemini CLI's explicit transport, and
/// environment-variable references carried between agents. Temporary homes
/// and synthetic names only; no variable's value is ever involved.
final class AgentLibraryDeliveryTests: XCTestCase {
    var home: URL!
    var service: AgentLibraryService!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("VibeBarAgentDelivery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        service = try AgentLibraryService(homeDirectory: home)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }
    func write(_ path: String, _ text: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func text(_ path: String) throws -> String { try String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }
    func exists(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(path).path)) != nil
    }
    func destination(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: home.appendingPathComponent(path).path)
    }
    func link(_ path: String, to destination: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
    }
    func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    func revision(_ target: AgentLibraryTarget) async throws -> String {
        let files = await service.mcpInventory().files
        return try XCTUnwrap(files.first { $0.target == target }?.revision)
    }
    func gemini() async throws -> AgentInstructionSummary {
        let rows = await service.instructionInventory()
        return try XCTUnwrap(rows.first { $0.id == "gemini" })
    }
    func server(_ path: String, _ name: String) throws -> [String: AgentLibraryValue] {
        let root = try JSONDecoder().decode([String: AgentLibraryValue].self, from: Data(text(path).utf8))
        return try XCTUnwrap(root["mcpServers"]?.object?[name]?.object)
    }
    func definition(_ target: AgentLibraryTarget, _ name: String) async throws -> AgentMCPDefinition {
        try await service.readMCPDefinition(target: target, name: name, expectedRevision: revision(target)).definition
    }
    /// What the Library's form shows: native spellings.
    func editable(_ target: AgentLibraryTarget, _ name: String) async throws -> AgentMCPDefinition {
        try await service.readMCPDefinitionForEditing(target: target, name: name, expectedRevision: revision(target)).definition
    }

    static let aliases = [".gemini/config/GEMINI.md", ".gemini/config/AGENTS.md"]
    var canonicalPath: String { home.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent(".agents/AGENTS.md").path }

    // MARK: - 1. Antigravity's rule files

    func testSharingGeminiAlsoLinksAntigravitysOwnRuleFilesToTheSameFile() async throws {
        try write(".agents/AGENTS.md", "shared rules\n")
        try mkdir(".gemini/config")
        let result = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        XCTAssertTrue(result.problems.isEmpty, "\(result.problems.map(\.code))")
        XCTAssertEqual(Set(result.changed), [.gemini, .antigravity])
        // Three locations, one physical file: every one is a link to it.
        for path in [".gemini/GEMINI.md"] + Self.aliases {
            XCTAssertEqual(destination(path), canonicalPath, path)
            XCTAssertEqual(try text(path), "shared rules\n")
        }
        let row = try await gemini()
        XCTAssertEqual(row.aliases.map(\.target), [.antigravity, .antigravity])
        XCTAssertTrue(row.aliases.allSatisfy { $0.sharesCanonical && $0.projectionOwned && !$0.conflict })
        // Still one instruction row and switch for both agents.
        let states = AgentLibraryShareState.instructionStates(await service.instructionInventory())
        XCTAssertNil(states[.antigravity])
        XCTAssertEqual(states[.gemini], .shared(managed: true))

        // Withdrawing removes exactly what Vibe Bar created.
        _ = try await service.removeInstructionProjection(target: .gemini, expectedRevision: row.revision)
        for path in [".gemini/GEMINI.md"] + Self.aliases { XCTAssertFalse(exists(path), path) }
        XCTAssertTrue(exists(".gemini/config"))
        XCTAssertEqual(try text(".agents/AGENTS.md"), "shared rules\n")
    }

    func testMissingConfigFolderIsNotCreated() async throws {
        try write(".agents/AGENTS.md", "rules")
        let result = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        XCTAssertEqual(result.changed, [.gemini])
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertFalse(exists(".gemini/config"))
        // Installing Antigravity later: the next reconcile adds the links.
        try mkdir(".gemini/config")
        let reconciled = await service.reconcileDeliveries()
        XCTAssertEqual(reconciled.changed, [.antigravity])
        for path in Self.aliases { XCTAssertEqual(destination(path), canonicalPath) }
        let again = await service.reconcileDeliveries()
        XCTAssertTrue(again.changed.isEmpty && again.problems.isEmpty && again.backups.isEmpty)
    }

    func testUsersOwnFilesAndLinksAreLeftAndReported() async throws {
        try write(".agents/AGENTS.md", "rules")
        try write(".gemini/config/GEMINI.md", "my own antigravity rules")
        try write("elsewhere.md", "other")
        try link(".gemini/config/AGENTS.md", to: "../../.claude/CLAUDE.md")
        try write(".claude/CLAUDE.md", "claude rules")
        let result = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        XCTAssertEqual(result.changed, [.gemini])
        XCTAssertEqual(result.problems.map(\.target), [.antigravity, .antigravity])
        XCTAssertEqual(Set(result.problems.map(\.code)), [AgentLibraryError.sameNameConflict.code])
        XCTAssertEqual(try text(".gemini/config/GEMINI.md"), "my own antigravity rules")
        XCTAssertEqual(destination(".gemini/config/AGENTS.md"), "../../.claude/CLAUDE.md")
        let row = try await gemini()
        XCTAssertTrue(row.aliases.allSatisfy { $0.conflict && !$0.projectionOwned })
        // Withdrawing the host never touches them.
        _ = try await service.removeInstructionProjection(target: .gemini, expectedRevision: row.revision)
        XCTAssertEqual(try text(".gemini/config/GEMINI.md"), "my own antigravity rules")
        XCTAssertEqual(destination(".gemini/config/AGENTS.md"), "../../.claude/CLAUDE.md")
    }

    func testARegularCopyOfTheSharedTextBecomesALinkAndComesBackOnWithdrawal() async throws {
        try write(".agents/AGENTS.md", "rules")
        try write(".gemini/config/AGENTS.md", "rules")
        let result = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertEqual(destination(".gemini/config/AGENTS.md"), canonicalPath)
        let row = try await gemini()
        _ = try await service.removeInstructionProjection(target: .gemini, expectedRevision: row.revision)
        XCTAssertNil(destination(".gemini/config/AGENTS.md"))
        XCTAssertEqual(try text(".gemini/config/AGENTS.md"), "rules")
        XCTAssertFalse(exists(".gemini/config/GEMINI.md"))
    }

    func testExistingUserLinkedGeminiGetsAliasesWithoutSharingAgainAndTheyFollowIt() async throws {
        // As on a Mac where `~/.gemini/GEMINI.md` already links to the shared file.
        try write(".agents/AGENTS.md", "rules")
        try link(".gemini/GEMINI.md", to: "../.agents/AGENTS.md")
        try mkdir(".gemini/config")
        let result = await service.reconcileDeliveries()
        XCTAssertEqual(result.changed, [.antigravity])
        XCTAssertTrue(result.problems.isEmpty)
        for path in Self.aliases { XCTAssertEqual(try text(path), "rules") }
        // The user's own host link is untouched and still theirs.
        XCTAssertEqual(destination(".gemini/GEMINI.md"), "../.agents/AGENTS.md")
        let row = try await gemini()
        XCTAssertFalse(row.projectionOwned)
        XCTAssertTrue(row.aliases.allSatisfy(\.projectionOwned))
        // The user removes their host link: Vibe Bar's aliases go with it.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".gemini/GEMINI.md"))
        let withdrawn = await service.reconcileDeliveries()
        XCTAssertEqual(withdrawn.changed, [.antigravity])
        for path in Self.aliases { XCTAssertFalse(exists(path)) }
    }

    func testAModifiedAliasIsNeverRemovedAndARestoredOneIsTheUsers() async throws {
        try write(".agents/AGENTS.md", "rules")
        try mkdir(".gemini/config")
        let linked = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        let aliasBackup = try XCTUnwrap(linked.backups.first { $0.relativePath == ".gemini/config/AGENTS.md" })
        // The user re-points one link.
        try write("mine.md", "mine")
        try FileManager.default.removeItem(at: home.appendingPathComponent(".gemini/config/GEMINI.md"))
        try link(".gemini/config/GEMINI.md", to: "../../mine.md")
        let row = try await gemini()
        let removed = try await service.removeInstructionProjection(target: .gemini, expectedRevision: row.revision)
        XCTAssertEqual(removed.problems.map(\.code), [AgentLibraryError.projectionModified.code])
        XCTAssertEqual(destination(".gemini/config/GEMINI.md"), "../../mine.md")
        XCTAssertFalse(exists(".gemini/config/AGENTS.md"))
        // Restoring an alias from its backup hands that location back.
        _ = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        let revision = try XCTUnwrap(try AgentLibraryFiles(homeDirectory: home).snapshot(".gemini/config/AGENTS.md").revision)
        let restored = try await service.restoreBackup(id: aliasBackup.id, expectedRevision: revision)
        XCTAssertEqual(restored.changed, [.antigravity])
        let after = try await gemini()
        XCTAssertFalse(after.aliases.first { $0.path.hasSuffix("config/AGENTS.md") }?.projectionOwned ?? true)
    }

    func testManagedBlocksNeverReachTheAliases() async throws {
        // A regular `GEMINI.md`: the aliases are not touched, so a block
        // written there is loaded once.
        try write(".agents/AGENTS.md", "rules")
        try write(".gemini/GEMINI.md", "gemini only")
        try mkdir(".gemini/config")
        let rev = try await gemini().revision
        _ = try await service.upsertManagedBlock(file: .agent(.gemini), id: "note", content: "hello", expectedRevision: rev)
        _ = await service.reconcileDeliveries()
        for path in Self.aliases { XCTAssertFalse(exists(path)) }
        XCTAssertFalse(AgentInstructionFile.all.contains { $0.id == "antigravity" })
    }

    // MARK: - 2. Gemini CLI's explicit transport

    func testGeminiURLWithExplicitHTTPTypeIsStreamableHTTP() async throws {
        try write(".gemini/settings.json", #"""
        {"mcpServers":{
          "h":{"url":"https://example.invalid/h","type":"http"},
          "s":{"url":"https://example.invalid/s","type":"sse"},
          "plain":{"url":"https://example.invalid/p"},
          "odd":{"url":"https://example.invalid/o","type":"websocket"}}}
        """#)
        let rows = await service.mcpInventory().definitions
        func transport(_ name: String) -> AgentMCPTransport? { rows.first { $0.name == name }?.transport }
        XCTAssertEqual(transport("h"), .http)
        XCTAssertEqual(transport("s"), .sse)
        XCTAssertEqual(transport("plain"), .sse)
        XCTAssertEqual(transport("odd"), .unknown)
        // Shared out as HTTP, not SSE: Codex and Antigravity accept it.
        let shared = try await service.shareMCPDefinition(source: .gemini, name: "h", sourceRevision: revision(.gemini),
                                                          targets: [.codex: "missing", .claude: "missing", .antigravity: "missing"])
        XCTAssertTrue(shared.problems.isEmpty, "\(shared.problems.map(\.code))")
        XCTAssertEqual(try server(".claude.json", "h")["type"], .string("http"))
        XCTAssertTrue(try text(".codex/config.toml").contains("https://example.invalid/h"))
        // Edited in place, the user's `url` + `type` spelling stays.
        var edit = try await editable(.gemini, "h")
        edit.headers = ["X-Team": "synthetic"]
        _ = try await service.saveMCPDefinition(target: .gemini, definition: edit, expectedRevision: revision(.gemini),
                                                replaceExisting: true)
        let saved = try server(".gemini/settings.json", "h")
        XCTAssertEqual(saved["type"], .string("http"))
        XCTAssertEqual(saved["url"], .string("https://example.invalid/h"))
        XCTAssertNil(saved["httpUrl"])
        // A Claude HTTP server is still written to Gemini CLI as `httpUrl`.
        try write(".claude.json", #"{"mcpServers":{"c":{"type":"http","url":"https://example.invalid/c"}}}"#)
        _ = try await service.shareMCPDefinition(source: .claude, name: "c", sourceRevision: revision(.claude),
                                                 targets: [.gemini: revision(.gemini)])
        XCTAssertEqual(try server(".gemini/settings.json", "c")["httpUrl"], .string("https://example.invalid/c"))
    }

    // MARK: - 3. Environment-variable references

    static let claudeServers = #"""
    {"mcpServers":{
      "web":{"type":"http","url":"https://example.invalid/mcp",
             "headers":{"Authorization":"Bearer ${MY_TOKEN}","X-Static":"literal"}},
      "fs":{"command":"npx","args":["-y","fs"],"env":{"MY_TOKEN":"${MY_TOKEN}","PLAIN":"x"}}}}
    """#

    func shareFromClaude(_ name: String, to target: AgentLibraryTarget) async throws -> AgentLibraryMutationResult {
        try await service.shareMCPDefinition(source: .claude, name: name, sourceRevision: revision(.claude),
                                             targets: [target: revision(target)])
    }

    /// magpie TestEnvRefsPerAgent: each agent gets its own spelling, reads
    /// back as the neutral one, and is seen as the same definition.
    func testReferencesAreWrittenInEachAgentsOwnSpellingAndReadBackTheSame() async throws {
        try write(".claude.json", Self.claudeServers)
        for target in [AgentLibraryTarget.codex, .gemini, .cursor, .grok, .muse] {
            for name in ["web", "fs"] {
                let result = try await shareFromClaude(name, to: target)
                XCTAssertTrue(result.problems.isEmpty, "\(target) \(name): \(result.problems.map(\.code))")
            }
        }
        let codex = try text(".codex/config.toml")
        XCTAssertTrue(codex.contains(#""bearer_token_env_var" = "MY_TOKEN""#), codex)
        XCTAssertTrue(codex.contains(#""env_vars" = ["MY_TOKEN"]"#), codex)
        XCTAssertTrue(codex.contains("literal") && codex.contains(#""PLAIN" = "x""#), codex)
        XCTAssertFalse(codex.contains("${"), codex)
        for path in [".gemini/settings.json", ".config/muse/settings.json"] {
            XCTAssertEqual(try server(path, "fs")["env"]?.object?["MY_TOKEN"], .string("${MY_TOKEN}"), path)
        }
        XCTAssertEqual(try server(".gemini/settings.json", "web")["headers"]?.object?["Authorization"], .string("Bearer ${MY_TOKEN}"))
        let cursor = try text(".cursor/mcp.json")
        XCTAssertTrue(cursor.contains("Bearer ${env:MY_TOKEN}") && cursor.contains(#""MY_TOKEN" : "${env:MY_TOKEN}""#), cursor)
        XCTAssertFalse(cursor.contains("${MY_TOKEN}"), cursor)
        XCTAssertTrue(try text(".grok/config.toml").contains("Bearer ${MY_TOKEN}"))
        // Read back, every copy is the same definition as Claude's.
        let rows = await service.mcpInventory().definitions
        for name in ["web", "fs"] {
            let claude = try XCTUnwrap(rows.first { $0.target == .claude && $0.name == name })
            XCTAssertEqual(Set(claude.matchingTargets), [.codex, .gemini, .cursor, .grok, .muse], name)
        }
        let back = try await definition(.codex, "web")
        XCTAssertEqual(back.headers, ["Authorization": "Bearer ${MY_TOKEN}", "X-Static": "literal"])
        XCTAssertTrue(back.literalValues.isEmpty)
        // Sharing again changes nothing anywhere.
        let before = try [".codex/config.toml", ".cursor/mcp.json", ".gemini/settings.json"].map(text)
        for target in [AgentLibraryTarget.codex, .gemini, .cursor] {
            let again = try await shareFromClaude("web", to: target)
            XCTAssertEqual(again.unchanged, [target])
        }
        XCTAssertEqual(try [".codex/config.toml", ".cursor/mcp.json", ".gemini/settings.json"].map(text), before)
    }

    /// magpie TestEnvRefsLeftOut: agents that read no reference are refused
    /// with the reason; a server without one is shared as before.
    func testAgentsThatReadNoReferenceAreRefusedAndPlainServersAreNot() async throws {
        try write(".claude.json", #"""
        {"mcpServers":{
          "web":{"type":"http","url":"https://example.invalid/mcp","headers":{"Authorization":"Bearer ${MY_TOKEN}"}},
          "fs":{"command":"npx","args":[],"env":{"MY_TOKEN":"${MY_TOKEN}"}},
          "lit":{"command":"npx","args":[],"env":{"K":"V"}}}}
        """#)
        for target in [AgentLibraryTarget.antigravity, .mistralVibe] {
            for name in ["web", "fs"] {
                let result = try await shareFromClaude(name, to: target)
                XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.unsupportedReference.code], "\(target) \(name)")
            }
            let plain = try await shareFromClaude("lit", to: target)
            XCTAssertTrue(plain.problems.isEmpty, "\(target)")
        }
        XCTAssertFalse(try text(".gemini/config/mcp_config.json").contains("${"))
        XCTAssertFalse(try text(".vibe/config.toml").contains("${"))
        // The share switch shows it before anything is tried.
        let definitions = await service.mcpInventory().definitions
        let web = try XCTUnwrap(definitions.first { $0.target == .claude && $0.name == "web" })
        XCTAssertEqual(web.unsupportedTargets[.antigravity], AgentLibraryError.unsupportedReference.code)
        XCTAssertNil(web.unsupportedTargets[.codex])
    }

    func testShapesCodexAndCursorCannotCarryAreRefused() async throws {
        try write(".claude.json", #"""
        {"mcpServers":{
          "team":{"type":"http","url":"https://example.invalid/a","headers":{"X-Team":"team-${TEAM}"}},
          "other":{"command":"c","args":[],"env":{"TOKEN":"${OTHER}"}},
          "mixed":{"command":"c","args":[],"env":{"TOKEN":"x${TOKEN}"}},
          "whole":{"type":"http","url":"https://example.invalid/b","headers":{"X-Key":"${KEY}"}},
          "fallback":{"command":"c","args":[],"env":{"TOKEN":"${TOKEN:-none}"}}}}
        """#)
        for name in ["team", "other", "mixed", "fallback"] {
            let result = try await shareFromClaude(name, to: .codex)
            XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.unsupportedReference.code], name)
        }
        let whole = try await shareFromClaude("whole", to: .codex)
        XCTAssertTrue(whole.problems.isEmpty)
        XCTAssertTrue(try text(".codex/config.toml").contains(#""env_http_headers" = {"X-Key" = "KEY"}"#))
        // Embedded text is fine where the agent expands anywhere in a value.
        let embedded = try await shareFromClaude("team", to: .cursor)
        XCTAssertTrue(embedded.problems.isEmpty)
        XCTAssertEqual(try server(".cursor/mcp.json", "team")["headers"]?.object?["X-Team"], .string("team-${env:TEAM}"))
        // Cursor's spelling has no default; Grok's and Gemini CLI's do.
        let fallback = try await shareFromClaude("fallback", to: .cursor)
        XCTAssertEqual(fallback.problems.map(\.code), [AgentLibraryError.unsupportedReference.code])
        let grok = try await shareFromClaude("fallback", to: .grok)
        XCTAssertTrue(grok.problems.isEmpty)
        XCTAssertTrue(try text(".grok/config.toml").contains("${TOKEN:-none}"))
    }

    func testClaudeToCursorToClaudeReturnsTheOriginalSpelling() async throws {
        try write(".claude.json", Self.claudeServers)
        let original = try server(".claude.json", "web")
        _ = try await shareFromClaude("web", to: .cursor)
        _ = try await service.deleteMCPDefinition(target: .claude, name: "web", expectedRevision: revision(.claude))
        let back = try await service.shareMCPDefinition(source: .cursor, name: "web", sourceRevision: revision(.cursor),
                                                        targets: [.claude: revision(.claude)])
        XCTAssertTrue(back.problems.isEmpty)
        XCTAssertEqual(try server(".claude.json", "web"), original)
    }

    func testAgentsOwnSpellingSurvivesAnEditInPlace() async throws {
        // A Cursor entry the user wrote with `${NAME}` (cursor-agent reads it)
        // keeps that spelling when another field is edited.
        try write(".cursor/mcp.json", #"{"mcpServers":{"w":{"url":"https://example.invalid/w","headers":{"A":"${TOKEN}","B":"${env:OTHER}"}}}}"#)
        let neutral = try await definition(.cursor, "w")
        XCTAssertEqual(neutral.headers, ["A": "${TOKEN}", "B": "${OTHER}"])
        var edit = try await editable(.cursor, "w")
        XCTAssertEqual(edit.headers, ["A": "${TOKEN}", "B": "${env:OTHER}"])
        edit.headers["C"] = "plain"
        _ = try await service.saveMCPDefinition(target: .cursor, definition: edit, expectedRevision: revision(.cursor),
                                                replaceExisting: true)
        XCTAssertEqual(try server(".cursor/mcp.json", "w")["headers"],
                       .object(["A": .string("${TOKEN}"), "B": .string("${env:OTHER}"), "C": .string("plain")]))
    }

    /// magpie TestEnvRefsKeepTheUsers, as it applies here.
    func testCodexsOwnKeysAreReadAndTheUsersTablesKept() async throws {
        try write(".codex/config.toml", #"""
        [mcp_servers.ref]
        command = "npx"
        args = []
        env_vars = [{ name = "MY_TOKEN", source = "local" }]

        [mcp_servers.both]
        url = "https://example.invalid/b"
        http_headers = { Authorization = "Bearer mine" }
        bearer_token_env_var = "T"

        [mcp_servers.remote]
        command = "npx"
        args = []
        env_vars = [{ name = "R", source = "remote" }]
        """#)
        let ref = try await definition(.codex, "ref")
        XCTAssertEqual(ref.environment, ["MY_TOKEN": "${MY_TOKEN}"])
        // Written-out Authorization beside the variable: not guessed.
        let both = try await definition(.codex, "both")
        XCTAssertEqual(both.transport, .unknown)
        // A variable from somewhere other than this machine is not a local reference.
        let remote = try await definition(.codex, "remote")
        XCTAssertEqual(remote.transport, .unknown)
        // Shared out, it is the neutral reference; written back unchanged,
        // the user's table and timeout stay exactly as written.
        let before = try text(".codex/config.toml")
        let shared = try await service.shareMCPDefinition(source: .codex, name: "ref", sourceRevision: revision(.codex),
                                                          targets: [.claude: "missing"])
        XCTAssertTrue(shared.problems.isEmpty, "\(shared.problems.map(\.code))")
        XCTAssertEqual(try server(".claude.json", "ref")["env"], .object(["MY_TOKEN": .string("${MY_TOKEN}")]))
        _ = try await service.saveMCPDefinition(target: .codex, definition: ref, expectedRevision: revision(.codex),
                                                replaceExisting: true)
        XCTAssertEqual(try text(".codex/config.toml"), before)
        // Back from Claude into a fresh Codex entry, the plain name list.
        try write(".claude.json", #"{"mcpServers":{"fresh":{"command":"npx","args":[],"env":{"MY_TOKEN":"${MY_TOKEN}"}}}}"#)
        _ = try await shareFromClaude("fresh", to: .codex)
        XCTAssertTrue(try text(".codex/config.toml").contains(#""env_vars" = ["MY_TOKEN"]"#))
    }

    func testALiteralThatOnlyLooksLikeAReferenceIsNotTheSameDefinition() async throws {
        try write(".claude.json", Self.claudeServers)
        try write(".codex/config.toml", #"""
        [mcp_servers.web]
        url = "https://example.invalid/mcp"
        http_headers = { Authorization = "Bearer ${MY_TOKEN}", X-Static = "literal" }
        """#)
        let codex = try await definition(.codex, "web")
        XCTAssertEqual(codex.literalValues, ["headers.Authorization"])
        let rows = await service.mcpInventory().definitions
        XCTAssertFalse(try XCTUnwrap(rows.first { $0.target == .claude && $0.name == "web" }).matchingTargets.contains(.codex))
        // Edited in place it stays the literal the user wrote.
        var edit = codex
        edit.headers["X-New"] = "n"
        _ = try await service.saveMCPDefinition(target: .codex, definition: edit, expectedRevision: revision(.codex),
                                                replaceExisting: true)
        let after = try text(".codex/config.toml")
        XCTAssertTrue(after.contains("Bearer ${MY_TOKEN}") && !after.contains("bearer_token_env_var"), after)
        // Not Vibe Bar's: reconciling reports it and leaves it.
        let reconciled = await service.reconcileDeliveries()
        XCTAssertTrue(reconciled.changed.isEmpty)
        XCTAssertEqual(reconciled.problems.map(\.code), [AgentLibraryError.unsupportedReference.code])
        XCTAssertEqual(reconciled.problems.first?.name, "web")
        XCTAssertEqual(try text(".codex/config.toml"), after)
    }

    /// An earlier version copied `${NAME}` verbatim. Where the receipt says
    /// Vibe Bar owns the copy, the next reconcile writes it converted.
    func testVerbatimCopiesFromAnEarlierVersionAreConvertedWhereOwned() async throws {
        try write(".claude.json", Self.claudeServers)
        try write(".codex/config.toml", #"""
        [mcp_servers.web]
        url = "https://example.invalid/mcp"
        http_headers = { Authorization = "Bearer ${MY_TOKEN}", X-Static = "literal" }
        startup_timeout_sec = 30

        [mcp_servers.fs]
        command = "npx"
        args = ["-y", "fs"]
        env = { MY_TOKEN = "${MY_TOKEN}", PLAIN = "x" }
        """#)
        try write(".gemini/config/mcp_config.json", #"{"mcpServers":{"fs":{"command":"npx","args":["-y","fs"],"env":{"MY_TOKEN":"${MY_TOKEN}","PLAIN":"x"}}}}"#)
        // Receipts as the earlier version left them.
        let codexEntries = try await service.mcpFile(.codex).entries
        let agyEntries = try await service.mcpFile(.antigravity).entries
        var receipts = try await service.mcpReceipts()
        for (target, name, fields) in [(AgentLibraryTarget.codex, "web", codexEntries["web"]!),
                                       (.codex, "fs", codexEntries["fs"]!), (.antigravity, "fs", agyEntries["fs"]!)] {
            receipts[AgentLibraryService.operationToken(target: target, name: name)] =
                .init(source: .claude, target: target, name: name, fingerprint: AgentLibraryService.definitionFingerprint(fields))
        }
        try await service.saveMCPReceipts(receipts)

        let result = await service.reconcileDeliveries()
        XCTAssertEqual(result.changed, [.codex])
        // Antigravity cannot carry it: reported with the server's name, left for the user to switch off.
        XCTAssertEqual(result.problems.map(\.target), [.antigravity])
        XCTAssertEqual(result.problems.first?.code, AgentLibraryError.unsupportedReference.code)
        XCTAssertEqual(result.problems.first?.name, "fs")
        let codex = try text(".codex/config.toml")
        XCTAssertTrue(codex.contains(#""bearer_token_env_var" = "MY_TOKEN""#), codex)
        XCTAssertTrue(codex.contains(#""env_vars" = ["MY_TOKEN"]"#), codex)
        XCTAssertTrue(codex.contains("startup_timeout_sec = 30"), codex)
        XCTAssertFalse(codex.contains("${"), codex)
        let rows = await service.mcpInventory().definitions
        XCTAssertTrue(rows.filter { $0.target == .codex }.allSatisfy(\.projectionOwned))
        // Nothing left to do the second time.
        let again = await service.reconcileDeliveries()
        XCTAssertTrue(again.changed.isEmpty)
        XCTAssertEqual(again.problems.map(\.target), [.antigravity])
    }

    func testNoVariableValueIsEverWritten() async throws {
        setenv("VIBEBAR_SYNTHETIC_REFERENCE", "synthetic-value-never-written", 1)
        defer { unsetenv("VIBEBAR_SYNTHETIC_REFERENCE") }
        try write(".claude.json", #"{"mcpServers":{"w":{"type":"http","url":"https://example.invalid/w","headers":{"Authorization":"Bearer ${VIBEBAR_SYNTHETIC_REFERENCE}"}}}}"#)
        for target in AgentLibraryTarget.allCases where target != .claude {
            _ = try await shareFromClaude("w", to: target)
        }
        for path in [".codex/config.toml", ".cursor/mcp.json", ".gemini/settings.json", ".grok/config.toml",
                     ".config/muse/settings.json"] {
            XCTAssertFalse(try text(path).contains("synthetic-value-never-written"), path)
        }
        XCTAssertFalse(exists(".gemini/config/mcp_config.json"))
    }

    // MARK: - Literal `${…}` text across agents

    /// Literal-ness belongs to the value: it is written unchanged only where
    /// the target also sends it as written, escaped where the target has a
    /// documented escape (Muse's `$$`), and refused everywhere else.
    func testALiteralStaysLiteralOnEveryTargetOrIsRefused() async throws {
        try write(".gemini/config/mcp_config.json", #"""
        {"mcpServers":{
          "web":{"url":"https://example.invalid/w","headers":{"Authorization":"Bearer ${MY_TOKEN}","X-Plain":"p"}},
          "fs":{"command":"npx","args":[],"env":{"MY_TOKEN":"${MY_TOKEN}"}}}}
        """#)
        let source = try await definition(.antigravity, "web")
        XCTAssertEqual(source.literalValues, ["headers.Authorization"])
        func share(_ name: String, to target: AgentLibraryTarget) async throws -> AgentLibraryMutationResult {
            try await service.shareMCPDefinition(source: .antigravity, name: name, sourceRevision: revision(.antigravity),
                                                 targets: [target: revision(target)])
        }
        // Expanding agents without an escape: refused, never a reference.
        for target in [AgentLibraryTarget.claude, .cursor, .gemini, .grok] {
            for name in ["web", "fs"] {
                let result = try await share(name, to: target)
                XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.unsupportedReference.code], "\(target) \(name)")
            }
        }
        XCTAssertFalse(exists(".claude.json"))
        // Codex sends `http_headers` and `env` as written: unchanged there.
        for name in ["web", "fs"] { _ = try await share(name, to: .codex) }
        let codex = try text(".codex/config.toml")
        XCTAssertTrue(codex.contains(#""Authorization" = "Bearer ${MY_TOKEN}""#), codex)
        XCTAssertTrue(codex.contains(#""MY_TOKEN" = "${MY_TOKEN}""#), codex)
        XCTAssertFalse(codex.contains("bearer_token_env_var") || codex.contains("env_vars"), codex)
        // Another agent that sends it as written: unchanged.
        let vibe = try await share("web", to: .mistralVibe)
        XCTAssertTrue(vibe.problems.isEmpty, "\(vibe.problems.map(\.code))")
        XCTAssertTrue(try text(".vibe/config.toml").contains("Bearer ${MY_TOKEN}"))
        // Muse expands, but documents `$$` as the escape.
        let muse = try await share("web", to: .muse)
        XCTAssertTrue(muse.problems.isEmpty, "\(muse.problems.map(\.code))")
        XCTAssertEqual(try server(".config/muse/settings.json", "web")["headers"]?.object?["Authorization"],
                       .string("Bearer $${MY_TOKEN}"))
        // Every copy is the same definition as the source.
        let rows = await service.mcpInventory().definitions
        let agy = try XCTUnwrap(rows.first { $0.target == .antigravity && $0.name == "web" })
        XCTAssertEqual(Set(agy.matchingTargets), [.codex, .mistralVibe, .muse])
        XCTAssertEqual(agy.unsupportedTargets[.claude], AgentLibraryError.unsupportedReference.code)
        XCTAssertNil(agy.unsupportedTargets[.codex])
        // Read back from Muse it is the same literal.
        let back = try await definition(.muse, "web")
        XCTAssertEqual(back.headers["Authorization"], "Bearer ${MY_TOKEN}")
        XCTAssertEqual(back.literalValues, ["headers.Authorization"])
    }

    func testAReferenceNeverBecomesALiteral() async throws {
        // A reference in a shape the target cannot name stays refused, never
        // parked as text where it would be sent as written.
        try write(".claude.json", #"{"mcpServers":{"w":{"type":"http","url":"https://example.invalid/w","headers":{"X":"a-${T}"}}}}"#)
        for target in [AgentLibraryTarget.codex, .antigravity, .mistralVibe] {
            let result = try await shareFromClaude("w", to: target)
            XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.unsupportedReference.code], "\(target)")
        }
        // A Muse value mixing an escape and a real reference is not guessed.
        try write(".config/muse/settings.json", #"{"mcpServers":{"m":{"transport":"streamable_http","url":"https://example.invalid/m","headers":{"X":"$${A}-${B}"}}}}"#)
        let mixed = try await definition(.muse, "m")
        XCTAssertEqual(mixed.transport, .unknown)
    }

    // MARK: - Interrupted alias writes

    /// The state an interrupted delivery leaves: the link is in place but its
    /// receipt still says not installed.
    func interruptedAlias() async throws -> String {
        try write(".agents/AGENTS.md", "rules")
        try mkdir(".gemini/config")
        _ = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        var receipts = try await service.aliasReceipts()
        let receipt = try XCTUnwrap(receipts[".gemini/config/AGENTS.md"])
        receipts[".gemini/config/AGENTS.md"] = .init(relativePath: receipt.relativePath, destination: receipt.destination,
                                                       backupID: receipt.backupID, installed: false)
        try await service.saveAliasReceipts(receipts)
        return ".gemini/config/AGENTS.md"
    }

    func testWithdrawRemovesALinkWhoseReceiptWasNeverMarkedInstalled() async throws {
        let path = try await interruptedAlias()
        let row = try await gemini()
        let removed = try await service.removeInstructionProjection(target: .gemini, expectedRevision: row.revision)
        XCTAssertTrue(removed.problems.isEmpty, "\(removed.problems.map(\.code))")
        XCTAssertFalse(exists(path))
        XCTAssertFalse(exists(".gemini/config/GEMINI.md"))
        let receipts = try await service.aliasReceipts()
        XCTAssertTrue(receipts.isEmpty)
    }

    func testReconcileHealsALinkWhoseReceiptWasNeverMarkedInstalled() async throws {
        let path = try await interruptedAlias()
        let before = try await gemini()
        XCTAssertFalse(before.aliases.first { $0.path.hasSuffix(path) }?.projectionOwned ?? true)
        let result = await service.reconcileDeliveries()
        XCTAssertTrue(result.problems.isEmpty && result.changed.isEmpty)
        let receipts = try await service.aliasReceipts()
        XCTAssertEqual(receipts[path]?.installed, true)
        let after = try await gemini()
        XCTAssertTrue(after.aliases.allSatisfy(\.projectionOwned))
        XCTAssertEqual(destination(path), canonicalPath)
    }

    // MARK: - Muse's `$$` codec

    /// Every string over these pieces, up to four pieces long.
    static let musePieces = ["a", "$", "$$", "${A}", "${A:-b}", "$${A}", "${1bad}", "{", "}"]
    static func museStrings() -> [String] {
        var all = [""]
        var level = [""]
        for _ in 0..<4 {
            level = level.flatMap { prefix in musePieces.map { prefix + $0 } }
            all += level
        }
        return all
    }

    /// decode ∘ encode is the identity on the neutral side, for references
    /// and for literals alike, and encoding escapes only `$` before `$`/`{`.
    func testMuseEncodeThenDecodeIsTheIdentityForEveryString() {
        let strings = Self.museStrings()
        XCTAssertGreaterThan(strings.count, 7000)
        for text in strings {
            for literal in [false, true] {
                let disk = AgentMCPReferences.museEncode(text, literal: literal)
                let back = AgentMCPReferences.museDecode(disk)
                // A literal flag is meaningful only where `${…}`-shaped text exists.
                let expected = literal && AgentMCPReferences.hasReference(text)
                XCTAssertEqual(back?.text, text, "\(literal) \(text) -> \(disk)")
                XCTAssertEqual(back?.literal, expected, "\(literal) \(text) -> \(disk)")
                // Nothing but escapes is added: removing them gives the text back.
                if !text.contains("$") { XCTAssertEqual(disk, text) }
            }
        }
    }

    /// On disk, any string Muse reads unambiguously decodes, and encodes to
    /// a string Muse reads the same way.
    func testMuseDecodeThenEncodeKeepsMeaningForEveryString() {
        for disk in Self.museStrings() {
            guard let read = AgentMCPReferences.museDecode(disk) else {
                // Only a `${` that is not a reference, or a literal mixed with a reference.
                XCTAssertTrue(disk.contains("${"), disk)
                continue
            }
            let again = AgentMCPReferences.museEncode(read.text, literal: read.literal)
            let reread = AgentMCPReferences.museDecode(again)
            XCTAssertEqual(reread?.text, read.text, disk)
            XCTAssertEqual(reread?.literal, read.literal, disk)
        }
    }

    func testMuseValuesTheLibraryNeedNotChangeAreWrittenBackByteForByte() async throws {
        let values = ["pa$$$$word", "pa$$word", "x$", "$$", "$$$${A}", "$${A}", "a$b", "$${1bad}", "${A}", "${A:-b$$c}"]
        var headers: [String: AgentLibraryValue] = [:]
        for (index, value) in values.enumerated() { headers["H\(index)"] = .string(value) }
        let root: [String: AgentLibraryValue] = ["mcpServers": .object(["m": .object([
            "transport": .string("streamable_http"), "url": .string("https://example.invalid/m"), "headers": .object(headers)])])]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try write(".config/muse/settings.json", String(decoding: try encoder.encode(root), as: UTF8.self) + "\n")
        let neutral = try await definition(.muse, "m")
        XCTAssertNotEqual(neutral.transport, .unknown)
        XCTAssertEqual(neutral.headers["H0"], "pa$$word")
        XCTAssertEqual(neutral.headers["H1"], "pa$word")
        // `$$$${A}` and `$${A}` are literal `${A}` text; `$${1bad}` is not reference-shaped.
        XCTAssertEqual(neutral.literalValues, ["headers.H4", "headers.H5"])
        XCTAssertEqual(neutral.headers["H7"], "${1bad}")
        var edit = try await editable(.muse, "m")
        XCTAssertEqual(edit.headers["H0"], "pa$$$$word")
        edit.headers["New"] = "n"
        _ = try await service.saveMCPDefinition(target: .muse, definition: edit, expectedRevision: revision(.muse),
                                                replaceExisting: true)
        let saved = try server(".config/muse/settings.json", "m")["headers"]?.object
        for (index, value) in values.enumerated() { XCTAssertEqual(saved?["H\(index)"], .string(value), value) }
    }

    func testPlainDollarsFromAnotherAgentReachMuseAsTheSameString() async throws {
        try write(".claude.json", #"{"mcpServers":{"p":{"command":"c","args":[],"env":{"PASSWORD":"pa$$word","LONE":"a$","REF":"$${A}"}}}}"#)
        let result = try await shareFromClaude("p", to: .muse)
        XCTAssertTrue(result.problems.isEmpty, "\(result.problems.map(\.code))")
        let env = try server(".config/muse/settings.json", "p")["env"]?.object
        XCTAssertEqual(env?["PASSWORD"], .string("pa$$$word"))
        XCTAssertEqual(env?["LONE"], .string("a$"))
        // A `$` before a real reference is escaped; the reference stays one.
        XCTAssertEqual(env?["REF"], .string("$$${A}"))
        let back = try await definition(.muse, "p")
        XCTAssertEqual(back.environment, ["PASSWORD": "pa$$word", "LONE": "a$", "REF": "$${A}"])
        XCTAssertTrue(back.literalValues.isEmpty)
        let rows = await service.mcpInventory().definitions
        XCTAssertEqual(rows.first { $0.target == .claude && $0.name == "p" }?.matchingTargets, [.muse])
    }

    func testAMuseLiteralInItsOwnEscapeIsNotReportedByReconcile() async throws {
        try write(".config/muse/settings.json", #"{"mcpServers":{"m":{"command":"c","args":[],"env":{"T":"Bearer $${MY_TOKEN}"}}}}"#)
        let muse = try await definition(.muse, "m")
        XCTAssertEqual(muse.literalValues, ["env.T"])
        let result = await service.reconcileDeliveries()
        XCTAssertTrue(result.problems.isEmpty && result.changed.isEmpty, "\(result.problems.map(\.code))")
    }

    func testGeminiBareNamesAreReferencesAndPlainDollarTextIsNotTurnedIntoOne() async throws {
        try write(".gemini/settings.json", #"{"mcpServers":{"g":{"command":"c","args":[],"env":{"H":"$HOME_DIR/x"}}}}"#)
        let gemini = try await definition(.gemini, "g")
        XCTAssertEqual(gemini.environment["H"], "${HOME_DIR}/x")
        let shared = try await service.shareMCPDefinition(source: .gemini, name: "g", sourceRevision: revision(.gemini),
                                                          targets: [.claude: "missing"])
        XCTAssertTrue(shared.problems.isEmpty)
        XCTAssertEqual(try server(".claude.json", "g")["env"]?.object?["H"], .string("${HOME_DIR}/x"))
        // Claude sends `$WORD` as written; Gemini CLI would expand it.
        try write(".claude.json", #"{"mcpServers":{"c":{"command":"c","args":[],"env":{"P":"pa$word","Q":"cost: 5$"}}}}"#)
        let refused = try await shareFromClaude("c", to: .gemini)
        XCTAssertEqual(refused.problems.map(\.code), [AgentLibraryError.unsupportedReference.code])
        // Other `$` text passes through unchanged where `$` has no meaning.
        for target in [AgentLibraryTarget.grok, .cursor, .codex] {
            let result = try await shareFromClaude("c", to: target)
            XCTAssertTrue(result.problems.isEmpty, "\(target)")
        }
        XCTAssertEqual(try server(".cursor/mcp.json", "c")["env"]?.object?["P"], .string("pa$word"))
        XCTAssertTrue(try text(".grok/config.toml").contains("pa$word"))
    }

    // MARK: - Review round three

    func testRestoringTheHostFileWithdrawsTheAliasLinks() async throws {
        try write(".agents/AGENTS.md", "rules")
        try write(".gemini/GEMINI.md", "rules")
        try mkdir(".gemini/config")
        let linked = try await service.linkCanonicalInstructions(targets: [.gemini: try await gemini().revision])
        let hostBackup = try XCTUnwrap(linked.backups.first { $0.relativePath == ".gemini/GEMINI.md" })
        for path in Self.aliases { XCTAssertEqual(destination(path), canonicalPath) }
        let restored = try await service.restoreBackup(id: hostBackup.id, expectedRevision: try await gemini().revision)
        XCTAssertTrue(restored.problems.isEmpty, "\(restored.problems.map(\.code))")
        XCTAssertNil(destination(".gemini/GEMINI.md"))
        for path in Self.aliases { XCTAssertFalse(exists(path), path) }
        let receipts = try await service.aliasReceipts()
        XCTAssertTrue(receipts.isEmpty)
    }

    func testAnUnreadableSharedFileChangesNothing() async throws {
        try write(".agents/AGENTS.md", "rules")
        try mkdir(".gemini/config")
        _ = try await service.linkCanonicalInstructions(targets: [.gemini: "missing"])
        // The shared file now leads outside the allowlist: it cannot be read.
        try write("elsewhere.md", "other")
        try FileManager.default.removeItem(at: home.appendingPathComponent(".agents/AGENTS.md"))
        try link(".agents/AGENTS.md", to: "../elsewhere.md")
        let host = await service.hostShares(.gemini)
        XCTAssertNil(host)
        let result = await service.reconcileDeliveries()
        XCTAssertTrue(result.changed.isEmpty && result.backups.isEmpty)
        for path in Self.aliases { XCTAssertNotNil(destination(path), path) }
        // A definite end of sharing still withdraws them.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".agents/AGENTS.md"))
        try write(".agents/AGENTS.md", "rules")
        try FileManager.default.removeItem(at: home.appendingPathComponent(".gemini/GEMINI.md"))
        let withdrawn = await service.reconcileDeliveries()
        XCTAssertEqual(withdrawn.changed, [.antigravity])
        for path in Self.aliases { XCTAssertFalse(exists(path), path) }
    }

    func testTextTypedInTheFormForAnAgentThatSendsItAsWrittenIsWrittenAsTyped() async throws {
        // Antigravity: a new server with typed `${…}` is text, not refused.
        let agy = AgentMCPDefinition(name: "typed", transport: .http, url: "https://example.invalid/t",
                                     headers: ["Authorization": "Bearer ${MY_TOKEN}"])
        let saved = try await service.saveMCPDefinition(target: .antigravity, definition: agy, expectedRevision: "missing")
        XCTAssertTrue(saved.problems.isEmpty)
        XCTAssertEqual(try server(".gemini/config/mcp_config.json", "typed")["headers"]?.object?["Authorization"],
                       .string("Bearer ${MY_TOKEN}"))
        let vibe = AgentMCPDefinition(name: "typed", command: "npx", environment: ["T": "${T}"])
        _ = try await service.saveMCPDefinition(target: .mistralVibe, definition: vibe, expectedRevision: "missing")
        XCTAssertTrue(try text(".vibe/config.toml").contains("${T}"))
        // Codex: typed text goes to `http_headers` / `env` as typed …
        let codex = AgentMCPDefinition(name: "typed", transport: .http, url: "https://example.invalid/t",
                                       headers: ["Authorization": "Bearer ${MY_TOKEN}"])
        _ = try await service.saveMCPDefinition(target: .codex, definition: codex, expectedRevision: "missing")
        var file = try text(".codex/config.toml")
        XCTAssertTrue(file.contains(#""Authorization" = "Bearer ${MY_TOKEN}""#) && !file.contains("bearer_token_env_var"), file)
        // … while an unchanged value keeps what the entry made of it.
        try write(".codex/config.toml", "[mcp_servers.ref]\ncommand = \"npx\"\nargs = []\nenv_vars = [\"MY_TOKEN\"]\n")
        var ref = try await editable(.codex, "ref")
        ref.environment["NEW"] = "${NEW}"
        _ = try await service.saveMCPDefinition(target: .codex, definition: ref, expectedRevision: revision(.codex),
                                                replaceExisting: true)
        file = try text(".codex/config.toml")
        XCTAssertTrue(file.contains(#"env_vars = ["MY_TOKEN"]"#) && file.contains(#""NEW" = "${NEW}""#), file)
        // An expanding agent reads typed text as a reference, written as typed.
        let cursor = AgentMCPDefinition(name: "typed", transport: .http, url: "https://example.invalid/t",
                                        headers: ["Authorization": "Bearer ${MY_TOKEN}"])
        _ = try await service.saveMCPDefinition(target: .cursor, definition: cursor, expectedRevision: "missing")
        XCTAssertEqual(try server(".cursor/mcp.json", "typed")["headers"]?.object?["Authorization"],
                       .string("Bearer ${MY_TOKEN}"))
        let typedCursor = try await definition(.cursor, "typed")
        XCTAssertEqual(typedCursor.headers["Authorization"], "Bearer ${MY_TOKEN}")
        XCTAssertTrue(typedCursor.literalValues.isEmpty)
    }

    // MARK: - Review round four

    struct NativeInput {
        let target: AgentLibraryTarget
        /// What the user types for a reference in this agent's own syntax.
        let reference: String
        /// The file's text afterwards.
        let written: String
        /// What it reads back as: a reference, or text the agent sends as written.
        let neutral: String
        let literal: Bool
    }
    static let nativeInputs: [NativeInput] = [
        .init(target: .claude, reference: "Bearer ${TOKEN}", written: "Bearer ${TOKEN}", neutral: "Bearer ${TOKEN}", literal: false),
        .init(target: .grok, reference: "Bearer ${TOKEN:-none}", written: "Bearer ${TOKEN:-none}", neutral: "Bearer ${TOKEN:-none}", literal: false),
        .init(target: .gemini, reference: "Bearer $TOKEN", written: "Bearer $TOKEN", neutral: "Bearer ${TOKEN}", literal: false),
        .init(target: .muse, reference: "Bearer ${TOKEN}", written: "Bearer ${TOKEN}", neutral: "Bearer ${TOKEN}", literal: false),
        .init(target: .cursor, reference: "Bearer ${env:TOKEN}", written: "Bearer ${env:TOKEN}", neutral: "Bearer ${TOKEN}", literal: false),
        // Sent as written: the typed text is text.
        .init(target: .codex, reference: "Bearer ${TOKEN}", written: "Bearer ${TOKEN}", neutral: "Bearer ${TOKEN}", literal: true),
        .init(target: .antigravity, reference: "Bearer ${TOKEN}", written: "Bearer ${TOKEN}", neutral: "Bearer ${TOKEN}", literal: true),
        .init(target: .mistralVibe, reference: "Bearer ${TOKEN}", written: "Bearer ${TOKEN}", neutral: "Bearer ${TOKEN}", literal: true),
    ]

    func nativeHeader(_ target: AgentLibraryTarget, _ name: String) throws -> String? {
        if target.isTOML {
            let toml = try AgentLibraryTOML(Data(text(target.mcpRelativePath).utf8), arrayTables: target.tomlArrayTables)
            return toml.entries[name]?[target.headerKey]?.stringMap?["Authorization"]
        }
        return try server(target.mcpRelativePath, name)[target.headerKey]?.stringMap?["Authorization"]
    }

    /// In a create or edit through the Library's form, what the user types is
    /// in the target's own syntax, for every target.
    func testTheEditorSavesEachTargetsNativeInputAsTyped() async throws {
        for input in Self.nativeInputs {
            let target = input.target
            // Create.
            let created = AgentMCPDefinition(name: "native", transport: .http, url: "https://example.invalid/n",
                                             headers: ["Authorization": input.reference])
            let saved = try await service.saveMCPDefinition(target: target, definition: created, expectedRevision: revision(target))
            XCTAssertTrue(saved.problems.isEmpty, "\(target)")
            XCTAssertEqual(try nativeHeader(target, "native"), input.written, "\(target)")
            let neutral = try await definition(target, "native")
            XCTAssertEqual(neutral.headers["Authorization"], input.neutral, "\(target)")
            XCTAssertEqual(neutral.literalValues.contains("headers.Authorization"), input.literal, "\(target)")
            var read = try await editable(target, "native")
            XCTAssertEqual(read.headers["Authorization"], input.written, "\(target)")
            // Edit another field: the value is kept as written.
            read.headers["X-Other"] = "cost 5$ and a$"
            _ = try await service.saveMCPDefinition(target: target, definition: read, expectedRevision: revision(target),
                                                    replaceExisting: true)
            XCTAssertEqual(try nativeHeader(target, "native"), input.written, "\(target)")
            // Edit the value itself, typing it again natively.
            var retyped = try await editable(target, "native")
            retyped.headers["Authorization"] = input.reference + "x"
            let edited = try await service.saveMCPDefinition(target: target, definition: retyped,
                                                             expectedRevision: revision(target), replaceExisting: true)
            XCTAssertTrue(edited.problems.isEmpty, "\(target)")
            XCTAssertEqual(try nativeHeader(target, "native"), input.written + "x", "\(target)")
        }
    }

    func testTheEditorSavesPlainDollarTextUnchanged() async throws {
        for target in AgentLibraryTarget.allCases {
            let plain = AgentMCPDefinition(name: "plain", command: "npx", environment: ["P": "cost 5$", "Q": "a $ b"])
            let saved = try await service.saveMCPDefinition(target: target, definition: plain, expectedRevision: revision(target))
            XCTAssertTrue(saved.problems.isEmpty, "\(target)")
            let read = try await definition(target, "plain")
            XCTAssertEqual(read.environment, ["P": "cost 5$", "Q": "a $ b"], "\(target)")
            XCTAssertTrue(read.literalValues.isEmpty, "\(target)")
        }
    }

    /// An earlier version copied a Cursor header verbatim into Codex and
    /// Antigravity. Compared with the source read in Cursor's own syntax,
    /// the Codex copy is converted and the Antigravity copy reported.
    func testVerbatimCopiesInTheSourcesOwnSpellingAreConvertedOrReported() async throws {
        try write(".cursor/mcp.json", #"{"mcpServers":{"web":{"url":"https://example.invalid/w","headers":{"Authorization":"Bearer ${env:TOKEN}"}}}}"#)
        try write(".codex/config.toml", "[mcp_servers.web]\nurl = \"https://example.invalid/w\"\nhttp_headers = { Authorization = \"Bearer ${env:TOKEN}\" }\n")
        try write(".gemini/config/mcp_config.json", #"{"mcpServers":{"web":{"url":"https://example.invalid/w","headers":{"Authorization":"Bearer ${env:TOKEN}"}}}}"#)
        let codexEntries = try await service.mcpFile(.codex).entries
        let agyEntries = try await service.mcpFile(.antigravity).entries
        var receipts = try await service.mcpReceipts()
        for (target, fields) in [(AgentLibraryTarget.codex, codexEntries["web"]!), (.antigravity, agyEntries["web"]!)] {
            receipts[AgentLibraryService.operationToken(target: target, name: "web")] =
                .init(source: .cursor, target: target, name: "web", fingerprint: AgentLibraryService.definitionFingerprint(fields))
        }
        try await service.saveMCPReceipts(receipts)
        let result = await service.reconcileDeliveries()
        XCTAssertEqual(result.changed, [.codex])
        XCTAssertEqual(result.problems.map(\.target), [.antigravity])
        XCTAssertEqual(result.problems.first?.code, AgentLibraryError.unsupportedReference.code)
        let codex = try text(".codex/config.toml")
        XCTAssertTrue(codex.contains(#""bearer_token_env_var" = "TOKEN""#) && !codex.contains("${"), codex)
        XCTAssertTrue(try text(".gemini/config/mcp_config.json").contains("${env:TOKEN}"))
        let again = await service.reconcileDeliveries()
        XCTAssertTrue(again.changed.isEmpty)
    }

    func testCursorsOwnShapeHeldAsTextElsewhereIsRefusedForCursor() async throws {
        try write(".gemini/config/mcp_config.json", #"{"mcpServers":{"e":{"command":"c","args":[],"env":{"T":"${env:MY_TOKEN}"}}}}"#)
        try write(".claude.json", #"{"mcpServers":{"e":{"command":"c","args":[],"env":{"T":"${env:MY_TOKEN}"}}}}"#)
        let fromAgy = try await service.shareMCPDefinition(source: .antigravity, name: "e", sourceRevision: revision(.antigravity),
                                                           targets: [.cursor: "missing"])
        XCTAssertEqual(fromAgy.problems.map(\.code), [AgentLibraryError.unsupportedReference.code])
        let fromClaude = try await shareFromClaude("e", to: .cursor)
        XCTAssertEqual(fromClaude.problems.map(\.code), [AgentLibraryError.unsupportedReference.code])
        XCTAssertFalse(exists(".cursor/mcp.json"))
        // Where it means nothing it is copied unchanged.
        let toCodex = try await shareFromClaude("e", to: .codex)
        XCTAssertTrue(toCodex.problems.isEmpty)
        // Cursor's own entry with it still round-trips.
        try write(".cursor/mcp.json", #"{"mcpServers":{"c":{"command":"c","args":[],"env":{"T":"${env:MY_TOKEN}"}}}}"#)
        var own = try await editable(.cursor, "c")
        own.args = ["x"]
        _ = try await service.saveMCPDefinition(target: .cursor, definition: own, expectedRevision: revision(.cursor),
                                                replaceExisting: true)
        XCTAssertEqual(try server(".cursor/mcp.json", "c")["env"]?.object?["T"], .string("${env:MY_TOKEN}"))
    }

    // MARK: - Review round five: the form shows and takes native text

    struct EditorCase {
        let target: AgentLibraryTarget
        let file: String
        /// Header (remote) or environment (command) values as the file holds them.
        let values: [String: String]
        let remote: Bool
    }
    static let editorCases: [EditorCase] = [
        .init(target: .muse, file: #"{"mcpServers":{"e":{"transport":"streamable_http","url":"https://example.invalid/e","headers":{"P":"pa$$$$word","L":"$${X}","R":"${X}","D":"${X:-d}"}}}}"#,
              values: ["P": "pa$$$$word", "L": "$${X}", "R": "${X}", "D": "${X:-d}"], remote: true),
        .init(target: .cursor, file: #"{"mcpServers":{"e":{"url":"https://example.invalid/e","headers":{"E":"Bearer ${env:X}","N":"${X}","P":"cost 5$"}}}}"#,
              values: ["E": "Bearer ${env:X}", "N": "${X}", "P": "cost 5$"], remote: true),
        .init(target: .claude, file: #"{"mcpServers":{"e":{"type":"http","url":"https://example.invalid/e","headers":{"R":"Bearer ${X}","D":"${X:-d}","P":"pa$$word"}}}}"#,
              values: ["R": "Bearer ${X}", "D": "${X:-d}", "P": "pa$$word"], remote: true),
        .init(target: .gemini, file: #"{"mcpServers":{"e":{"command":"c","args":[],"env":{"B":"$X/bin","R":"${X}","P":"cost 5$"}}}}"#,
              values: ["B": "$X/bin", "R": "${X}", "P": "cost 5$"], remote: false),
        .init(target: .grok, file: "[mcp_servers.e]\ncommand = \"c\"\nargs = []\nenv = { R = \"${X}\", D = \"${X:-d}\", P = \"pa$$word\" }\n",
              values: ["R": "${X}", "D": "${X:-d}", "P": "pa$$word"], remote: false),
        .init(target: .antigravity, file: #"{"mcpServers":{"e":{"command":"c","args":[],"env":{"L":"${X}","P":"pa$$word"}}}}"#,
              values: ["L": "${X}", "P": "pa$$word"], remote: false),
        .init(target: .mistralVibe, file: "[[mcp_servers]]\nname = \"e\"\ntransport = \"stdio\"\ncommand = \"c\"\nenv = { L = \"${X}\", P = \"pa$$word\" }\n",
              values: ["L": "${X}", "P": "pa$$word"], remote: false),
    ]

    func nativeMap(_ target: AgentLibraryTarget, _ remote: Bool) throws -> [String: String] {
        let key = remote ? target.headerKey : "env"
        if target.isTOML {
            let toml = try AgentLibraryTOML(Data(text(target.mcpRelativePath).utf8), arrayTables: target.tomlArrayTables)
            return toml.entries["e"]?[key]?.stringMap ?? [:]
        }
        return try server(target.mcpRelativePath, "e")[key]?.stringMap ?? [:]
    }

    /// For each target: the form shows the file's own text; appending one
    /// character to one value saves exactly that, and every other value
    /// stays byte for byte.
    func testTheFormShowsNativeTextAndAppendingACharacterChangesOnlyThat() async throws {
        for item in Self.editorCases {
            for key in item.values.keys.sorted() {
                try write(item.target.mcpRelativePath, item.file)
                var form = try await editable(item.target, "e")
                let shown = item.remote ? form.headers : form.environment
                XCTAssertEqual(shown, item.values, "\(item.target)")
                if item.remote { form.headers[key]! += "!" } else { form.environment[key]! += "!" }
                let saved = try await service.saveMCPDefinition(target: item.target, definition: form,
                                                                expectedRevision: revision(item.target), replaceExisting: true)
                XCTAssertTrue(saved.problems.isEmpty, "\(item.target) \(key)")
                var expected = item.values
                expected[key]! += "!"
                XCTAssertEqual(try nativeMap(item.target, item.remote), expected, "\(item.target) \(key)")
            }
        }
    }

    func testCodexFormShowsItsFileAndDedicatedKeysAsTheyAreToday() async throws {
        let file = "[mcp_servers.e]\ncommand = \"c\"\nargs = []\nenv = { L = \"${X}\", P = \"pa$$word\" }\nenv_vars = [{ name = \"T\", source = \"local\" }]\n"
        for key in ["L", "P", "T"] {
            try write(".codex/config.toml", file)
            var form = try await editable(.codex, "e")
            XCTAssertEqual(form.environment, ["L": "${X}", "P": "pa$$word", "T": "${T}"])
            form.environment[key]! += "!"
            _ = try await service.saveMCPDefinition(target: .codex, definition: form, expectedRevision: revision(.codex),
                                                    replaceExisting: true)
            let after = try text(".codex/config.toml")
            if key == "T" {
                // A changed value is the text the user typed; the variable is no longer passed.
                XCTAssertTrue(after.contains(#""T" = "${T}!""#) && !after.contains("env_vars"), after)
            } else {
                XCTAssertTrue(after.contains(#"env_vars = [{ name = "T", source = "local" }]"#), after)
                XCTAssertTrue(after.contains(key == "L" ? #""L" = "${X}!""# : #""P" = "pa$$word!""#), after)
            }
        }
    }

    // MARK: - Header names are case-insensitive

    func testALowercaseAuthorizationSharedToCodexIsTheSameDefinition() async throws {
        try write(".claude.json", #"{"mcpServers":{"w":{"type":"http","url":"https://example.invalid/w","headers":{"authorization":"Bearer ${TOKEN}"}}}}"#)
        let shared = try await shareFromClaude("w", to: .codex)
        XCTAssertTrue(shared.problems.isEmpty)
        XCTAssertTrue(try text(".codex/config.toml").contains(#""bearer_token_env_var" = "TOKEN""#))
        let rows = await service.mcpInventory()
        let claude = try XCTUnwrap(rows.definitions.first { $0.target == .claude && $0.name == "w" })
        XCTAssertEqual(claude.matchingTargets, [.codex])
        let group = try XCTUnwrap(AgentMCPGroup.groups(rows).first { $0.name == "w" })
        XCTAssertEqual(group.states[.codex], .shared(managed: true))
        // Sharing again changes nothing; the source keeps its own spelling.
        let again = try await shareFromClaude("w", to: .codex)
        XCTAssertEqual(again.unchanged, [.codex])
        XCTAssertEqual(try server(".claude.json", "w")["headers"], .object(["authorization": .string("Bearer ${TOKEN}")]))
    }

    func testHeadersDifferingOnlyInCaseAreNeitherMergedNorDropped() async throws {
        try write(".claude.json", #"{"mcpServers":{"w":{"type":"http","url":"https://example.invalid/w","headers":{"X-Team":"one","x-team":"two"}}}}"#)
        for target in [AgentLibraryTarget.cursor, .codex, .grok] {
            let result = try await shareFromClaude("w", to: target)
            XCTAssertTrue(result.problems.isEmpty, "\(target)")
            let copy = try await definition(target, "w")
            XCTAssertEqual(copy.headers, ["X-Team": "one", "x-team": "two"], "\(target)")
        }
        XCTAssertEqual(try server(".cursor/mcp.json", "w")["headers"], .object(["X-Team": .string("one"), "x-team": .string("two")]))
        // Folding never collapses them: a definition holding only one of the two differs.
        let single = AgentMCPDefinition(name: "w", transport: .http, url: "https://example.invalid/w",
                                        headers: ["X-Team": "one"])
        let original = try await definition(.claude, "w")
        XCTAssertFalse(AgentLibraryService.same(original, single))
        // Environment names stay case-sensitive.
        let a = AgentMCPDefinition(name: "e", command: "c", environment: ["TOKEN": "x"])
        let b = AgentMCPDefinition(name: "e", command: "c", environment: ["token": "x"])
        XCTAssertFalse(AgentLibraryService.same(a, b))
    }
}
