import XCTest
@testable import VibeBarCore

/// Subagents, slash commands and the read-only hooks inventory, all against
/// synthetic homes. Nothing here runs a hook or an agent.
final class AgentLibraryResourceTests: XCTestCase {
    var home: URL!
    var service: AgentLibraryService!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("VibeBarAgentResources-" + UUID().uuidString)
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
    func inventory() async -> AgentResourceInventory { await service.resourceInventory() }
    func group(_ id: String) async throws -> AgentResourceGroup {
        let groups = await inventory().groups
        return try XCTUnwrap(groups.first { $0.id == id })
    }
    func revisions(_ id: String, _ targets: [AgentLibraryTarget]) async throws -> [AgentLibraryTarget: String] {
        let group = try await group(id)
        var result: [AgentLibraryTarget: String] = [:]
        for target in targets { result[target] = group.files[target]?.revision ?? "missing" }
        return result
    }
    func expect(_ code: AgentLibraryError, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("expected " + code.rawValue) }
        catch { XCTAssertEqual(error as? AgentLibraryError, code) }
    }
    @discardableResult
    func create(_ definition: AgentResourceDefinition) async throws -> String {
        let revision = await inventory().storeRevision
        _ = try await service.saveResource(definition, expectedStoreRevision: revision, isNew: true)
        return await inventory().storeRevision
    }
    let reviewer = AgentResourceDefinition(kind: .subagent, name: "code-reviewer", description: "Reviews diffs",
                                           body: "You review code.\nBe terse.")

    static let claudeAgent = """
    ---
    name: code-reviewer
    description: "Reviews \\"diffs\\" for bugs"
    model: sonnet
    tools:
      - Read
      - Grep
    ---

    You review code.
    """
    static let codexAgent = """
    name = "code-reviewer"
    description = "Reviews diffs"
    model = "gpt-5" # comment kept
    developer_instructions = \"\"\"
    Line one with "quotes" and a \\\\ backslash.
    Line two.
    \"\"\"
    """

    // MARK: Paths and inventory

    func testResourceLocationsAreTheVerifiedFoldersOnly() throws {
        XCTAssertEqual(AgentResourceKind.subagent.targets, [.codex, .claude, .grok])
        XCTAssertEqual(AgentResourceKind.command.targets, [.claude, .cursor])
        XCTAssertNil(AgentResourceKind.subagent.location(.cursor))
        XCTAssertNil(AgentResourceKind.subagent.location(.gemini))
        XCTAssertNil(AgentResourceKind.command.location(.gemini))
        XCTAssertNil(AgentResourceKind.command.location(.codex))
        XCTAssertEqual(AgentResourceKind.command.readOnlyLocation(.codex)?.directory, ".codex/prompts")
        let writable = AgentResourceKind.allCases.flatMap { kind in kind.targets.compactMap { kind.location($0)?.directory } }
        XCTAssertEqual(Set(writable), [".claude/agents", ".codex/agents", ".grok/agents", ".claude/commands", ".cursor/commands"])
        let files = try AgentLibraryFiles(homeDirectory: home)
        // The fixed MCP/instruction catalog is unchanged by the folder allowlist.
        XCTAssertEqual(files.allowed.count, 2 + AgentLibraryTarget.allCases.count
                       + AgentLibraryTarget.allCases.compactMap(\.instructionRelativePath).count
                       + AgentLibraryTarget.allCases.flatMap(\.instructionAliasRelativePaths).count + AgentHookFormat.writable.count)
        XCTAssertTrue(files.isAllowed(".claude/agents/code-reviewer.md"))
        XCTAssertTrue(files.isAllowed(".codex/agents/code-reviewer.toml"))
        for bad in [".claude/agents/../settings.json", ".claude/agents/.hidden.md", ".claude/agents/a/b.md",
                    ".claude/agents/Upper.md", ".claude/agents/name.toml", ".codex/agents/name.md",
                    ".claude/agents/" + String(repeating: "a", count: 65) + ".md", ".claude/agents/-dash.md",
                    ".claude/agents/space name.md", ".claude/agents/.md", ".cursor/agents/x.md", ".gemini/commands/x.toml",
                    ".codex/prompts/x.md", ".claude/settings.local.json", ".claude/agents"] {
            XCTAssertFalse(files.isAllowed(bad), bad)
        }
    }

    func testInventoryParsesExistingFilesWithoutWriting() async throws {
        try write(".claude/agents/code-reviewer.md", Self.claudeAgent)
        try write(".codex/agents/code-reviewer.toml", Self.codexAgent)
        try write(".grok/agents/planner.md", "---\nname: planner\ndescription: Plans work\n---\nPlan it.\n")
        try write(".claude/commands/ship.md", "---\ndescription: Ship it\nargument-hint: [branch]\n---\n\nShip $ARGUMENTS\n")
        try write(".cursor/commands/fix.md", "# Fix\n\nFix the bug.\n")
        try write(".codex/prompts/old.md", "Old prompt\n")
        try write(".claude/agents/Bad Name.md", "x")
        try write(".claude/agents/notes.txt", "ignored")
        let result = await inventory()
        XCTAssertTrue(result.groups.isEmpty)
        XCTAssertEqual(result.storeStatus, .missing)
        let byID = Dictionary(uniqueKeysWithValues: result.unmanaged.map { ($0.id, $0) })
        let claude = try XCTUnwrap(byID["subagent|claude|code-reviewer"]?.parsed)
        XCTAssertEqual(claude.description, "Reviews \"diffs\" for bugs")
        XCTAssertEqual(claude.body, "You review code.")
        XCTAssertEqual(claude.nativeFields.map(\.key), ["model", "tools"])
        XCTAssertEqual(claude.nativeFields.last?.raw, "tools:\n  - Read\n  - Grep")
        XCTAssertEqual(claude.nativeTarget, .claude)
        let codex = try XCTUnwrap(byID["subagent|codex|code-reviewer"]?.parsed)
        XCTAssertEqual(codex.body, "Line one with \"quotes\" and a \\ backslash.\nLine two.")
        XCTAssertEqual(codex.nativeFields, [.init(key: "model", raw: "model = \"gpt-5\" # comment kept")])
        XCTAssertEqual(byID["subagent|grok|planner"]?.parsed?.description, "Plans work")
        XCTAssertEqual(byID["command|claude|ship"]?.parsed?.nativeFields.map(\.key), ["argument-hint"])
        XCTAssertEqual(byID["command|cursor|fix"]?.parsed?.body, "# Fix\n\nFix the bug.")
        let codexPrompt = try XCTUnwrap(byID["command|codex|old"])
        XCTAssertTrue(codexPrompt.isReadOnly); XCTAssertFalse(codexPrompt.isAdoptable)
        XCTAssertEqual(codexPrompt.status, .unsupported)
        XCTAssertEqual(byID["subagent|claude|Bad Name"]?.status, .invalid)
        XCTAssertNil(byID.values.first { $0.name == "notes" })
        XCTAssertTrue(byID["subagent|claude|code-reviewer"]!.isAdoptable)
        XCTAssertFalse(exists(".vibebar"))
        let folders = Dictionary(uniqueKeysWithValues: result.directories.map { ($0.id, $0) })
        XCTAssertEqual(folders["subagent|claude"]?.fileCount, 2)
        XCTAssertEqual(folders["subagent|cursor"]?.status, nil)
        XCTAssertEqual(folders["command|codex"]?.isReadOnly, true)
        XCTAssertEqual(folders["command|cursor"]?.status, .ready)
        XCTAssertEqual(folders["subagent|grok"]?.status, .ready)
    }

    func testMalformedFilesAreListedButNotAdoptable() async throws {
        try write(".claude/agents/no-front.md", "Just text\n")
        try write(".claude/agents/wrong-name.md", "---\nname: other\ndescription: d\n---\nBody\n")
        try write(".codex/agents/table.toml", "name = \"table\"\ndescription = \"d\"\ndeveloper_instructions = \"x\"\n[extra]\nk = 1\n")
        try write(".codex/agents/blank.toml", "name = \"blank\"\ndescription = \"d\"\n")
        try write(".claude/agents/dupe.md", "---\nname: dupe\nname: dupe\ndescription: d\n---\nBody\n")
        let files = await inventory().unmanaged
        XCTAssertEqual(files.count, 5)
        XCTAssertTrue(files.allSatisfy { $0.status == .invalid && !$0.isAdoptable && $0.parsed == nil })
        XCTAssertEqual(files.first { $0.name == "table" }?.errorCode, AgentLibraryError.unsupportedTOML.code)
    }

    // MARK: Writing, ownership, conflicts

    func testShareWritesEveryNativeShapeAndRecordsReceipts() async throws {
        let store = try await create(reviewer)
        var group = try await group(reviewer.id)
        XCTAssertEqual(group.states, [.claude: .off, .codex: .off, .grok: .off])
        let result = try await service.shareResource(id: reviewer.id, storeRevision: store,
                                                     targets: [.claude: "missing", .codex: "missing", .grok: "missing"])
        XCTAssertEqual(Set(result.changed), [.claude, .codex, .grok]); XCTAssertTrue(result.problems.isEmpty)
        XCTAssertEqual(try text(".claude/agents/code-reviewer.md"),
                       "---\nname: \"code-reviewer\"\ndescription: \"Reviews diffs\"\n---\n\nYou review code.\nBe terse.\n")
        XCTAssertEqual(try text(".codex/agents/code-reviewer.toml"),
                       "name = \"code-reviewer\"\ndescription = \"Reviews diffs\"\ndeveloper_instructions = \"\"\"\nYou review code.\nBe terse.\n\"\"\"\n")
        XCTAssertTrue(exists(".grok/agents/code-reviewer.md"))
        group = try await self.group(reviewer.id)
        XCTAssertEqual(group.states, [.claude: .shared(managed: true), .codex: .shared(managed: true), .grok: .shared(managed: true)])
        XCTAssertEqual(Set(group.managedTargets), [.claude, .codex, .grok])
        let receipts = try Data(contentsOf: home.appendingPathComponent(".vibebar/agent_library/resource_projections.json"))
        XCTAssertFalse(String(decoding: receipts, as: UTF8.self).contains("You review code"))
    }

    func testEditUpdatesOwnedCopiesButNeverAUserEditedOne() async throws {
        var store = try await create(reviewer)
        _ = try await service.shareResource(id: reviewer.id, storeRevision: store, targets: [.claude: "missing", .codex: "missing"])
        try write(".codex/agents/code-reviewer.toml", "name = \"code-reviewer\"\ndescription = \"mine\"\ndeveloper_instructions = \"mine\"\n")
        var edited = reviewer
        edited.body = "Review harder."
        store = await inventory().storeRevision
        let result = try await service.saveResource(edited, expectedStoreRevision: store, isNew: false)
        XCTAssertEqual(result.changed, [.claude])
        XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.projectionModified.code])
        XCTAssertTrue(try text(".claude/agents/code-reviewer.md").hasSuffix("Review harder.\n"))
        XCTAssertTrue(try text(".codex/agents/code-reviewer.toml").contains("mine"))
        let group = try await group(reviewer.id)
        XCTAssertEqual(group.states[.codex], .differs)
        XCTAssertEqual(group.files[.codex]?.managed, false)
        await expect(.projectionModified) {
            _ = try await self.service.withdrawResource(id: self.reviewer.id, target: .codex,
                                                        expectedRevision: group.files[.codex]!.revision)
        }
        XCTAssertTrue(exists(".codex/agents/code-reviewer.toml"))
    }

    func testSameNameUserFileIsNeverTouchedAndAnEqualOneIsReusedUnclaimed() async throws {
        try write(".claude/agents/code-reviewer.md", "---\nname: code-reviewer\ndescription: Other\n---\nDifferent\n")
        try write(".grok/agents/code-reviewer.md", "---\nname: code-reviewer\ndescription: 'Reviews diffs'\n---\n\n\nYou review code.\nBe terse.\n\n")
        let store = try await create(reviewer)
        var group = try await group(reviewer.id)
        XCTAssertEqual(group.states[.claude], .differs)
        XCTAssertEqual(group.states[.grok], .shared(managed: false))
        let before = try text(".claude/agents/code-reviewer.md")
        let result = try await service.shareResource(id: reviewer.id, storeRevision: store,
            targets: [.claude: group.files[.claude]!.revision, .grok: group.files[.grok]!.revision])
        XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.sameNameConflict.code])
        XCTAssertEqual(result.unchanged, [.grok])
        XCTAssertEqual(try text(".claude/agents/code-reviewer.md"), before)
        group = try await self.group(reviewer.id)
        XCTAssertEqual(group.states[.grok], .shared(managed: false))
        await expect(.notOwnedProjection) {
            _ = try await self.service.withdrawResource(id: self.reviewer.id, target: .grok,
                                                        expectedRevision: group.files[.grok]!.revision)
        }
    }

    func testStaleRevisionsRefuseTheWrite() async throws {
        let store = try await create(reviewer)
        let result = try await service.shareResource(id: reviewer.id, storeRevision: store, targets: [.claude: "not-the-revision"])
        XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.staleRevision.code])
        XCTAssertFalse(exists(".claude/agents/code-reviewer.md"))
        await expect(.staleRevision) {
            _ = try await self.service.shareResource(id: self.reviewer.id, storeRevision: "stale", targets: [.claude: "missing"])
        }
    }

    func testWithdrawBacksUpAndRestoreReturnsBytesAndRevokesTheReceipt() async throws {
        let store = try await create(reviewer)
        _ = try await service.shareResource(id: reviewer.id, storeRevision: store, targets: [.claude: "missing"])
        let original = try text(".claude/agents/code-reviewer.md")
        var group = try await group(reviewer.id)
        let withdrawn = try await service.withdrawResource(id: reviewer.id, target: .claude,
                                                          expectedRevision: group.files[.claude]!.revision)
        XCTAssertEqual(withdrawn.changed, [.claude])
        XCTAssertFalse(exists(".claude/agents/code-reviewer.md"))
        let backup = try XCTUnwrap(withdrawn.backups.first)
        XCTAssertEqual(backup.relativePath, ".claude/agents/code-reviewer.md")
        group = try await self.group(reviewer.id)
        XCTAssertEqual(group.states[.claude], .off)
        _ = try await service.restoreBackup(id: backup.id, expectedRevision: "missing")
        XCTAssertEqual(try text(".claude/agents/code-reviewer.md"), original)
        group = try await self.group(reviewer.id)
        // Restored bytes are back, but the receipt was withdrawn with them.
        XCTAssertEqual(group.states[.claude], .shared(managed: false))
    }

    func testSymlinkedFilesAndFoldersAreRefused() async throws {
        try write("elsewhere/agent.md", "---\nname: code-reviewer\ndescription: d\n---\nBody\n")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/agents"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent(".claude/agents/code-reviewer.md").path,
                                                   withDestinationPath: home.appendingPathComponent("elsewhere/agent.md").path)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("dotfiles/agents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".grok"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent(".grok/agents").path,
                                                   withDestinationPath: home.appendingPathComponent("dotfiles/agents").path)
        let store = try await create(reviewer)
        let result = await inventory()
        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.files[.claude]?.status, .unsafe)
        XCTAssertEqual(group.states[.claude], .unavailable(code: AgentLibraryError.unsafePath.code))
        XCTAssertEqual(group.states[.grok], .unavailable(code: AgentLibraryError.unsafePath.code))
        let share = try await service.shareResource(id: reviewer.id, storeRevision: store,
                                                    targets: [.claude: "missing", .grok: "missing"])
        XCTAssertEqual(Set(share.problems.map(\.code)), [AgentLibraryError.unsafePath.code])
        XCTAssertEqual(try text("elsewhere/agent.md"), "---\nname: code-reviewer\ndescription: d\n---\nBody\n")
        XCTAssertFalse(exists("dotfiles/agents/code-reviewer.md"))
    }

    func testInvalidDefinitionsAreRefusedBeforeAnyWrite() async throws {
        let store = await inventory().storeRevision
        for bad in [AgentResourceDefinition(kind: .subagent, name: "../escape", description: "d", body: "b"),
                    .init(kind: .subagent, name: ".hidden", description: "d", body: "b"),
                    .init(kind: .subagent, name: "ok", description: "", body: "b"),
                    .init(kind: .subagent, name: "ok", description: "d", body: "  "),
                    .init(kind: .command, name: String(repeating: "x", count: 65), body: "b")] {
            await expect(.invalidDefinition) {
                _ = try await self.service.saveResource(bad, expectedStoreRevision: store, isNew: true)
            }
        }
        XCTAssertFalse(exists(".vibebar"))
        let saved = try await create(reviewer)
        await expect(.sameNameConflict) {
            _ = try await self.service.saveResource(self.reviewer, expectedStoreRevision: saved, isNew: true)
        }
    }

    func testOversizedDefinitionIsRefusedWithOversizedFile() async throws {
        let store = await inventory().storeRevision
        let big = AgentResourceDefinition(kind: .command, name: "big",
                                          body: String(repeating: "x", count: AgentResourceFormatter.maximumBodyBytes + 1))
        await expect(.oversizedFile) { _ = try await self.service.saveResource(big, expectedStoreRevision: store, isNew: true) }
        let wordy = AgentResourceDefinition(kind: .command, name: "wordy", description: String(repeating: "d", count: 4_001), body: "b")
        await expect(.oversizedFile) { _ = try await self.service.saveResource(wordy, expectedStoreRevision: store, isNew: true) }
        XCTAssertFalse(exists(".vibebar"))
        // At the limit is fine.
        var edge = big
        edge.body = String(repeating: "x", count: AgentResourceFormatter.maximumBodyBytes)
        try await create(edge)
        let edited = try await group("command:big")
        var tooLong = edited.definition
        tooLong.body += "y"
        let revision = await inventory().storeRevision
        await expect(.oversizedFile) {
            _ = try await self.service.saveResource(tooLong, expectedStoreRevision: revision, isNew: false)
        }
        let after = try await group("command:big")
        XCTAssertEqual(after.definition.body.utf8.count, AgentResourceFormatter.maximumBodyBytes)
    }

    func testStoreThatWouldOutgrowItsReadLimitIsNeverWritten() async throws {
        let body = String(repeating: "x", count: AgentResourceFormatter.maximumBodyBytes - 10)
        var saved = 0
        var refused = false
        let storeURL = home.appendingPathComponent(".vibebar/agent_library/resources.json")
        for index in 0..<40 {
            let definition = AgentResourceDefinition(kind: .command, name: "cmd-\(index)", body: body)
            let revision = await inventory().storeRevision
            let before = try? Data(contentsOf: storeURL)
            do {
                _ = try await service.saveResource(definition, expectedStoreRevision: revision, isNew: true)
                saved += 1
            } catch {
                XCTAssertEqual(error as? AgentLibraryError, .oversizedFile)
                XCTAssertEqual(try? Data(contentsOf: storeURL), before, "the stored file is left as it was")
                refused = true
                break
            }
        }
        XCTAssertTrue(refused); XCTAssertGreaterThan(saved, 0)
        let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: storeURL.path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, AgentLibraryFiles.maximumBytes)
        // Everything saved so far is still readable, editable and deletable.
        let result = await inventory()
        XCTAssertEqual(result.storeStatus, .ready)
        XCTAssertEqual(result.groups.count, saved)
        var first = try XCTUnwrap(result.groups.first { $0.id == "command:cmd-0" }).definition
        first.body = "short"
        _ = try await service.saveResource(first, expectedStoreRevision: result.storeRevision, isNew: false)
        _ = try await service.deleteResource(id: "command:cmd-1", storeRevision: await inventory().storeRevision)
        let final = await inventory()
        XCTAssertEqual(final.storeStatus, .ready)
        XCTAssertEqual(final.groups.count, saved - 1)
    }

    // MARK: Adoption and deletion

    func testAdoptRecordsWithoutWritingThenSharesWithHonestLossList() async throws {
        try write(".claude/agents/code-reviewer.md", Self.claudeAgent)
        let original = try text(".claude/agents/code-reviewer.md")
        let found = await inventory().unmanaged
        let file = try XCTUnwrap(found.first)
        let store = await inventory().storeRevision
        _ = try await service.adoptResource(kind: .subagent, target: .claude, name: "code-reviewer",
                                            expectedRevision: file.revision, storeRevision: store)
        XCTAssertEqual(try text(".claude/agents/code-reviewer.md"), original)
        var group = try await group("subagent:code-reviewer")
        XCTAssertEqual(group.states[.claude], .shared(managed: true))
        XCTAssertEqual(group.omittedFields[.claude], [])
        XCTAssertEqual(group.omittedFields[.codex], ["model", "tools"])
        XCTAssertEqual(group.omittedFields[.grok], ["model", "tools"])
        let share = try await service.shareResource(id: group.id, storeRevision: await inventory().storeRevision,
                                                    targets: [.codex: "missing", .grok: "missing"])
        XCTAssertTrue(share.problems.isEmpty)
        let codex = try text(".codex/agents/code-reviewer.toml")
        XCTAssertFalse(codex.contains("sonnet")); XCTAssertFalse(codex.contains("Grep"))
        XCTAssertTrue(codex.contains("description = \"Reviews \\\"diffs\\\" for bugs\""))
        XCTAssertFalse(try text(".grok/agents/code-reviewer.md").contains("model:"))
        // An edit now reaches the adopted original too, keeping its native fields.
        var edited = group.definition
        edited.body = "New body"
        _ = try await service.saveResource(edited, expectedStoreRevision: await inventory().storeRevision, isNew: false)
        let claude = try text(".claude/agents/code-reviewer.md")
        XCTAssertTrue(claude.contains("model: sonnet\ntools:\n  - Read\n  - Grep\n---\n\nNew body\n"))
        group = try await self.group("subagent:code-reviewer")
        XCTAssertEqual(Set(group.managedTargets), [.claude, .codex, .grok])
    }

    func testAdoptingADifferentSameNameFileIsAConflict() async throws {
        let store = try await create(reviewer)
        try write(".grok/agents/code-reviewer.md", "---\nname: code-reviewer\ndescription: other\n---\nOther\n")
        let grokGroup = try await group(reviewer.id)
        let file = try XCTUnwrap(grokGroup.files[.grok])
        await expect(.sameNameConflict) {
            _ = try await self.service.adoptResource(kind: .subagent, target: .grok, name: "code-reviewer",
                                                     expectedRevision: file.revision, storeRevision: store)
        }
    }

    func testDeleteRemovesOwnedCopiesAndLeavesUserEditedOnes() async throws {
        let store = try await create(reviewer)
        _ = try await service.shareResource(id: reviewer.id, storeRevision: store, targets: [.claude: "missing", .codex: "missing"])
        try write(".codex/agents/code-reviewer.toml", "name = \"code-reviewer\"\ndescription = \"m\"\ndeveloper_instructions = \"m\"\n")
        let result = try await service.deleteResource(id: reviewer.id, storeRevision: await inventory().storeRevision)
        XCTAssertEqual(result.changed, [.claude]); XCTAssertEqual(result.unchanged, [.codex])
        XCTAssertEqual(result.backups.count, 1)
        XCTAssertFalse(exists(".claude/agents/code-reviewer.md"))
        XCTAssertTrue(exists(".codex/agents/code-reviewer.toml"))
        let after = await inventory()
        XCTAssertTrue(after.groups.isEmpty)
        XCTAssertEqual(after.unmanaged.map(\.id), ["subagent|codex|code-reviewer"])
        XCTAssertFalse(after.unmanaged[0].managed)
    }

    // MARK: Format conversion

    func testCodexDeveloperInstructionsRoundTripAwkwardText() throws {
        let bodies = [
            "Triple \"\"\" quotes and \"\"\"\" four and a closing quote\"",
            "Back\\slash \\n literal, ''' literal fence, tab\there",
            "Unicode 日本語 ✓ and a control \u{07} bell and a \r carriage",
            "Line ending backslash \\\nnext",
            "\"leading quote",
        ]
        for body in bodies {
            let definition = AgentResourceDefinition(kind: .subagent, name: "x", description: "d \"q\" \\", body: body)
            let data = try AgentResourceFormatter.render(definition, for: .codex)
            let back = try AgentResourceFormatter.parse(data, kind: .subagent, target: .codex, name: "x")
            XCTAssertEqual(back.body, body, String(decoding: data, as: UTF8.self))
            XCTAssertEqual(back.description, definition.description)
            for target: AgentLibraryTarget in [.claude, .grok] {
                let md = try AgentResourceFormatter.render(definition, for: target)
                XCTAssertEqual(try AgentResourceFormatter.parse(md, kind: .subagent, target: target, name: "x").body, body)
            }
        }
    }

    func testARenderedFileOverTheReadLimitIsNeverWritten() async throws {
        // Valid as a definition (at the body limit), but every backslash
        // doubles in a Codex TOML role, past what the Library reads back.
        let definition = AgentResourceDefinition(kind: .subagent, name: "slashes", description: "d",
                                                 body: String(repeating: "\\", count: AgentResourceFormatter.maximumBodyBytes))
        XCTAssertThrowsError(try AgentResourceFormatter.render(definition, for: .codex)) {
            XCTAssertEqual($0 as? AgentLibraryError, .renderedTooLarge)
        }
        // Markdown keeps it as is, so Claude still takes it.
        XCTAssertLessThanOrEqual(try AgentResourceFormatter.render(definition, for: .claude).count,
                                 AgentLibraryFiles.maximumResourceBytes)
        let store = try await create(definition)
        let result = try await service.shareResource(id: definition.id, storeRevision: store,
                                                     targets: [.codex: "missing", .claude: "missing"])
        XCTAssertEqual(result.changed, [.claude])
        XCTAssertEqual(result.problems.map(\.code), [AgentLibraryError.renderedTooLarge.code])
        XCTAssertFalse(exists(".codex/agents/slashes.toml"))
        // What was written for Claude reads back and stays manageable.
        let group = try await group(definition.id)
        XCTAssertEqual(group.states[.claude], .shared(managed: true))
    }

    func testMultilineTOMLParsesInLinearTime() throws {
        func role(lines: Int) -> Data {
            let body = (0..<lines).map { "Line \($0) with \"quotes\" and a \\\\ backslash." }.joined(separator: "\n")
            return Data(("name = \"x\"\ndescription = \"d\"\ndeveloper_instructions = \"\"\"\n" + body
                + "\n\"\"\"\nmodel = \"m\"\n").utf8)
        }
        func measure(_ data: Data) throws -> TimeInterval {
            var best = TimeInterval.infinity
            for _ in 0..<3 {
                let start = Date()
                let parsed = try AgentResourceFormatter.parse(data, kind: .subagent, target: .codex, name: "x")
                best = min(best, Date().timeIntervalSince(start))
                XCTAssertEqual(parsed.nativeFields.map(\.key), ["model"])
            }
            return best
        }
        let small = try measure(role(lines: 400))
        let large = try measure(role(lines: 4_000))
        let parsed = try AgentResourceFormatter.parse(role(lines: 4_000), kind: .subagent, target: .codex, name: "x")
        XCTAssertEqual(parsed.body.components(separatedBy: "\n").count, 4_000)
        XCTAssertTrue(parsed.body.hasPrefix("Line 0 with \"quotes\" and a \\ backslash."))
        // Linear work grows ~10×; allow generous noise, refuse quadratic growth.
        XCTAssertLessThan(large, max(small * 30, 0.5), "400: \(small)s, 4000: \(large)s")
    }

    func testCommandConversionDropsOnlyWhatTheTargetCannotHold() async throws {
        let ship = AgentResourceDefinition(kind: .command, name: "ship", description: "Ship it", body: "Ship $ARGUMENTS now")
        XCTAssertEqual(try AgentResourceFormatter.conversion(ship, to: .cursor).get(), ["description"])
        XCTAssertEqual(try AgentResourceFormatter.conversion(ship, to: .claude).get(), [])
        let positional = AgentResourceDefinition(kind: .command, name: "pos", body: "Fix $1 then $2")
        XCTAssertEqual(AgentResourceFormatter.conversion(positional, to: .claude), .failure(.unsupportedConversion))
        XCTAssertEqual(AgentResourceFormatter.conversion(positional, to: .cursor), .failure(.unsupportedConversion))
        XCTAssertEqual(AgentResourceFormatter.conversion(ship, to: .codex), .failure(.unsupportedTarget))
        let store = try await create(ship)
        _ = try await create(positional)
        let result = try await service.shareResource(id: ship.id, storeRevision: await inventory().storeRevision,
                                                     targets: [.claude: "missing", .cursor: "missing"])
        XCTAssertTrue(result.problems.isEmpty, "\(store)")
        XCTAssertEqual(try text(".cursor/commands/ship.md"), "Ship $ARGUMENTS now\n")
        XCTAssertEqual(try text(".claude/commands/ship.md"), "---\ndescription: \"Ship it\"\n---\n\nShip $ARGUMENTS now\n")
        let groups = await inventory().groups
        XCTAssertEqual(groups.first { $0.id == ship.id }?.states, [.claude: .shared(managed: true), .cursor: .shared(managed: true)])
        XCTAssertEqual(groups.first { $0.id == positional.id }?.states[.cursor],
                       .unavailable(code: AgentLibraryError.unsupportedConversion.code))
    }

    func testAdoptedPositionalCommandStaysWithItsOwnAgent() async throws {
        try write(".claude/commands/pos.md", "---\nallowed-tools: Bash(git:*)\n---\nFix $0\n")
        let found = await inventory().unmanaged
        let file = try XCTUnwrap(found.first)
        _ = try await service.adoptResource(kind: .command, target: .claude, name: "pos", expectedRevision: file.revision,
                                            storeRevision: await inventory().storeRevision)
        let group = try await group("command:pos")
        XCTAssertEqual(group.states[.claude], .shared(managed: true))
        XCTAssertEqual(group.states[.cursor], .unavailable(code: AgentLibraryError.unsupportedConversion.code))
    }

    func testAdoptedPositionalCommandWithoutNativeFieldsKeepsItsSourceAgent() async throws {
        try write(".claude/commands/fix.md", "Fix $0 and then $1\n")
        let found = await inventory().unmanaged
        let file = try XCTUnwrap(found.first)
        XCTAssertEqual(file.parsed?.nativeFields, [])
        XCTAssertEqual(file.parsed?.nativeTarget, .claude)
        _ = try await service.adoptResource(kind: .command, target: .claude, name: "fix", expectedRevision: file.revision,
                                            storeRevision: await inventory().storeRevision)
        let group = try await group("command:fix")
        XCTAssertEqual(group.definition.nativeTarget, .claude)
        XCTAssertEqual(group.states[.claude], .shared(managed: true))
        XCTAssertEqual(group.states[.cursor], .unavailable(code: AgentLibraryError.unsupportedConversion.code))
        let share = try await service.shareResource(id: group.id, storeRevision: await inventory().storeRevision,
                                                    targets: [.cursor: "missing"])
        XCTAssertEqual(share.problems.map(\.code), [AgentLibraryError.unsupportedConversion.code])
        XCTAssertFalse(exists(".cursor/commands/fix.md"))
        // Editing keeps the source agent, so the rule still holds afterwards.
        var edited = group.definition
        edited.body = "Fix $0 again"
        _ = try await service.saveResource(edited, expectedStoreRevision: await inventory().storeRevision, isNew: false)
        let after = try await self.group("command:fix")
        XCTAssertEqual(after.definition.nativeTarget, .claude)
        XCTAssertEqual(try text(".claude/commands/fix.md"), "Fix $0 again\n")
        XCTAssertEqual(after.states[.cursor], .unavailable(code: AgentLibraryError.unsupportedConversion.code))
    }

    func testFrontmatterScalarShapes() throws {
        let text = """
        ---
        name: shapes
        description: >
          Folded line one
          and two
        color: blue
        ---
        Body
        """
        let parsed = try AgentResourceFormatter.parse(Data(text.utf8), kind: .subagent, target: .claude, name: "shapes")
        XCTAssertEqual(parsed.description, "Folded line one and two")
        let literal = try AgentResourceFormatter.parse(Data("---\nname: shapes\ndescription: |\n  a\n  b\n---\nB".utf8),
                                                       kind: .subagent, target: .grok, name: "shapes")
        XCTAssertEqual(literal.description, "a\nb")
        let single = try AgentResourceFormatter.parse(Data("---\nname: shapes\ndescription: 'it''s # here'\n---\nB".utf8),
                                                      kind: .subagent, target: .grok, name: "shapes")
        XCTAssertEqual(single.description, "it's # here")
        let plain = try AgentResourceFormatter.parse(Data("---\nname: shapes\ndescription: plain # comment\n---\nB".utf8),
                                                     kind: .subagent, target: .grok, name: "shapes")
        XCTAssertEqual(plain.description, "plain")
    }

    // MARK: Hooks (read-only)

    func testHookInventoryRedactsAndNeverWrites() async throws {
        try write(".claude/settings.json", """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"API_TOKEN=synthetic-value-123 curl -H 'Authorization: Bearer abcdefghijklmnop' https://example.invalid/notify --password hunter2","timeout":5}]}],
        "Stop":[{"hooks":[{"type":"prompt","prompt":"Check the work"}]}]},"model":"sonnet"}
        """)
        try write(".cursor/hooks.json", #"{"version":1,"hooks":{"beforeShellExecution":[{"command":"./guard.sh --token=synthetic-secret-value"}]}}"#)
        try write(".codex/hooks.json", "not json")
        let before = try text(".claude/settings.json")
        let inventory = await service.hookInventory()
        XCTAssertEqual(inventory.sources.map(\.status), [.ready, .invalid, .ready])
        XCTAssertEqual(inventory.entries.count, 3)
        let pre = try XCTUnwrap(inventory.entries.first { $0.event == "PreToolUse" })
        XCTAssertEqual(pre.matcher, "Bash"); XCTAssertEqual(pre.timeout, 5); XCTAssertEqual(pre.handlerType, "command")
        for secret in ["synthetic-value-123", "abcdefghijklmnop", "hunter2"] { XCTAssertFalse(pre.summary.contains(secret), pre.summary) }
        XCTAssertTrue(pre.summary.contains("curl"))
        XCTAssertEqual(inventory.entries.first { $0.event == "Stop" }?.handlerType, "prompt")
        let cursor = try XCTUnwrap(inventory.entries.first { $0.target == .cursor })
        XCTAssertFalse(cursor.summary.contains("synthetic-secret-value"))
        XCTAssertTrue(cursor.summary.hasPrefix("./guard.sh"))
        XCTAssertEqual(try text(".claude/settings.json"), before)
        XCTAssertFalse(exists(".vibebar"))
        let files = try AgentLibraryFiles(homeDirectory: home)
        // Hook files are writable only as themselves, and only through a confirmed plan.
        for (_, path) in AgentLibraryService.hookSources { XCTAssertTrue(files.hookPaths.contains(path)) }
        XCTAssertLessThanOrEqual(AgentLibraryService.redactHookText(String(repeating: "word ", count: 100)).count, 200)
    }

    func testHookRedactionMasksQuotedValuesWithSpacesWhole() {
        let words = ["alpha-word", "bravo-word", "charlie-word"]
        let phrase = words.joined(separator: " ")
        let cases = [
            "TOKEN=\"" + phrase + "\" ./notify.sh",
            "API_KEY='" + phrase + "' ./notify.sh",
            "MY_SECRET = \"" + phrase + "\" ./notify.sh",
            "./notify.sh --password \"" + phrase + "\" --verbose",
            "./notify.sh --password '" + phrase + "' --verbose",
            "./notify.sh --token=\"" + phrase + "\" --verbose",
            "./notify.sh --token='" + phrase + "' --verbose",
            "./notify.sh --token \"" + phrase + "\" --verbose",
            "./notify.sh --token=alpha-word bravo-plain",
            "./notify.sh --token alpha-word",
            "TOKEN=\"" + phrase,
        ]
        for command in cases {
            let summary = AgentLibraryService.redactHookText(command)
            for word in words { XCTAssertFalse(summary.contains(word), command + " -> " + summary) }
            XCTAssertTrue(summary.contains(VisibleSecretRedactor.placeholder), summary)
            XCTAssertTrue(summary.contains("notify.sh") || command.hasPrefix("TOKEN=\"" + phrase), summary)
        }
        // Text that is not a credential stays readable.
        XCTAssertTrue(AgentLibraryService.redactHookText("./notify.sh --verbose").contains("--verbose"))
    }

    func testHookInventoryOfMissingFilesIsEmpty() async throws {
        let inventory = await service.hookInventory()
        XCTAssertEqual(inventory.sources.map(\.target), [.claude, .codex, .cursor])
        XCTAssertTrue(inventory.sources.allSatisfy { $0.status == .missing })
        XCTAssertTrue(inventory.entries.isEmpty)
    }

    // MARK: Scale

    func testInventoryScalesLinearlyWithFolderSize() async throws {
        func fill(_ count: Int) throws {
            try? FileManager.default.removeItem(at: home.appendingPathComponent(".claude"))
            for i in 0..<count {
                try write(".claude/agents/agent-\(i).md", "---\nname: agent-\(i)\ndescription: Agent \(i)\nmodel: sonnet\n---\n\n"
                          + String(repeating: "Prompt line.\n", count: 40))
            }
        }
        func measure() async -> TimeInterval {
            var best = TimeInterval.infinity
            for _ in 0..<3 {
                let start = Date()
                let result = await service.resourceInventory()
                best = min(best, Date().timeIntervalSince(start))
                XCTAssertFalse(result.unmanaged.isEmpty)
            }
            return best
        }
        try fill(50)
        let small = await measure()
        try fill(500)
        let large = await measure()
        let count = await inventory().unmanaged.count
        XCTAssertEqual(count, 500)
        // Linear work grows ~10×; allow generous noise, refuse quadratic growth.
        XCTAssertLessThan(large, max(small * 30, 0.5), "50: \(small)s, 500: \(large)s")
    }
}
