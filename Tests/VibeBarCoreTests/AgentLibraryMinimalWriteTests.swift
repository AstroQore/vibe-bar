import XCTest
@testable import VibeBarCore

/// The Library changes only the entry it means to change. Every test runs in
/// a synthetic home against hand-formatted fixtures.
final class AgentLibraryMinimalWriteTests: XCTestCase {
    var home: URL!
    var service: AgentLibraryService!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("VibeBarMinimal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        service = try AgentLibraryService(homeDirectory: home)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    func write(_ path: String, _ data: Data) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    func bytes(_ path: String) throws -> Data { try Data(contentsOf: home.appendingPathComponent(path)) }
    func revision(_ target: AgentLibraryTarget) async throws -> String {
        let file = await service.mcpInventory().files.first { $0.target == target }
        XCTAssertEqual(file?.status, file?.revision == "missing" ? .missing : .ready, "\(target)")
        return try XCTUnwrap(file).revision
    }

    // MARK: Fixtures

    /// Hand-formatted files the way people and other tools leave them:
    /// unusual indentation, unsorted keys, escapes, comments where the
    /// agent reads them, other settings around the servers.
    static let fixtures: [(AgentLibraryTarget, String)] = [
        (.claude, """
        {
           "numStartups": 42,
           "theme": "dark",
           "projects": {
              "/Users/example/p": {"allowedTools": [], "lastCost": 1.50, "exampleFiles": ["a\\/b.swift"]}
           },
           "mcpServers": {
              "zeta": {
                 "command": "npx",
                 "args": ["-y", "zeta-mcp"],
                 "env": {"GREETING": "caf\\u00e9 \\ud83d\\ude00"}
              },
              "alpha": { "type": "http", "url": "https://example.invalid/a" }
           },
           "userID": "synthetic"
        }

        """),
        (.cursor, "{\n\t\"mcpServers\": {\n\t\t\"docs\": {\n\t\t\t\"url\": \"https://example.invalid/docs\",\n"
            + "\t\t\t\"headers\": { \"X-Team\" : \"a\\/b\" }\n\t\t}\n\t}\n}\n"),
        (.gemini, """
        // Gemini CLI settings
        {
          "theme": "Default", // the theme
          /* servers below */
          "mcpServers": {
            "fs": {
              "command": "node", // local
              "args": ["fs.js"]
            } // end fs
          },
          "selectedAuthType": "oauth-personal"
        }

        """),
        (.antigravity, #"{"mcpServers": {"remote": {"serverUrl": "https://example.invalid/r", "headers": {"A": "1"}}}}"# + "\n"),
        (.muse, """
        {
            "schema_version": 1,
            "mcpServers": {
                "local": {"command": "muse-tool", "mode": "optional"}
            },
            "theme": {"name": "caf\\u00e9"}
        }

        """),
        (.codex, """
        # Codex config
        model = "gpt-synthetic"   # model
        "approval_policy" = "never"

        [mcp_servers.zeta]
        command   =   "npx"   # spaced
        args = [
          "-y",
          "zeta-mcp",
        ]
        env = { GREETING = "caf\\u00e9" }

        [mcp_servers."dotted.name"]
        url = "https://example.invalid/d"

        # projects
        [projects."/Users/example/p"]
        trust_level = "trusted"

        """),
        (.grok, """
        [ui]
        theme = "dark"

        [mcp_servers.xcode]
        command = "xcrun"
        args = [
            "mcpbridge",
        ]
        enabled = true

        """),
        (.mistralVibe, """
        active_model = "synthetic"

        [[mcp_servers]]
        name = "alpha"   # first
        transport = "stdio"
        command = "uvx"

        [tools]
        enabled = true

        """),
    ]

    static func variants(_ text: String) -> [(String, Data)] {
        var noFinal = text
        while noFinal.hasSuffix("\n") { noFinal.removeLast() }
        return [("lf", Data(text.utf8)),
                ("crlf", Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)),
                ("no final newline", Data(noFinal.utf8)),
                ("bom", Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8))]
    }

