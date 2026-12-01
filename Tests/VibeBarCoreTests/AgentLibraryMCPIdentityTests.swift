import XCTest
@testable import VibeBarCore

/// Header helpers, endpoint identity, the four classifications and itemised
/// share refusals. Every test runs in a synthetic home.
final class AgentLibraryMCPIdentityTests: XCTestCase {
    var home: URL!
    var service: AgentLibraryService!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("VibeBarMCPIdentity-" + UUID().uuidString)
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
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path) }
    func revision(_ target: AgentLibraryTarget) async throws -> String {
        let inventory = await service.mcpInventory()
        return try XCTUnwrap(inventory.files.first { $0.target == target }?.revision)
    }
    func row(_ target: AgentLibraryTarget, _ name: String) async throws -> AgentMCPDefinitionSummary {
        let inventory = await service.mcpInventory()
        return try XCTUnwrap(inventory.definitions.first { $0.target == target && $0.name == name })
    }
    func groups() async -> [AgentMCPGroup] { AgentMCPGroup.groups(await service.mcpInventory()) }

    static let helper = "/usr/local/bin/example-headers --profile ops"
    /// The owner's case: one remote server, same URL, a helper in each spelling.
    func writeOwnersCase() throws {
        try write(".codex/config.toml", """
        model = "example"

        [mcp_servers.nezha]
        url = "https://mcp.example.invalid/mcp"
        http_headers_helper = "\(Self.helper)"

        """)
        try write(".claude.json", """
        {
          "mcpServers": {
            "nezha": {
              "type": "http",
              "url": "https://mcp.example.invalid/mcp",
              "headersHelper": "\(Self.helper)"
            }
          }
        }

        """)
    }

    // MARK: Header helper conversion

    func testOwnersCaseIsOneServerInSync() async throws {
        try writeOwnersCase()
        let codex = try await row(.codex, "nezha")
        XCTAssertEqual(codex.status, .ready)
        XCTAssertEqual(codex.matchingTargets, [.claude])
        XCTAssertNil(codex.unsupportedTargets[.claude])
        XCTAssertNil(codex.unsupportedTargets[.grok])
        XCTAssertEqual(codex.endpointLabel, "mcp.example.invalid")
        let all = await groups()
        let group = try XCTUnwrap(all.first { $0.name == "nezha" })
        XCTAssertEqual(group.identity, .inSync)
        XCTAssertEqual(group.states[.claude], .shared(managed: false))
        let definition = try await service.readMCPDefinition(target: .claude, name: "nezha",
                                                             expectedRevision: revision(.claude)).definition
        XCTAssertEqual(definition.headersHelper, Self.helper)
    }

    func testCodexHelperSharesIntoClaudeSpellingAndReadsBackEqual() async throws {
        try writeOwnersCase()
        try write(".claude.json", "{\n  \"mcpServers\": {}\n}\n")
        let result = try await service.shareMCPDefinition(source: .codex, name: "nezha", sourceRevision: revision(.codex),
                                                          targets: [.claude: revision(.claude), .grok: "missing"])
        XCTAssertTrue(result.problems.isEmpty, "\(result.problems.map(\.code))")
        let claude = try JSONSerialization.jsonObject(with: Data(text(".claude.json").utf8)) as? [String: Any]
        let entry = try XCTUnwrap((claude?["mcpServers"] as? [String: Any])?["nezha"] as? [String: String])
        XCTAssertEqual(entry, ["type": "http", "url": "https://mcp.example.invalid/mcp", "headersHelper": Self.helper])
        XCTAssertTrue(try text(".grok/config.toml").contains("headers_helper = \"\(Self.helper)\""))
        let codex = try await row(.codex, "nezha")
        XCTAssertEqual(Set(codex.matchingTargets), [.claude, .grok])
        // Round trip: back from Claude is a no-op, and Codex keeps its bytes.
        let before = try text(".codex/config.toml")
        let back = try await service.shareMCPDefinition(source: .claude, name: "nezha", sourceRevision: revision(.claude),
                                                        targets: [.codex: revision(.codex)])
        XCTAssertEqual(back.unchanged, [.codex])
        XCTAssertEqual(try text(".codex/config.toml"), before)
        // A second share writes nothing either.
        let claudeBytes = try text(".claude.json")
        let again = try await service.shareMCPDefinition(source: .codex, name: "nezha", sourceRevision: revision(.codex),
                                                         targets: [.claude: revision(.claude)])
        XCTAssertEqual(again.unchanged, [.claude])
        XCTAssertEqual(try text(".claude.json"), claudeBytes)
    }

    func testClaudeToGrokToClaudeKeepsBytes() async throws {
        try writeOwnersCase()
        let original = try text(".claude.json")
        let out = try await service.shareMCPDefinition(source: .claude, name: "nezha", sourceRevision: revision(.claude),
                                                       targets: [.grok: "missing"])
        XCTAssertEqual(out.changed, [.grok])
        let back = try await service.shareMCPDefinition(source: .grok, name: "nezha", sourceRevision: revision(.grok),
                                                        targets: [.claude: revision(.claude), .codex: revision(.codex)])
        XCTAssertEqual(Set(back.unchanged), [.claude, .codex])
        XCTAssertEqual(try text(".claude.json"), original)
        // Into an empty file, then read back equal.
        try write(".claude.json", "{\n  \"mcpServers\": {}\n}\n")
        let fresh = try await service.shareMCPDefinition(source: .grok, name: "nezha", sourceRevision: revision(.grok),
                                                         targets: [.claude: revision(.claude)])
        XCTAssertTrue(fresh.problems.isEmpty)
        let reread = try await service.readMCPDefinition(target: .claude, name: "nezha", expectedRevision: revision(.claude))
        XCTAssertEqual(reread.definition.headersHelper, Self.helper)
        XCTAssertEqual(reread.definition.transport, .http)
    }

    func testCodexToCursorIsRefusedWithASpecificReason() async throws {
        try writeOwnersCase()
        let codex = try await row(.codex, "nezha")
        let blockers = try XCTUnwrap(codex.shareBlockers[.cursor])
        XCTAssertEqual(blockers.count, 1)
        XCTAssertEqual(blockers[0].setting, .headerHelper)
        XCTAssertEqual(blockers[0].reason, .targetLacksFeature)
        XCTAssertEqual(blockers[0].source, .codex)
        XCTAssertTrue(blockers[0].affectsAuthentication)
        XCTAssertEqual(codex.unsupportedTargets[.cursor], AgentLibraryError.unsupportedConversion.code)
        for target in [AgentLibraryTarget.gemini, .antigravity, .muse] {
            XCTAssertEqual(codex.shareBlockers[target]?.first?.setting, .headerHelper, "\(target)")
        }
        let result = try await service.shareMCPDefinition(source: .codex, name: "nezha", sourceRevision: revision(.codex),
                                                          targets: [.cursor: "missing"])
        XCTAssertEqual(result.problems.first?.code, AgentLibraryError.unsupportedConversion.code)
        XCTAssertEqual(result.problems.first?.blockers.first?.setting, .headerHelper)
        XCTAssertFalse(exists(".cursor/mcp.json"), "a refused share never drops the helper and writes the rest")
        let all = await groups()
        let group = try XCTUnwrap(all.first { $0.name == "nezha" })
        XCTAssertEqual(group.blockers[.cursor]?.first?.reason, .targetLacksFeature)
    }

    func testHelperVariablesThatDifferBetweenAgentsAreRefused() async throws {
        try write(".claude.json", """
        {"mcpServers": {
          "expanding": {"type": "http", "url": "https://a.example.invalid/mcp", "headersHelper": "${TOOLS_DIR}/mint"},
          "named": {"type": "sse", "url": "https://b.example.invalid/sse", "headersHelper": "mint --for \\"$CLAUDE_CODE_MCP_SERVER_NAME\\""},
          "plain": {"type": "http", "url": "https://c.example.invalid/mcp", "headersHelper": "mint --for \\"$CLAUDE_CODE_MCP_SERVER_NAME\\""}
        }}
        """)
        let expanding = try await row(.claude, "expanding")
        XCTAssertEqual(expanding.shareBlockers[.codex]?.first?.reason, .helperExpansionDiffers)
        XCTAssertEqual(expanding.unsupportedTargets[.codex], AgentLibraryError.unsupportedReference.code)
        XCTAssertNil(expanding.shareBlockers[.grok], "Grok expands ${VAR} in its helper as Claude Code does")
        let named = try await row(.claude, "named")
        XCTAssertEqual(named.shareBlockers[.codex]?.first?.setting, .transport(.sse))
        XCTAssertNil(named.shareBlockers[.grok], "Grok sets CLAUDE_CODE_MCP_SERVER_NAME too")
        let plain = try await row(.claude, "plain")
        XCTAssertEqual(plain.shareBlockers[.codex]?.first?.reason, .helperContextDiffers)
    }

    func testHelperVariableOnlyTheTargetSetsIsRefused() async throws {
        try write(".claude.json", """
        {"mcpServers": {
          "profiled": {"type": "http", "url": "https://d.example.invalid/mcp", "headersHelper": "mint --profile \\"$GROK_MCP_SERVER_NAME\\""}
        }}
        """)
        let profiled = try await row(.claude, "profiled")
        XCTAssertEqual(profiled.shareBlockers[.grok]?.first?.reason, .helperContextDiffers,
                       "Grok sets GROK_MCP_SERVER_NAME, so the helper would see a different value there")
    }

    func testHelperOnACommandServerOrBlankIsReadOnly() async throws {
        try write(".codex/config.toml", """
        [mcp_servers.local]
        command = "tool"
        http_headers_helper = "/bin/mint"

        [mcp_servers.blank]
        url = "https://a.example.invalid/mcp"
        http_headers_helper = "  "

        """)
        let local = try await row(.codex, "local")
        XCTAssertEqual(local.transport, .unknown)
        XCTAssertEqual(local.status, .unsupported)
        XCTAssertEqual(local.shareBlockers[.claude]?.first?.reason, .unreadable)
        let blank = try await row(.codex, "blank")
        XCTAssertEqual(blank.transport, .unknown)
    }

    func testEditingKeepsTheHelperAndRemovingItTouchesOnlyThatLine() async throws {
        try writeOwnersCase()
        let document = try await service.readMCPDefinitionForEditing(target: .codex, name: "nezha",
                                                                     expectedRevision: revision(.codex))
        XCTAssertEqual(document.definition.headersHelper, Self.helper)
        var edited = document.definition
        edited.headers = ["X-Team": "core"]
        _ = try await service.saveMCPDefinition(target: .codex, definition: edited, expectedRevision: document.revision,
                                                replaceExisting: true)
        XCTAssertTrue(try text(".codex/config.toml").contains("http_headers_helper = \"\(Self.helper)\""))
        edited.headersHelper = nil
        _ = try await service.saveMCPDefinition(target: .codex, definition: edited, expectedRevision: revision(.codex),
                                                replaceExisting: true)
        let after = try text(".codex/config.toml")
        XCTAssertFalse(after.contains("http_headers_helper"))
        XCTAssertTrue(after.hasPrefix("model = \"example\"\n"))
    }

    // MARK: Endpoint fingerprints

    func endpoint(url: String) -> AgentMCPEndpoint {
        AgentMCPEndpoint.of(AgentMCPDefinition(name: "x", transport: .http, url: url))
    }
    func endpoint(_ command: String, _ args: [String]) -> AgentMCPEndpoint {
        AgentMCPEndpoint.of(AgentMCPDefinition(name: "x", command: command, args: args))
    }

    func testRemoteFingerprintNormalisation() {
        let base = endpoint(url: "https://mcp.example.invalid/api/mcp")
        XCTAssertTrue(base.matches(endpoint(url: "https://mcp.example.invalid/api/mcp/")))
        XCTAssertTrue(base.matches(endpoint(url: "HTTPS://MCP.Example.INVALID/api/mcp")))
        XCTAssertTrue(base.matches(endpoint(url: "https://mcp.example.invalid:443/api/mcp")))
        XCTAssertTrue(base.matches(endpoint(url: "https://mcp.example.invalid/api/mcp?")))
        XCTAssertTrue(base.matches(endpoint(url: "https://user@mcp.example.invalid/api/mcp#part")))
        XCTAssertFalse(base.matches(endpoint(url: "https://mcp.example.invalid/API/mcp")), "path case is kept")
        XCTAssertFalse(base.matches(endpoint(url: "http://mcp.example.invalid/api/mcp")))
        XCTAssertFalse(base.matches(endpoint(url: "https://mcp.example.invalid:8443/api/mcp")))
        XCTAssertFalse(base.matches(endpoint(url: "https://mcp.example.invalid/api/mcp?team=a")))
        XCTAssertTrue(endpoint(url: "http://localhost:80/").matches(endpoint(url: "http://LOCALHOST")))
        XCTAssertEqual(endpoint(url: "https://mcp.example.invalid:8443/x?token=abc").label, "mcp.example.invalid:8443")
        // A reference in the URL: unknown, and unknown matches nothing.
        let unknown = endpoint(url: "https://${HOST}/mcp")
        XCTAssertEqual(unknown.kind, .unknown)
        XCTAssertFalse(unknown.matches(unknown))
        XCTAssertNil(unknown.id)
    }

    func testCommandFingerprintNormalisation() {
        let npx = endpoint("npx", ["pkg"])
        XCTAssertTrue(npx.matches(endpoint("npx", ["-y", "pkg@1.2.3"])))
        XCTAssertTrue(npx.matches(endpoint("/opt/homebrew/bin/npx", ["--yes", "pkg@latest", "--stdio"])))
        XCTAssertTrue(endpoint("npx", ["-y", "@scope/server@2.0.0", "/Users/example/dir"])
            .matches(endpoint("npx", ["@scope/server"])))
        XCTAssertFalse(npx.matches(endpoint("bunx", ["pkg"])))
        XCTAssertFalse(npx.matches(endpoint("npx", ["other"])))
        XCTAssertEqual(endpoint("npx", ["-p", "pkg", "bin"]).kind, .unknown)
        XCTAssertEqual(endpoint("npx", ["--registry", "x", "pkg"]).kind, .unknown, "an unknown option may take a value")
        XCTAssertTrue(endpoint("uvx", ["mcp-server-fetch==1.0"]).matches(endpoint("uvx", ["--python", "3.12", "Mcp_Server_Fetch"])))
        XCTAssertTrue(endpoint("uvx", ["--from", "pkg==2", "tool"]).matches(endpoint("uvx", ["--from", "pkg", "tool"])))
        XCTAssertTrue(endpoint("python3.12", ["-m", "server"]).matches(endpoint("/usr/bin/python", ["-u", "-m", "server"])))
        XCTAssertTrue(endpoint("node", ["/Users/example/a/build/index.js"]).matches(endpoint("node", ["index.js"])))
        XCTAssertEqual(endpoint("node", ["-e", "code"]).kind, .unknown)
        XCTAssertTrue(endpoint("docker", ["run", "-i", "--rm", "-e", "TOKEN", "ghcr.io/org/server:1.2"])
            .matches(endpoint("docker", ["run", "ghcr.io/org/server"])))
        XCTAssertTrue(endpoint("/usr/local/bin/my-server", ["--port", "1"]).matches(endpoint("my-server", [])))
        XCTAssertEqual(endpoint("sh", ["-c", "server"]).kind, .unknown)
        XCTAssertEqual(endpoint("${HOME}/bin/server", []).kind, .unknown)
        XCTAssertEqual(endpoint("npx", ["-y", "@scope/server@1"]).label, "npx @scope/server")
    }

    // MARK: Classifications

    func testSameNameSameEndpointDifferentSettingsListsWhatDiffersWithoutValues() async throws {
        try write(".codex/config.toml", """
        [mcp_servers.api]
        url = "https://API.example.invalid:443/mcp/"
        startup_timeout_sec = 30

        [mcp_servers.api.http_headers]
        Authorization = "Bearer synthetic-secret-value"
        X-Team = "alpha-secret"

        """)
        try write(".claude.json", """
        {"mcpServers": {"api": {"type": "http", "url": "https://api.example.invalid/mcp",
          "headers": {"x-team": "beta-secret"}, "headersHelper": "/usr/local/bin/mint"}}}
        """)
        let inventory = await service.mcpInventory()
        let all = AgentMCPGroup.groups(inventory)
        XCTAssertEqual(all.count, 1)
        let group = try XCTUnwrap(all.first)
        XCTAssertEqual(group.identity, .differentSettings)
        XCTAssertEqual(group.primary.target, .codex)
        XCTAssertEqual(group.states[.claude], .differs)
        let differences = try XCTUnwrap(group.differences[.claude])
        let expected: [AgentMCPSettingDifference] = [
            .init(setting: .address, change: .value),
            .init(setting: .authentication, change: .value),
            .init(setting: .headerHelper, change: .added),
            .init(setting: .header("Authorization"), change: .missing),
            .init(setting: .header("X-Team"), change: .value),
            .init(setting: .timeout("startup_timeout_sec"), change: .missing),
        ]
        XCTAssertEqual(differences, expected)
        // Values that may be secrets are compared, never carried.
        let dump = String(describing: inventory) + String(describing: all)
        for secret in ["synthetic-secret-value", "alpha-secret", "beta-secret", "/usr/local/bin/mint"] {
            XCTAssertFalse(dump.contains(secret), secret)
        }
    }

    func testSameNameDifferentEndpointIsANameClashInSeparateRows() async throws {
        try write(".codex/config.toml", "[mcp_servers.docs]\nurl = \"https://docs-a.example.invalid/mcp\"\n")
        try write(".claude.json", #"{"mcpServers": {"docs": {"type": "http", "url": "https://docs-b.example.invalid/mcp"}}}"#)
        let all = await groups()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(Set(all.map(\.identity)), [.single])
        XCTAssertTrue(all.allSatisfy(\.isNameClash))
        XCTAssertEqual(Set(all.compactMap(\.endpointLabel)), ["docs-a.example.invalid", "docs-b.example.invalid"])
        XCTAssertEqual(Set(all.map(\.id)).count, 2)
        let codexRow = try XCTUnwrap(all.first { $0.rows[.codex] != nil })
        XCTAssertNil(codexRow.rows[.claude])
        XCTAssertEqual(codexRow.states[.claude], .unavailable(code: AgentLibraryError.sameNameConflict.code),
                       "never a one-click overwrite of the other server")
        // "Use this version everywhere" leaves the other server alone.
        let plan = try await service.planMCPAlignment(source: .codex, name: "docs", sourceRevision: revision(.codex))
        XCTAssertEqual(plan.items.map(\.action), [.refused])
        XCTAssertEqual(plan.items.first?.code, AgentLibraryError.sameNameConflict.code)
        // Rename one of them: one write, the rest of the file kept.
        try write(".codex/config.toml", "# mine\n[mcp_servers.docs]\nurl = \"https://docs-a.example.invalid/mcp\"\n\n[other]\nx = 1\n")
        let renamed = try await service.renameMCPDefinition(target: .codex, name: "docs", newName: "docs-a",
                                                            expectedRevision: revision(.codex))
        XCTAssertEqual(renamed.changed, [.codex])
        let after = try text(".codex/config.toml")
        XCTAssertTrue(after.contains("[mcp_servers.docs-a]\nurl = \"https://docs-a.example.invalid/mcp\"\n"))
        XCTAssertFalse(after.contains("[mcp_servers.docs]\n"))
        XCTAssertTrue(after.hasPrefix("# mine\n"))
        XCTAssertTrue(after.contains("[other]\nx = 1\n"))
        let regrouped = await groups()
        XCTAssertEqual(regrouped.map(\.identity), [.single, .single])
        do {
            _ = try await service.renameMCPDefinition(target: .claude, name: "docs", newName: "",
                                                      expectedRevision: revision(.claude))
            XCTFail("expected a refusal")
        } catch { XCTAssertNotNil(error as? AgentLibraryError) }
    }

    func testUnknownEndpointsNeverJoinUnlessTheDefinitionsAreEqual() async throws {
        try write(".claude.json", #"{"mcpServers": {"run": {"command": "sh", "args": ["-c", "server-a"]}}}"#)
        try write(".cursor/mcp.json", #"{"mcpServers": {"run": {"command": "sh", "args": ["-c", "server-a"]}}}"#)
        try write(".grok/config.toml", "[mcp_servers.run]\ncommand = \"sh\"\nargs = [\"-c\", \"server-b\"]\n")
        let all = await groups()
        XCTAssertEqual(all.count, 2, "equal definitions share a row; an unknown endpoint that differs is its own")
        let shared = try XCTUnwrap(all.first { $0.rows[.claude] != nil })
        XCTAssertEqual(Set(shared.rows.keys), [.claude, .cursor])
        XCTAssertTrue(shared.isNameClash)
        XCTAssertEqual(shared.identity, .inSync)
        XCTAssertNil(shared.endpointLabel)
        XCTAssertEqual(shared.states[.grok], .unavailable(code: AgentLibraryError.sameNameConflict.code))
        let plan = try await service.planMCPAlignment(source: .claude, name: "run", sourceRevision: revision(.claude))
        XCTAssertEqual(plan.items.first { $0.target == .grok }?.action, .refused)
        XCTAssertEqual(plan.items.first { $0.target == .cursor }?.action, .unchanged)
    }

    func testSameEndpointUnderTwoNamesIsAHintOnly() async throws {
        try write(".codex/config.toml", "[mcp_servers.gh]\ncommand = \"npx\"\nargs = [\"-y\", \"@scope/server-github@1.2.3\"]\n")
        try write(".claude.json", #"{"mcpServers": {"github": {"command": "npx", "args": ["@scope/server-github"]}}}"#)
        let all = await groups()
        XCTAssertEqual(all.count, 2)
        let gh = try XCTUnwrap(all.first { $0.name == "gh" })
        XCTAssertEqual(gh.identity, .single)
        XCTAssertEqual(gh.sameServerNames, ["github"])
        XCTAssertEqual(gh.endpointLabel, "npx @scope/server-github")
        XCTAssertEqual(try XCTUnwrap(all.first { $0.name == "github" }).sameServerNames, ["gh"])
    }

    func testUseThisVersionEverywhereIsPlannedThenAppliedAsConfirmed() async throws {
        try write(".codex/config.toml", """
        [mcp_servers.api]
        url = "https://api.example.invalid/mcp"

        [mcp_servers.api.http_headers]
        Authorization = "Bearer synthetic-secret-value"

        """)
        try write(".claude.json", """
        {"mcpServers": {"api": {"type": "http", "url": "https://api.example.invalid/mcp", "headersHelper": "/usr/local/bin/mint"}}}
        """)
        try write(".cursor/mcp.json", #"{"mcpServers": {"api": {"url": "https://api.example.invalid/mcp"}}}"#)
        let plan = try await service.planMCPAlignment(source: .claude, name: "api", sourceRevision: revision(.claude))
        let codex = try XCTUnwrap(plan.items.first { $0.target == .codex })
        XCTAssertEqual(codex.action, .replace)
        XCTAssertTrue(codex.changes.contains(.init(setting: .headerHelper, change: .added)))
        XCTAssertTrue(codex.changes.contains(.init(setting: .header("Authorization"), change: .missing)))
        let cursor = try XCTUnwrap(plan.items.first { $0.target == .cursor })
        XCTAssertEqual(cursor.action, .refused)
        XCTAssertEqual(cursor.blockers.first?.setting, .headerHelper)
        XCTAssertFalse(String(describing: plan).contains("synthetic-secret-value"))
        // Anything changed after the preview: nothing is written.
        let stale = plan
        try write(".codex/config.toml", try text(".codex/config.toml") + "\n# touched\n")
        do { _ = try await service.applyMCPAlignment(stale); XCTFail("expected confirmationMismatch") }
        catch { XCTAssertEqual(error as? AgentLibraryError, .confirmationMismatch) }
        let fresh = try await service.planMCPAlignment(source: .claude, name: "api", sourceRevision: revision(.claude))
        let result = try await service.applyMCPAlignment(fresh)
        XCTAssertEqual(result.changed, [.codex])
        XCTAssertEqual(result.backups.count, 1)
        XCTAssertEqual(result.problems.first?.target, .cursor)
        let after = try text(".codex/config.toml")
        XCTAssertTrue(after.contains("http_headers_helper = \"/usr/local/bin/mint\""))
        XCTAssertFalse(after.contains("synthetic-secret-value"))
        XCTAssertTrue(after.hasSuffix("# touched\n"))
        let codexRow = try await row(.codex, "api")
        XCTAssertTrue(codexRow.projectionOwned)
        XCTAssertEqual(codexRow.matchingTargets, [.claude])
    }

    // MARK: Refusal reasons

    func testReferenceRefusalsNameTheKeyNeverTheValue() async throws {
        try write(".claude.json", """
        {"mcpServers": {"remote": {"type": "http", "url": "https://r.example.invalid/mcp",
          "headers": {"Authorization": "Bearer ${API_TOKEN}", "X-Trace": "x-${TRACE_ID}-y"}}}}
        """)
        let remote = try await row(.claude, "remote")
        let antigravity = try XCTUnwrap(remote.shareBlockers[.antigravity])
        XCTAssertEqual(Set(antigravity.map(\.setting)), [.header("Authorization"), .header("X-Trace")])
        XCTAssertTrue(antigravity.allSatisfy { $0.reason == .targetDoesNotExpand && $0.affectsAuthentication })
        XCTAssertEqual(remote.shareBlockers[.codex]?.map(\.setting), [.header("X-Trace")])
        XCTAssertEqual(remote.shareBlockers[.codex]?.first?.reason, .referenceShapeUnsupported)
        XCTAssertNil(remote.shareBlockers[.cursor])
        try write(".codex/config.toml", "[mcp_servers.own]\ncommand = \"tool\"\nfoo = 1\n")
        let own = try await row(.codex, "own")
        XCTAssertEqual(own.shareBlockers[.claude]?.first?.setting, .agentSetting("foo"))
        XCTAssertEqual(own.shareBlockers[.claude]?.first?.reason, .unknownSetting)
        XCTAssertEqual(own.shareBlockers[.claude]?.first?.affectsAuthentication, false)
        XCTAssertEqual(own.shareBlockers[.grok]?.first?.setting, .agentSetting("foo"))
        let inventory = await service.mcpInventory()
        let dump = String(describing: inventory)
        XCTAssertFalse(dump.contains("API_TOKEN") && dump.contains("Bearer"))
    }

    /// Every target an inventory reports as refused has at least one reason,
    /// and every itemised reason refuses: the two never disagree.
    func testBlockersAndUnsupportedTargetsAgree() async throws {
        try write(".claude.json", """
        {"mcpServers": {
          "a": {"command": "npx", "args": ["-y", "pkg"], "env": {"TOKEN": "${TOKEN}", "MODE": "x-${MODE}"}},
          "b": {"type": "sse", "url": "https://b.example.invalid/sse", "headers": {"A": "${A:-none}"}},
          "c": {"type": "http", "url": "https://c.example.invalid/mcp", "headersHelper": "mint", "timeout": 5},
          "Bad Name": {"command": "tool"}
        }}
        """)
        try write(".codex/config.toml", """
        [mcp_servers.d]
        url = "https://d.example.invalid/mcp"
        bearer_token_env_var = "D_TOKEN"
        enabled = false
        tool_timeout_sec = 9

        """)
        let inventory = await service.mcpInventory()
        XCTAssertFalse(inventory.definitions.isEmpty)
        for row in inventory.definitions {
            XCTAssertEqual(Set(row.unsupportedTargets.keys), Set(row.shareBlockers.keys), row.name)
            for (target, blockers) in row.shareBlockers {
                XCTAssertFalse(blockers.isEmpty)
                XCTAssertTrue(blockers.allSatisfy { $0.target == target })
            }
        }
    }

    // MARK: Review findings

    /// The same `${…}` helper text runs differently in Codex (left to the
    /// shell) and Claude Code (expanded first): different settings, never
    /// an unchanged share.
    func testSameHelperTextWithDifferentExpansionIsADifferentSetting() async throws {
        try write(".codex/config.toml", "[mcp_servers.api]\nurl = \"https://api.example.invalid/mcp\"\n"
            + "http_headers_helper = \"${TOOLS_DIR}/mint\"\n")
        try write(".claude.json", #"{"mcpServers": {"api": {"type": "http", "url": "https://api.example.invalid/mcp", "headersHelper": "${TOOLS_DIR}/mint"}}}"#)
        let codex = try await row(.codex, "api")
        XCTAssertTrue(codex.matchingTargets.isEmpty)
        let all = await groups()
        let group = try XCTUnwrap(all.first)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(group.identity, .differentSettings)
        XCTAssertEqual(group.differences[.claude], [.init(setting: .headerHelper, change: .kind)])
        let before = try text(".claude.json")
        let shared = try await service.shareMCPDefinition(source: .codex, name: "api", sourceRevision: revision(.codex),
                                                          targets: [.claude: revision(.claude)])
        XCTAssertTrue(shared.unchanged.isEmpty)
        XCTAssertEqual(shared.problems.first?.blockers.first?.reason, .helperExpansionDiffers)
        XCTAssertEqual(try text(".claude.json"), before)
        let plan = try await service.planMCPAlignment(source: .codex, name: "api", sourceRevision: revision(.codex))
        XCTAssertEqual(plan.items.first?.action, .refused)
        XCTAssertEqual(plan.items.first?.blockers.first?.reason, .helperExpansionDiffers)
        // Grok expands as Claude Code does: the same text is the same helper.
        XCTAssertTrue(AgentLibraryService.sameHelper(
            AgentMCPDefinition(name: "a", transport: .http, url: "https://x.invalid", sourceTarget: .claude, headersHelper: "${A}"),
            AgentMCPDefinition(name: "a", transport: .http, url: "https://x.invalid", sourceTarget: .grok, headersHelper: "${A}")))
    }

    /// Replacement semantics: settings only the target has are removed, and
    /// the preview lists exactly what the write changes.
    func testURLPackageSpecsAndValuedNodeOptionsAreUnknown() {
        let tarball = endpoint("npx", ["-y", "https://packages.example.invalid/mcp.tgz?ticket=private-ticket"])
        XCTAssertFalse(tarball.label?.contains("ticket") ?? false)
        XCTAssertFalse(tarball.matches(tarball), "a URL spec is unknown and matches nothing")
        XCTAssertFalse(endpoint("npx", ["github:example/mcp"]).matches(endpoint("npx", ["github:example/mcp"])))
        for spec in ["@scope/mcp@github:example/mcp", "@scope/mcp@npm:other", "@scope/mcp@file:../mcp"] {
            XCTAssertFalse(endpoint("npx", [spec]).matches(endpoint("npx", ["@scope/mcp"])), spec)
        }
        XCTAssertTrue(endpoint("npx", ["-y", "@scope/mcp@1.2.3"]).matches(endpoint("npx", ["@scope/mcp"])))
        let a = endpoint("node", ["--env-file", "/tmp/shared.env", "/srv/server-a.js"])
        let b = endpoint("node", ["--env-file", "/tmp/shared.env", "/srv/server-b.js"])
        XCTAssertFalse(a.matches(b), "a valued option without = leaves the script unknown")
        XCTAssertTrue(endpoint("node", ["--env-file=/tmp/a.env", "/srv/s.js"])
            .matches(endpoint("node", ["--no-warnings", "/srv/s.js"])))
    }

    func testHeadersDifferingOnlyByCaseAreAllCompared() {
        let source = AgentMCPDefinition(name: "a", transport: .http, url: "https://x.invalid", headers: ["X-Auth": "a"])
        let target = AgentMCPDefinition(name: "a", transport: .http, url: "https://x.invalid",
                                        headers: ["X-Auth": "a", "x-auth": "a"])
        let changes = AgentLibraryService.differences(base: target, compared: source)
        XCTAssertTrue(changes.contains { $0.setting == .header("X-Auth") || $0.setting == .header("x-auth") },
                      "removing a case-colliding duplicate is a change the preview must show")
        XCTAssertTrue(AgentLibraryService.differences(base: source, compared: source).isEmpty)
    }

    func testAlignmentRemovesTargetOnlySettingsAndPreviewMatchesTheWrite() async throws {
        try write(".claude.json", #"{"mcpServers": {"api": {"type": "http", "url": "https://api.example.invalid/mcp", "headersHelper": "mint"}}}"#)
        try write(".grok/config.toml", """
        # mine
        [mcp_servers.api]
        url = "https://api.example.invalid/mcp"
        headers_helper = "mint"
        enabled = false
        tool_timeout_sec = 9
        trust = "x"

        [other]
        y = 2

        """)
        let plan = try await service.planMCPAlignment(source: .claude, name: "api", sourceRevision: revision(.claude))
        let grok = try XCTUnwrap(plan.items.first { $0.target == .grok })
        XCTAssertEqual(grok.action, .replace, "never 'unchanged' while differences remain")
        XCTAssertEqual(Set(grok.changes), [.init(setting: .enabled, change: .value),
                                           .init(setting: .timeout("tool_timeout_sec"), change: .missing),
                                           .init(setting: .agentSetting("trust"), change: .missing)])
        let result = try await service.applyMCPAlignment(plan)
        XCTAssertEqual(result.changed, [.grok])
        let after = try text(".grok/config.toml")
        XCTAssertEqual(after, "# mine\n[mcp_servers.api]\nurl = \"https://api.example.invalid/mcp\"\nheaders_helper = \"mint\"\n\n[other]\ny = 2\n")
        let regrouped = await groups()
        XCTAssertEqual(regrouped.first?.identity, .inSync)
        let again = try await service.planMCPAlignment(source: .claude, name: "api", sourceRevision: revision(.claude))
        XCTAssertEqual(again.items.map(\.action), [.unchanged])
    }

    /// A partition can be a name clash and differ inside at once; alignment
    /// stays available within it.
    func testNameClashPartitionCanAlsoHaveDifferentSettings() async throws {
        try write(".codex/config.toml", "[mcp_servers.docs]\nurl = \"https://docs-a.example.invalid/mcp\"\nstartup_timeout_sec = 20\n")
        try write(".grok/config.toml", "[mcp_servers.docs]\nurl = \"https://docs-a.example.invalid/mcp\"\n")
        try write(".claude.json", #"{"mcpServers": {"docs": {"type": "http", "url": "https://docs-b.example.invalid/mcp"}}}"#)
        let all = await groups()
        XCTAssertEqual(all.count, 2)
        XCTAssertTrue(all.allSatisfy(\.isNameClash))
        let a = try XCTUnwrap(all.first { $0.rows[.codex] != nil })
        XCTAssertEqual(Set(a.rows.keys), [.codex, .grok])
        XCTAssertEqual(a.identity, .differentSettings)
        XCTAssertEqual(a.differences[.grok], [.init(setting: .timeout("startup_timeout_sec"), change: .missing)])
        XCTAssertEqual(a.states[.claude], .unavailable(code: AgentLibraryError.sameNameConflict.code))
        let plan = try await service.planMCPAlignment(source: .grok, name: "docs", sourceRevision: revision(.grok))
        XCTAssertEqual(plan.items.first { $0.target == .codex }?.action, .replace)
        XCTAssertEqual(plan.items.first { $0.target == .claude }?.action, .refused)
        XCTAssertEqual(try XCTUnwrap(all.first { $0.rows[.claude] != nil }).identity, .single)
    }

    /// An agent holding another server under the name reports the clash,
    /// even when a share there would also trip over a setting.
    func testSameNameConflictTakesPrecedenceOverShareBlockers() async throws {
        try write(".codex/config.toml", "[mcp_servers.docs]\nurl = \"https://docs-a.example.invalid/mcp\"\nhttp_headers_helper = \"mint\"\n")
        try write(".cursor/mcp.json", #"{"mcpServers": {"docs": {"url": "https://docs-b.example.invalid/mcp"}}}"#)
        let all = await groups()
        let codex = try XCTUnwrap(all.first { $0.rows[.codex] != nil })
        XCTAssertNotNil(codex.blockers[.cursor], "a share into Cursor would also be refused for the helper")
        XCTAssertEqual(codex.states[.cursor], .unavailable(code: AgentLibraryError.sameNameConflict.code))
    }

    func testOnlyRealPythonInterpretersAreTreatedAsPython() {
        for interpreter in ["python", "python3", "python3.12", "pythonw", "/usr/bin/python3.12", "python3w"] {
            XCTAssertTrue(endpoint(interpreter, ["-m", "srv"]).matches(endpoint("python", ["-m", "srv"])), interpreter)
        }
        let server = endpoint("python-server", ["-m", "srv"])
        XCTAssertEqual(server.kind, .command)
        XCTAssertFalse(server.matches(endpoint("python", ["-m", "srv"])))
        XCTAssertEqual(server.label, "python-server")
        XCTAssertFalse(endpoint("pythonic", []).matches(endpoint("python", [])))
        XCTAssertFalse(endpoint("python3.12.1x", []).matches(endpoint("python", [])))
    }
}