    /// The bytes both versions share at the start and at the end, and what
    /// lies between in each.
    static func middle(_ old: Data, _ new: Data) -> (old: String, new: String) {
        let a = [UInt8](old), b = [UInt8](new)
        var prefix = 0
        while prefix < min(a.count, b.count), a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(a.count, b.count) - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        return (String(decoding: a[prefix..<(a.count - suffix)], as: UTF8.self),
                String(decoding: b[prefix..<(b.count - suffix)], as: UTF8.self))
    }
    /// Lines removed and added between two texts (longest common subsequence).
    static func lineDiff(_ old: String, _ new: String) -> (removed: [String], added: [String]) {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var removed: [String] = [], added: [String] = []
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] { i += 1; j += 1 }
            else if j < b.count, i == a.count || table[i][j + 1] >= table[i + 1][j] { added.append(b[j]); j += 1 }
            else { removed.append(a[i]); i += 1 }
        }
        return (removed, added)
    }

    // MARK: Add, edit, remove on every target

    func testEachTargetChangesOnlyTheEntryAndAddThenRemoveRestoresTheBytes() async throws {
        for (target, fixture) in Self.fixtures {
            for (variant, original) in Self.variants(fixture) {
                let label = "\(target) \(variant)"
                try write(target.mcpRelativePath, original)
                // Add.
                let added = AgentMCPDefinition(name: "added", command: "uvx", args: ["added-mcp"], environment: ["K": "v"])
                let save = try await service.saveMCPDefinition(target: target, definition: added,
                                                               expectedRevision: try await revision(target))
                XCTAssertEqual(save.changed, [target], label)
                let afterAdd = try bytes(target.mcpRelativePath)
                let change = Self.middle(original, afterAdd)
                if target.isTOML {
                    // Only whole new lines: the server's table(s) and the blank line before them.
                    XCTAssertTrue(change.old.isEmpty, "\(label): \(change)")
                    XCTAssertTrue(change.new.contains("added"), label)
                } else {
                    // A comma after the previous member, anything that stood after
                    // it on its line, then the new member; nothing else.
                    XCTAssertFalse(change.old.contains("\n"), "\(label): \(change)")
                    XCTAssertTrue(change.new.hasPrefix(","), "\(label): \(change)")
                    XCTAssertTrue(change.new.dropFirst().hasPrefix(change.old), "\(label): \(change)")
                    XCTAssertTrue(change.new.contains("\"added\""), label)
                }
                let addedText = String(decoding: afterAdd, as: UTF8.self)
                if variant == "crlf" {
                    XCTAssertEqual(addedText.components(separatedBy: "\n").count,
                                   addedText.components(separatedBy: "\r\n").count, "\(label): \(addedText)")
                }
                if variant == "no final newline" { XCTAssertFalse(addedText.hasSuffix("\n"), label) }
                if variant == "bom" { XCTAssertTrue(afterAdd.starts(with: [0xEF, 0xBB, 0xBF]), label) }
                let read = try await service.readMCPDefinition(target: target, name: "added",
                                                               expectedRevision: try await revision(target)).definition
                XCTAssertEqual(read.command, "uvx", label)
                XCTAssertEqual(read.args, ["added-mcp"], label)
                XCTAssertEqual(read.environment, ["K": "v"], label)
                // Saving the same entry again changes nothing.
                let again = try await service.saveMCPDefinition(target: target, definition: added,
                                                                expectedRevision: try await revision(target),
                                                                replaceExisting: true)
                XCTAssertEqual(again.unchanged, [target], label)
                XCTAssertEqual(try bytes(target.mcpRelativePath), afterAdd, label)
                // Edit one field: one line changes.
                var form = try await service.readMCPDefinitionForEditing(target: target, name: "added",
                                                                        expectedRevision: try await revision(target)).definition
                form.command = "uvx-next"
                _ = try await service.saveMCPDefinition(target: target, definition: form,
                                                        expectedRevision: try await revision(target), replaceExisting: true)
                let afterEdit = try bytes(target.mcpRelativePath)
                let diff = Self.lineDiff(addedText, String(decoding: afterEdit, as: UTF8.self))
                XCTAssertEqual(diff.removed.count, 1, "\(label): \(diff)")
                XCTAssertEqual(diff.added.count, 1, "\(label): \(diff)")
                XCTAssertEqual(diff.added.first?.replacingOccurrences(of: "uvx-next", with: "uvx"), diff.removed.first, label)
                // Remove: the original bytes come back.
                _ = try await service.deleteMCPDefinition(target: target, name: "added",
                                                          expectedRevision: try await revision(target))
                let afterRemove = try bytes(target.mcpRelativePath)
                XCTAssertEqual(afterRemove, original, "\(label):\n\(String(decoding: afterRemove, as: UTF8.self))")
            }
        }
    }

    /// Editing a server the user wrote keeps its key order, spacing, comments
    /// and the keys the Library does not own; only the changed value moves.
    func testEditingAUserEntryChangesOnlyTheDifferingValue() async throws {
        for (target, name) in [(AgentLibraryTarget.claude, "zeta"), (.codex, "zeta"), (.gemini, "fs"), (.muse, "local")] {
            let fixture = Self.fixtures.first { $0.0 == target }!.1
            try write(target.mcpRelativePath, Data(fixture.utf8))
            var form = try await service.readMCPDefinitionForEditing(target: target, name: name,
                                                                    expectedRevision: try await revision(target)).definition
            let old = try XCTUnwrap(form.command)
            form.command = old + "-next"
            _ = try await service.saveMCPDefinition(target: target, definition: form,
                                                    expectedRevision: try await revision(target), replaceExisting: true)
            let after = String(decoding: try bytes(target.mcpRelativePath), as: UTF8.self)
            XCTAssertEqual(after, fixture.replacingOccurrences(of: "\"" + old + "\"", with: "\"" + old + "-next\""), "\(target)")
        }
    }

    func testAddingToAHandFormattedFileMatchesItsStyle() async throws {
        try write(".claude.json", Data(Self.fixtures[0].1.utf8))
        _ = try await service.saveMCPDefinition(target: .claude, definition: .init(name: "added", command: "uvx", args: ["a"]),
                                                expectedRevision: try await revision(.claude))
        let claude = String(decoding: try bytes(".claude.json"), as: UTF8.self)
        XCTAssertTrue(claude.contains("""
              "alpha": { "type": "http", "url": "https://example.invalid/a" },
              "added": {
                 "command": "uvx",
                 "args": [
                    "a"
                 ]
              }
           },
        """), claude)
        // Claude Code reads an entry without `type` as stdio: none is added.
        XCTAssertFalse(claude.contains(#""type": "stdio""#))

        try write(".codex/config.toml", Data(Self.fixtures.first { $0.0 == .codex }!.1.utf8))
        _ = try await service.saveMCPDefinition(target: .codex, definition: .init(name: "added", command: "uvx", args: ["a"],
                                                                                   environment: ["K": "v"]),
                                                expectedRevision: try await revision(.codex))
        let codex = String(decoding: try bytes(".codex/config.toml"), as: UTF8.self)
        XCTAssertTrue(codex.contains("""
        url = "https://example.invalid/d"

        [mcp_servers.added]
        command = "uvx"
        args = ["a"]

        [mcp_servers.added.env]
        K = "v"

        # projects
        """), codex)

        try write(".grok/config.toml", Data(Self.fixtures.first { $0.0 == .grok }!.1.utf8))
        _ = try await service.saveMCPDefinition(target: .grok, definition: .init(name: "added", command: "uvx", args: ["a"]),
                                                expectedRevision: try await revision(.grok))
        XCTAssertTrue(String(decoding: try bytes(".grok/config.toml"), as: UTF8.self)
            .hasSuffix("enabled = true\n\n[mcp_servers.added]\ncommand = \"uvx\"\nargs = [\n    \"a\",\n]\n"))
    }

    /// A key the agent needs is written; one it does not need is not, and
    /// one the user's entry has stays.
    func testOnlyKeysTheTargetNeedsAreAdded() async throws {
        let stdio = AgentMCPDefinition(name: "s", command: "uvx")
        let http = AgentMCPDefinition(name: "h", transport: .http, url: "https://example.invalid/h")
        let sse = AgentMCPDefinition(name: "e", transport: .sse, url: "https://example.invalid/e")
        func entry(_ target: AgentLibraryTarget, _ name: String) throws -> [String: AgentLibraryValue] {
            let root = try JSONDecoder().decode([String: AgentLibraryValue].self, from: bytes(target.mcpRelativePath))
            return try XCTUnwrap(root["mcpServers"]?.object?[name]?.object)
        }
        for definition in [stdio, http, sse] {
            _ = try await service.saveMCPDefinition(target: .claude, definition: definition, expectedRevision: try await revision(.claude))
        }
        XCTAssertNil(try entry(.claude, "s")["type"])
        XCTAssertEqual(try entry(.claude, "h")["type"], .string("http"))
        XCTAssertEqual(try entry(.claude, "e")["type"], .string("sse"))
        for definition in [stdio, http, sse] {
            _ = try await service.saveMCPDefinition(target: .cursor, definition: definition, expectedRevision: try await revision(.cursor))
        }
        XCTAssertNil(try entry(.cursor, "s")["type"])
        XCTAssertNil(try entry(.cursor, "h")["type"])
        XCTAssertEqual(try entry(.cursor, "e")["type"], .string("sse"))
        for definition in [stdio, http] {
            _ = try await service.saveMCPDefinition(target: .muse, definition: definition, expectedRevision: try await revision(.muse))
        }
        XCTAssertNil(try entry(.muse, "s")["transport"])
        XCTAssertEqual(try entry(.muse, "h")["transport"], .string("streamable_http"))
        // The user's own explicit spelling stays through an edit.
        try write(".claude.json", Data(#"{"mcpServers": {"s": {"type": "stdio", "command": "uvx"}}}"#.utf8))
        try write(".config/muse/settings.json", Data(#"{"mcpServers": {"s": {"transport": "stdio", "command": "uvx"}}}"#.utf8))
        for target in [AgentLibraryTarget.claude, .muse] {
            var form = try await service.readMCPDefinitionForEditing(target: target, name: "s",
                                                                    expectedRevision: try await revision(target)).definition
            form.args = ["x"]
            _ = try await service.saveMCPDefinition(target: target, definition: form,
                                                    expectedRevision: try await revision(target), replaceExisting: true)
        }
        XCTAssertEqual(try entry(.claude, "s")["type"], .string("stdio"))
        XCTAssertEqual(try entry(.muse, "s")["transport"], .string("stdio"))
    }

    // MARK: Comments inside a changed value

    /// A multi-line array keeps its bracket lines, every surviving element's
    /// line and every comment; a layout it cannot edit line by line still
    /// keeps its comments.
    func testAMultilineTOMLArrayKeepsItsComments() async throws {
        let file = "[mcp_servers.x]\ncommand = \"npx\"\nargs = [  # note\n  \"-y\",  # flag\n  \"pkg\",\n]  # end\n"
        func edit(_ args: [String]) async throws -> String {
            try write(".codex/config.toml", Data(file.utf8))
            var form = try await service.readMCPDefinitionForEditing(target: .codex, name: "x",
                                                                    expectedRevision: try await revision(.codex)).definition
            form.args = args
            _ = try await service.saveMCPDefinition(target: .codex, definition: form,
                                                    expectedRevision: try await revision(.codex), replaceExisting: true)
            let text = String(decoding: try bytes(".codex/config.toml"), as: UTF8.self)
            let read = try await service.readMCPDefinition(target: .codex, name: "x", expectedRevision: try await revision(.codex))
            XCTAssertEqual(read.definition.args, args, text)
            return text
        }
        var text = try await edit(["-y", "pkg", "--verbose"])
        XCTAssertEqual(text, file.replacingOccurrences(of: "  \"pkg\",\n", with: "  \"pkg\",\n  \"--verbose\",\n"))
        text = try await edit(["pkg"])
        XCTAssertEqual(text, file.replacingOccurrences(of: "  \"-y\",  # flag\n", with: ""))
        text = try await edit(["-x", "pkg"])
        XCTAssertEqual(text, file.replacingOccurrences(of: "  \"-y\",  # flag", with: "  \"-x\", # flag"))
        text = try await edit(["--only"])
        XCTAssertTrue(text.contains("args = [  # note\n  \"--only\", # flag\n]  # end\n"), text)
        // Two elements on a line: rewritten, but no comment is dropped.
        let packed = "[mcp_servers.x]\ncommand = \"npx\"\nargs = [ # note\n  \"a\", \"b\", # pair\n]\n"
        try write(".codex/config.toml", Data(packed.utf8))
        var form = try await service.readMCPDefinitionForEditing(target: .codex, name: "x",
                                                                expectedRevision: try await revision(.codex)).definition
        form.args = ["c"]
        _ = try await service.saveMCPDefinition(target: .codex, definition: form,
                                                expectedRevision: try await revision(.codex), replaceExisting: true)
        let after = String(decoding: try bytes(".codex/config.toml"), as: UTF8.self)
        XCTAssertTrue(after.contains("# note") && after.contains("# pair") && after.contains(#"args = ["c"]"#), after)
        let reread = try await service.readMCPDefinition(target: .codex, name: "x", expectedRevision: try await revision(.codex))
        XCTAssertEqual(reread.definition.args, ["c"])
    }

    /// An empty object holding only a comment takes its first member without
    /// the comment running on into the closing brace.
    func testAnEmptyJSONCObjectWithOnlyACommentTakesItsFirstMember() async throws {
        for text in ["{\n  \"mcpServers\": { // none yet\n  }\n}\n", "{\n  \"mcpServers\": { /* none yet */ }\n}\n",
                     "{\"mcpServers\": { /* none */ }}"] {
            try write(".gemini/settings.json", Data(text.utf8))
            let result = try await service.saveMCPDefinition(target: .gemini, definition: .init(name: "a", command: "uvx"),
                                                             expectedRevision: try await revision(.gemini))
            XCTAssertEqual(result.changed, [.gemini], text)
            let after = String(decoding: try bytes(".gemini/settings.json"), as: UTF8.self)
            XCTAssertTrue(after.contains("none"), after)
            let read = try await service.readMCPDefinition(target: .gemini, name: "a", expectedRevision: try await revision(.gemini))
            XCTAssertEqual(read.definition.command, "uvx", after)
            _ = try await service.deleteMCPDefinition(target: .gemini, name: "a", expectedRevision: try await revision(.gemini))
            let removed = String(decoding: try bytes(".gemini/settings.json"), as: UTF8.self)
            XCTAssertTrue(removed.contains("none"), removed)
            // The comment had a line of its own: the original bytes come back.
            if text.contains("//") { XCTAssertEqual(removed, text) }
        }
    }

    // MARK: Refusals

    func testTextThatIsNotJSONOrHasCommentsTheAgentRejectsIsRefused() async throws {
        let comment = "{\n  // note\n  \"mcpServers\": {}\n}\n"
        for (target, text, readable) in [(AgentLibraryTarget.claude, comment, false), (.cursor, comment, false),
                                          (.gemini, comment, true), (.gemini, "{ /* open\n \"mcpServers\": {} }", false),
                                          (.claude, "[]", false), (.claude, "", false)] {
            try write(target.mcpRelativePath, Data(text.utf8))
            let file = await service.mcpInventory().files.first { $0.target == target }
            XCTAssertEqual(file?.status, readable ? .ready : .invalid, "\(target) \(text)")
        }
        // Foundation's decoder reads a trailing comma, as the inventory always
        // has; no agent here does, so a write never builds on one.
        for target in [AgentLibraryTarget.muse, .gemini] {
            let text = #"{"mcpServers": {"a": {"command": "x"},}}"#
            try write(target.mcpRelativePath, Data(text.utf8))
            await assertThrows(.invalidDocument) {
                _ = try await self.service.saveMCPDefinition(target: target, definition: .init(name: "b", command: "z"),
                                                             expectedRevision: try await self.revision(target))
            }
            XCTAssertEqual(try bytes(target.mcpRelativePath), Data(text.utf8))
        }
        // A server named twice cannot be edited without guessing which one counts.
        try write(".cursor/mcp.json", Data(#"{"mcpServers": {"a": {"command": "x"}, "a": {"command": "y"}}}"#.utf8))
        await assertThrows(.ambiguousDefinition) {
            _ = try await self.service.saveMCPDefinition(target: .cursor, definition: .init(name: "b", command: "z"),
                                                         expectedRevision: try await self.revision(.cursor))
        }
        XCTAssertEqual(try bytes(".cursor/mcp.json"), Data(#"{"mcpServers": {"a": {"command": "x"}, "a": {"command": "y"}}}"#.utf8))
    }

    func assertThrows(_ code: AgentLibraryError, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("expected " + code.rawValue) }
        catch { XCTAssertEqual(error as? AgentLibraryError, code) }
    }

    // MARK: Hooks

    func testHookShareAndWithdrawalTouchOnlyTheirEntry() async throws {
        let files: [(AgentLibraryTarget, String)] = [
            (.claude, """
            {
                "permissions": {"allow": ["Bash(ls:*)"]},
                "hooks": {
                    "Stop": [
                        {"hooks": [{"type": "command", "command": "echo mine"}]}
                    ]
                },
                "model": "opus"
            }

            """),
            (.codex, "{\r\n  \"hooks\": {}\r\n}"),
            (.cursor, #"{"version": 1, "hooks": {"stop": [{"command": "echo mine"}]}}"#),
        ]
        let definition = AgentHookDefinition(name: "notify", event: .portable(.turnEnd), command: "echo done", timeout: 5)
        let store = await service.hookLibraryInventory().storeRevision
        _ = try await service.saveHook(definition, expectedStoreRevision: store, isNew: true)
        for (target, text) in files {
            let path = AgentHookFormat.format(target)!.relativePath
            try write(path, Data(text.utf8))
            let plan = try await service.planHookShare(id: definition.id, targets: [target])
            let shared = try await service.applyHookPlan(plan)
            XCTAssertEqual(shared.changed, [target], "\(target) \(shared.problems.map(\.code))")
            let afterShare = try bytes(path)
            let change = Self.middle(Data(text.utf8), afterShare)
            XCTAssertTrue(change.new.contains("echo done"), "\(target): \(change)")
            XCTAssertFalse(change.old.contains("echo mine") || change.new.contains("echo mine"), "\(target): \(change)")
            let withdrawal = try await service.planHookWithdrawal(id: definition.id, target: target)
            _ = try await service.applyHookPlan(withdrawal)
            let afterWithdrawal = try bytes(path)
            XCTAssertEqual(afterWithdrawal, Data(text.utf8), "\(target):\n\(String(decoding: afterWithdrawal, as: UTF8.self))")
        }
    }

    /// Damaged text is refused with an error, never a trap: every fixture
    /// with bytes cut, doubled or replaced, read and written through both
    /// editors.
    func testDamagedFilesAreRefusedNeverTrapped() throws {
        var generator = Generator(state: 0xBAD)
        let alphabet = Array("{}[]\",:/*\\\n\r =#'.a1-".utf8)
        let entry: [String: AgentLibraryValue] = ["command": .string("uvx"), "args": .array([.string("a")]),
                                                  "env": .object(["K": .string("v")])]
        for _ in 0..<1500 {
            let (target, fixture) = Self.fixtures[generator.next(Self.fixtures.count)]
            var bytes = [UInt8](fixture.utf8)
            for _ in 0..<(1 + generator.next(3)) where !bytes.isEmpty {
                let at = generator.next(bytes.count)
                switch generator.next(3) {
                case 0: bytes.remove(at: at)
                case 1: bytes.insert(alphabet[generator.next(alphabet.count)], at: at)
                default: bytes[at] = alphabet[generator.next(alphabet.count)]
                }
            }
            let data = Data(bytes)
            if target.isTOML {
                guard let toml = try? AgentLibraryTOML(data, arrayTables: target.tomlArrayTables) else { continue }
                for name in Array(toml.entries.keys) + ["added"] {
                    _ = try? toml.replacing(name, fields: entry, multilineArrays: target == .grok)
                    _ = try? toml.replacing(name, fields: nil)
                    if var fields = toml.entries[name] {
                        fields["args"] = .array([.string("b"), .string("c")])
                        _ = try? toml.replacing(name, fields: fields)
                    }
                }
            } else {
                guard let json = try? AgentLibraryJSONText(data, allowComments: target.allowsJSONComments) else { continue }
                var root = json.value
                var servers = root["mcpServers"]?.object ?? [:]
                servers["added"] = .object(entry)
                root["mcpServers"] = .object(servers)
                _ = try? json.patched(root)
                root.removeValue(forKey: root.keys.sorted().first ?? "")
                _ = try? json.patched(root)
            }
        }
    }

    // MARK: Property: generated documents

    struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
        mutating func bool() -> Bool { next(2) == 0 }
        static let words = ["a", "zeta", "caf\u{e9}", "quote\"d", "back\\slash", "sl/ash", "tab\tx", "\u{1F600}", "line\nbreak", "_x"]
        mutating func key(_ taken: Set<String>) -> String {
            var key = Self.words[next(Self.words.count)] + String(next(50))
            while taken.contains(key) { key += "x" }
            return key
        }
        mutating func value(_ depth: Int) -> AgentLibraryValue {
            switch next(depth > 2 ? 4 : 6) {
            case 0: return .string(Self.words[next(Self.words.count)])
            case 1: return .integer(Int64(next(2000)) - 1000)
            case 2: return .bool(bool())
            case 3: return .null
            case 4:
                return .array((0..<next(4)).map { _ in value(depth + 1) })
            default:
                var members: [String: AgentLibraryValue] = [:]
                for _ in 0..<next(5) { members[key(Set(members.keys))] = value(depth + 1) }
                return .object(members)
            }
        }
    }

    struct Layout {
        var unit = "  ", newline = "\n", colon = ": ", pretty = true, comments = false
        /// Member order as written (the decoded value has none).
        var order: [String: [String]] = [:]
    }

    /// Writes `value` the way a hand or a tool might: in a random member
    /// order, with the layout's indentation, line ending and spacing, and
    /// trailing comments after members where comments are allowed.
    static func emit(_ value: AgentLibraryValue, indent: String, layout: Layout, generator: inout Generator) throws -> String {
        let editor = AgentLibraryJSONText.Editor(style: .fresh)
        func items(_ list: [(String?, AgentLibraryValue)], open: String, close: String) throws -> String {
            if list.isEmpty { return open + close }
            let child = indent + layout.unit
            var out = open
            for (index, item) in list.enumerated() {
                let key = try item.0.map { String(decoding: try editor.string($0), as: UTF8.self) + layout.colon } ?? ""
                let text = try emit(item.1, indent: child, layout: layout, generator: &generator)
                let comma = index < list.count - 1 ? "," : ""
                if layout.pretty {
                    out += layout.newline + child + key + text + comma
                    if layout.comments, generator.next(3) == 0 { out += " // note " + String(index) }
                } else {
                    out += key + text + (comma.isEmpty ? "" : comma + (layout.colon.hasSuffix(" ") ? " " : ""))
                }
            }
            return out + (layout.pretty ? layout.newline + indent : "") + close
        }
        switch value {
        case .object(let members):
            var keys = Array(members.keys).sorted()
            for index in keys.indices.reversed() { keys.swapAt(index, generator.next(index + 1)) }
            return try items(keys.map { ($0, members[$0]!) }, open: "{", close: "}")
        case .array(let values):
            return try items(values.map { (nil, $0) }, open: "[", close: "]")
        default:
            return String(decoding: try editor.render(value, indent: []), as: UTF8.self)
        }
    }

    enum Step: Equatable { case key(String), index(Int) }
    static func containers(_ value: AgentLibraryValue, at path: [Step] = []) -> [[Step]] {
        switch value {
        case .object(let members): return [path] + members.flatMap { containers($0.value, at: path + [.key($0.key)]) }
        case .array(let values): return [path] + values.enumerated().flatMap { containers($0.element, at: path + [.index($0.offset)]) }
        default: return []
        }
    }
    static func get(_ value: AgentLibraryValue, _ path: [Step]) -> AgentLibraryValue {
        guard let step = path.first else { return value }
        switch (value, step) {
        case (.object(let members), .key(let key)): return get(members[key]!, Array(path.dropFirst()))
        case (.array(let values), .index(let index)): return get(values[index], Array(path.dropFirst()))
        default: fatalError()
        }
    }
    static func set(_ value: AgentLibraryValue, _ path: [Step], _ change: (AgentLibraryValue) -> AgentLibraryValue) -> AgentLibraryValue {
        guard let step = path.first else { return change(value) }
        switch (value, step) {
        case (.object(var members), .key(let key)):
            members[key] = set(members[key]!, Array(path.dropFirst()), change); return .object(members)
        case (.array(var values), .index(let index)):
            values[index] = set(values[index], Array(path.dropFirst()), change); return .array(values)
        default: fatalError()
        }
    }

    func testGeneratedDocumentsRoundTripSetInsertAndDelete() throws {
        var generator = Generator(state: 0x5EED)
        for round in 0..<400 {
            var root: [String: AgentLibraryValue] = [:]
            for _ in 0..<(1 + generator.next(5)) { root[generator.key(Set(root.keys))] = generator.value(0) }
            var layout = Layout()
            layout.unit = ["  ", "    ", "\t", "   "][generator.next(4)]
            layout.newline = generator.bool() ? "\n" : "\r\n"
            layout.colon = [": ", ":", " : "][generator.next(3)]
            layout.pretty = generator.next(4) != 0
            layout.comments = generator.bool()
            var text = try Self.emit(.object(root), indent: "", layout: layout, generator: &generator)
            if generator.bool() { text += layout.newline }
            var data = Data(text.utf8)
            if generator.next(5) == 0 { data = Data([0xEF, 0xBB, 0xBF]) + data }
            let label = "round \(round):\n\(text)"
            let document = try AgentLibraryJSONText(data, allowComments: layout.comments)
            XCTAssertEqual(document.value, root, label)
            // The same value: the same bytes.
            XCTAssertEqual(try document.patched(root), data, label)
            let paths = Self.containers(.object(root))
            let path = paths[generator.next(paths.count)]
            let fresh = generator.value(1)
            switch Self.get(.object(root), path) {
            case .object(let members):
                // Insert a member, then remove it: the original bytes.
                let key = generator.key(Set(members.keys))
                let inserted = Self.set(.object(root), path) { _ in .object(members.merging([key: fresh]) { $1 }) }
                let added = try document.patched(inserted.object!)
                let back = try AgentLibraryJSONText(added, allowComments: layout.comments).patched(root)
                XCTAssertEqual(back, data, label + "\n---\n" + String(decoding: added, as: UTF8.self))
                // Remove an existing member: everything else decodes as before.
                if let victim = members.keys.sorted().first {
                    let removed = Self.set(.object(root), path) { _ in .object(members.filter { $0.key != victim }) }
                    XCTAssertNoThrow(try document.patched(removed.object!), label)
                }
            case .array(let values):
                // Append, then remove: the original bytes.
                let appended = Self.set(.object(root), path) { _ in .array(values + [fresh]) }
                let added = try document.patched(appended.object!)
                let back = try AgentLibraryJSONText(added, allowComments: layout.comments).patched(root)
                XCTAssertEqual(back, data, label + "\n---\n" + String(decoding: added, as: UTF8.self))
                if !values.isEmpty {
                    let index = generator.next(values.count)
                    var shorter = values; shorter.remove(at: index)
                    XCTAssertNoThrow(try document.patched(Self.set(.object(root), path) { _ in .array(shorter) }.object!), label)
                }
            default: break
            }
            // Change one scalar and back: the original bytes, and the change
            // stays inside that value.
            if case .object(let members) = Self.get(.object(root), path),
               let key = members.keys.sorted().first(where: { if case .object = members[$0]!, true { false } else if case .array = members[$0]! { false } else { true } }) {
                let replacement: AgentLibraryValue = .string("changed \(round)")
                let changed = Self.set(.object(root), path + [.key(key)]) { _ in replacement }
                let edited = try document.patched(changed.object!)
                let change = Self.middle(data, edited)
                // ("hanged": the old value may share its first letter.)
                XCTAssertTrue(change.new.contains("hanged"), label + "\n---\n\(change)")
                XCTAssertFalse(change.old.contains("\n") || change.new.contains("\n"), label + "\n---\n\(change)")
                XCTAssertEqual(try AgentLibraryJSONText(edited, allowComments: layout.comments).patched(root), data, label)
            }
        }
    }
}
