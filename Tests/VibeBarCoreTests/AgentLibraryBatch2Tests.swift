import Darwin
import XCTest
@testable import VibeBarCore

/// Hooks written through confirmed plans, managed instruction blocks, the
/// read-only agent-provided inventory and the Grok / Vibe / Muse targets.
/// Every test runs in a synthetic home; no hook command is ever executed.
final class AgentLibraryBatch2Tests: XCTestCase {
    var home: URL!
    var service: AgentLibraryService!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("VibeBarLibrary2-" + UUID().uuidString)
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
    func json(_ path: String) throws -> [String: AgentLibraryValue] {
        try JSONDecoder().decode([String: AgentLibraryValue].self, from: Data(text(path).utf8))
    }
    func link(_ path: String, to destination: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
    }
    func expect(_ code: AgentLibraryError, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("expected " + code.rawValue) }
        catch { XCTAssertEqual(error as? AgentLibraryError, code) }
    }
    func storeRevision() async -> String { await service.hookLibraryInventory().storeRevision }
    func addHook(_ definition: AgentHookDefinition) async throws {
        _ = try await service.saveHook(definition, expectedStoreRevision: storeRevision(), isNew: true)
    }
    func group(_ name: String) async throws -> AgentHookGroup {
        let unwrapped41 = await service.hookLibraryInventory().groups.first { $0.definition.name == name }
        return try XCTUnwrap(unwrapped41)
    }
    func eventList(_ path: String, _ event: String) throws -> [AgentLibraryValue] {
        guard case .array(let list)? = try json(path)["hooks"]?.object?[event] else { return [] }
        return list
    }

    static let notify = AgentHookDefinition(name: "notify", event: .portable(.turnEnd),
                                            command: "say done && echo 'synthetic-value'", timeout: 30)

    // MARK: Hooks — event mapping

    func testPortableEventsMapToEachAgentsOwnNameAndNothingIsApproximated() {
        let expected: [AgentLibraryTarget: [AgentHookPortableEvent: String]] = [
            .claude: [.turnEnd: "Stop", .beforeTool: "PreToolUse", .afterTool: "PostToolUse",
                      .prompt: "UserPromptSubmit", .sessionStart: "SessionStart"],
            .codex: [.turnEnd: "Stop", .beforeTool: "PreToolUse", .afterTool: "PostToolUse",
                     .prompt: "UserPromptSubmit", .sessionStart: "SessionStart"],
            .cursor: [.turnEnd: "stop", .beforeTool: "preToolUse", .afterTool: "postToolUse",
                      .prompt: "beforeSubmitPrompt", .sessionStart: "sessionStart"],
        ]
        XCTAssertEqual(AgentHookFormat.targets, [.claude, .codex, .cursor])
        for (target, events) in expected {
            let format = try! XCTUnwrap(AgentHookFormat.format(target))
            for (portable, native) in events {
                XCTAssertEqual(try? format.nativeEvent(.portable(portable)).get(), native)
                XCTAssertTrue(format.nativeEvents.contains(native))
            }
        }
        // An agent's own event goes only to that agent, and must be one it runs.
        XCTAssertEqual(AgentHookFormat.claude.nativeEvent(.native(.claude, "PermissionRequest")), .success("PermissionRequest"))
        XCTAssertEqual(AgentHookFormat.cursor.nativeEvent(.native(.claude, "PermissionRequest")), .failure(.unsupportedTarget))
        XCTAssertEqual(AgentHookFormat.codex.nativeEvent(.native(.codex, "Notification")), .failure(.invalidDefinition))
        for target in [AgentLibraryTarget.grok, .gemini, .antigravity, .mistralVibe, .muse] {
            XCTAssertNil(AgentHookFormat.format(target))
        }
        XCTAssertEqual(AgentHookEvent(rawValue: "codex:Stop"), .native(.codex, "Stop"))
        XCTAssertEqual(AgentHookEvent.portable(.sessionStart).rawValue, "session-start")
    }

    func testUnsupportedEventsAndMatchersAreRefusedBeforeAnythingIsStored() async throws {
        await expect(.unsupportedTarget) {
            try await self.addHook(.init(name: "grok", event: .native(.grok, "Stop"), command: "x"))
        }
        await expect(.invalidDefinition) {
            try await self.addHook(.init(name: "m", event: .portable(.beforeTool), matcher: "Bash", command: "x"))
        }
        await expect(.invalidDefinition) {
            try await self.addHook(.init(name: "bad", event: .native(.claude, "NoSuchEvent"), command: "x"))
        }
        await expect(.invalidDefinition) { try await self.addHook(.init(name: "empty", event: .portable(.prompt), command: "  ")) }
        await expect(.invalidDefinition) {
            try await self.addHook(.init(name: "cr", event: .portable(.prompt), command: "a\rb"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".vibebar/agent_library/hooks.json").path))
        // A Claude-only event cannot be planned for Cursor.
        try await addHook(.init(name: "perm", event: .native(.claude, "PermissionRequest"), matcher: "Bash", command: "true"))
        let plan = try await service.planHookShare(id: "hook:perm", targets: [.claude, .cursor, .grok])
        XCTAssertEqual(plan.items.map(\.target), [.claude])
        XCTAssertEqual(plan.items.first?.matcher, "Bash")
        XCTAssertEqual(Set(plan.problems.map(\.code)), [AgentLibraryError.unsupportedTarget.code])
    }

    // MARK: Hooks — confirmed writes

    func testClaudeShareWritesOnlyItsEntryAfterTheConfirmedPlan() async throws {
        let settings = #"{"model":"opus","enabledPlugins":{"x@y":true},"big":9007199254740993,"hooks":{"Stop":[{"hooks":[{"type":"command","command":"user-own"}]}],"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"guard"}]}]}}"#
        try write(".claude/settings.json", settings)
        try await addHook(Self.notify)
        XCTAssertEqual(try text(".claude/settings.json"), settings, "saving a definition writes no agent file")
        let plan = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        let item = try XCTUnwrap(plan.items.first)
        XCTAssertEqual(item.action, .add)
        XCTAssertEqual(item.nativeEvent, "Stop")
        XCTAssertEqual(item.command, Self.notify.command, "the confirmation shows the raw command")
        XCTAssertEqual(item.path, home.resolvingSymlinksInPath().appendingPathComponent(".claude/settings.json").path)
        XCTAssertEqual(item.alsoRunBy, [.cursor])
        XCTAssertFalse(item.needsCodexReview)
        XCTAssertEqual(try text(".claude/settings.json"), settings, "planning writes nothing")

        let result = try await service.applyHookPlan(plan)
        XCTAssertEqual(result.changed, [.claude])
        let root = try json(".claude/settings.json")
        XCTAssertEqual(root["model"], .string("opus"))
        XCTAssertEqual(root["big"], .integer(9_007_199_254_740_993))
        XCTAssertEqual(root["enabledPlugins"]?.object?["x@y"], .bool(true))
        let stop = try eventList(".claude/settings.json", "Stop")
        XCTAssertEqual(stop.count, 2)
        XCTAssertEqual(stop[0].object?["hooks"], .array([.object(["type": .string("command"), "command": .string("user-own")])]))
        XCTAssertEqual(stop[1].object?["hooks"], .array([.object(["type": .string("command"), "command": .string(Self.notify.command),
                                                                   "timeout": .integer(30)])]))
        XCTAssertNil(stop[1].object?["matcher"])
        XCTAssertEqual(try eventList(".claude/settings.json", "PreToolUse").count, 1)
        let status = try await group("notify").targets[.claude]
        XCTAssertEqual(status?.share, .shared(managed: true))
        // A repeat share writes nothing.
        let again = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        XCTAssertEqual(again.items.first?.action, .unchanged)
        let value139 = try await service.applyHookPlan(again).changed
        XCTAssertEqual(value139, [])
    }

    func testDuplicateHookRefusesWithdrawalAndKeepsReceipt() async throws {
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude]))
        let path = ".claude/settings.json"
        let entries = try eventList(path, "Stop")
        let root = AgentLibraryValue.object(["hooks": .object(["Stop": .array(entries + entries)])])
        try write(path, String(decoding: try JSONEncoder().encode(root), as: UTF8.self))
        for _ in 0..<2 {
            await expect(.projectionModified) {
                _ = try await self.service.planHookWithdrawal(id: "hook:notify", target: .claude)
            }
            XCTAssertEqual(try eventList(path, "Stop").count, 2)
        }
    }

    func testAPlanIsRefusedWhenAnythingChangedAfterConfirmation() async throws {
        try await addHook(Self.notify)
        let plan = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        try write(".claude/settings.json", #"{"other":true}"#)
        await expect(.confirmationMismatch) { _ = try await self.service.applyHookPlan(plan) }
        XCTAssertEqual(try text(".claude/settings.json"), #"{"other":true}"#)
        // A definition edited after the plan was shown is refused too.
        let second = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        var edited = Self.notify; edited.command = "something else"
        _ = try await service.saveHook(edited, expectedStoreRevision: storeRevision(), isNew: false)
        await expect(.confirmationMismatch) { _ = try await self.service.applyHookPlan(second) }
        XCTAssertEqual(try text(".claude/settings.json"), #"{"other":true}"#)
    }

    func testAnEntryTheUserChangedIsTheirsAndIsNeitherUpdatedNorRemoved() async throws {
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude]))
        var root = try json(".claude/settings.json")
        root["hooks"] = .object(["Stop": .array([.object(["hooks": .array([.object(["type": .string("command"),
                                                                                    "command": .string("edited by user")])])])])])
        try write(".claude/settings.json", String(decoding: try JSONEncoder().encode(root), as: UTF8.self))
        let status = try await group("notify").targets[.claude]
        XCTAssertEqual(status?.modified, true)
        let plan = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertEqual(plan.problems.first?.code, AgentLibraryError.projectionModified.code)
        let release = try await service.planHookWithdrawal(id: "hook:notify", target: .claude)
        XCTAssertEqual(release.items.map(\.action), [.release])
        XCTAssertTrue(try text(".claude/settings.json").contains("edited by user"))
    }

    func testWithdrawRemovesOnlyTheLibraryEntryAndRestoreHandsItBack() async throws {
        try write(".codex/hooks.json", #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"user-own"}]}]}}"#)
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.codex]))
        XCTAssertEqual(try eventList(".codex/hooks.json", "Stop").count, 2)
        let withdrawal = try await service.planHookWithdrawal(id: "hook:notify", target: .codex)
        XCTAssertEqual(withdrawal.items.first?.action, .remove)
        XCTAssertEqual(withdrawal.items.first?.command, Self.notify.command)
        let removed = try await service.applyHookPlan(withdrawal)
        let stop = try eventList(".codex/hooks.json", "Stop")
        XCTAssertEqual(stop.count, 1)
        XCTAssertTrue(try text(".codex/hooks.json").contains("user-own"))
        let value184 = try await group("notify").targets[.codex]?.share
        XCTAssertEqual(value184, .off)
        // Restoring the backup from before the removal puts the entry back as the user's.
        let backup = try XCTUnwrap(removed.backups.first)
        let unwrapped187 = await service.hookLibraryInventory().groups.first
        let revision = try XCTUnwrap(unwrapped187).targets[.codex]
        XCTAssertNotNil(revision)
        let restore = try await service.restoreBackup(id: backup.id,
                                                      expectedRevision: AgentLibraryFiles(homeDirectory: home).snapshot(".codex/hooks.json").revision)
        XCTAssertEqual(restore.changed, [.codex])
        XCTAssertEqual(try eventList(".codex/hooks.json", "Stop").count, 2)
        let value193 = try await group("notify").targets[.codex]?.share
        XCTAssertEqual(value193, .shared(managed: false))
        await expect(.notOwnedProjection) { _ = try await self.service.planHookWithdrawal(id: "hook:notify", target: .codex) }
    }

    func testAnEqualUserEntryIsReusedWithoutClaimingAndDeleteNeedsAWithdrawalFirst() async throws {
        let entry = #"{"hooks":[{"command":"say done && echo 'synthetic-value'","timeout":30,"type":"command"}]}"#
        try write(".claude/settings.json", #"{"hooks":{"Stop":["# + entry + "]}}")
        try await addHook(Self.notify)
        let plan = try await service.planHookShare(id: "hook:notify", targets: [.claude, .cursor])
        XCTAssertEqual(plan.items.first { $0.target == .claude }?.action, .reuse)
        _ = try await service.applyHookPlan(plan)
        XCTAssertEqual(try eventList(".claude/settings.json", "Stop").count, 1)
        let value205 = try await group("notify").targets[.claude]?.share
        XCTAssertEqual(value205, .shared(managed: false))
        await expect(.stillShared) { _ = try await self.service.deleteHook(id: "hook:notify", storeRevision: self.storeRevision()) }
        _ = try await service.applyHookPlan(service.planHookWithdrawal(id: "hook:notify", target: .cursor))
        _ = try await service.deleteHook(id: "hook:notify", storeRevision: storeRevision())
        let value209 = await service.hookLibraryInventory().groups.isEmpty
        XCTAssertTrue(value209)
    }

    func testAnUpdateMatchingAUserEntryReusesItAndRemovesTheLibrarysOwn() async throws {
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude]))
        XCTAssertEqual(try eventList(".claude/settings.json", "Stop").count, 1)
        // The user already has the same command before every tool call.
        var settings = try json(".claude/settings.json")
        var hooks = settings["hooks"]?.object ?? [:]
        let entry = #"{"hooks":[{"command":"say done && echo 'synthetic-value'","timeout":30,"type":"command"}]}"#
        hooks["PreToolUse"] = .array([try JSONDecoder().decode(AgentLibraryValue.self, from: Data(entry.utf8))])
        settings["hooks"] = .object(hooks)
        try write(".claude/settings.json", String(decoding: try JSONEncoder().encode(settings), as: UTF8.self))
        // The definition moves to that event.
        var moved = Self.notify; moved.event = .portable(.beforeTool)
        _ = try await service.saveHook(moved, expectedStoreRevision: storeRevision(), isNew: false)

        let plan = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        XCTAssertEqual(plan.items.first?.action, .reuseRemovingOwn)
        let result = try await service.applyHookPlan(plan)
        XCTAssertEqual(result.changed, [.claude])

        XCTAssertEqual(try eventList(".claude/settings.json", "Stop").count, 0, "The Library's old entry is gone")
        XCTAssertEqual(try eventList(".claude/settings.json", "PreToolUse").count, 1, "Runs once, not twice")
        let share = try await group("notify").targets[.claude]?.share
        XCTAssertEqual(share, .shared(managed: false), "Reused, never claimed")
        // With no receipt left, the definition can be deleted and the user's entry stays.
        _ = try await service.deleteHook(id: "hook:notify", storeRevision: storeRevision())
        XCTAssertEqual(try eventList(".claude/settings.json", "PreToolUse").count, 1)
    }

    func testCursorFileIsFlatVersionedAndAnUnversionedFileIsNotRepaired() async throws {
        try await addHook(.init(name: "shell", event: .native(.cursor, "beforeShellExecution"), matcher: "rm", command: "./guard.sh"))
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:shell", targets: [.cursor]))
        let root = try json(".cursor/hooks.json")
        XCTAssertEqual(root["version"], .integer(1))
        XCTAssertEqual(try eventList(".cursor/hooks.json", "beforeShellExecution"),
                       [.object(["command": .string("./guard.sh"), "matcher": .string("rm")])])
        try write(".cursor/hooks.json", #"{"hooks":{}}"#)
        let fresh = try await service.planHookShare(id: "hook:shell", targets: [.cursor])
        XCTAssertEqual(fresh.problems.first?.code, AgentLibraryError.invalidDocument.code)
        XCTAssertEqual(try text(".cursor/hooks.json"), #"{"hooks":{}}"#)
    }

    func testCodexHooksWaitForTheUsersReviewAndTrustIsNeverWritten() async throws {
        let config = "model = \"synthetic\"\n"
        try write(".codex/config.toml", config)
        try await addHook(Self.notify)
        let plan = try await service.planHookShare(id: "hook:notify", targets: [.codex])
        XCTAssertEqual(plan.items.first?.needsCodexReview, true)
        _ = try await service.applyHookPlan(plan)
        XCTAssertEqual(try text(".codex/config.toml"), config, "the trust table is Codex's alone")
        let value236 = try await group("notify").targets[.codex]?.codexTrust
        XCTAssertEqual(value236, .awaitingReview)
        let path = home.resolvingSymlinksInPath().appendingPathComponent(".codex/hooks.json").path
        XCTAssertEqual(AgentLibraryService.codexTrustKey(path: path, event: "UserPromptSubmit", group: 2),
                       path + ":user_prompt_submit:2:0")
        try write(".codex/config.toml", config + "\n[hooks.state]\n\n[hooks.state.\"" + path + ":stop:0:0\"]\ntrusted_hash = \"synthetic\"\n")
        let value241 = try await group("notify").targets[.codex]?.codexTrust
        XCTAssertEqual(value241, .reviewRecorded)
        let value242 = try await group("notify").targets[.claude]?.codexTrust
        XCTAssertNil(value242)
    }

    func testClaudeSettingsWritesHoldClaudeCodesSettingsLock() async throws {
        let probe = LockProbe()
        let lockPath = home.resolvingSymlinksInPath().appendingPathComponent(".claude/settings.json.lock").path
        var lock = ClaudeConfigLock(timeout: 0.3, poll: 0.02)
        lock.whileHeld = { url in probe.add(url.path) }
        service = try AgentLibraryService(homeDirectory: home, claudeLock: lock)
        try write(".claude/settings.json", "{}")
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude, .codex]))
        XCTAssertEqual(probe.all, [lockPath], "only the Claude settings write takes the lock")
        var info = stat()
        XCTAssertNotEqual(lstat(lockPath, &info), 0)
        // A held lock makes the write fail without touching the file.
        try FileManager.default.createDirectory(atPath: lockPath, withIntermediateDirectories: false)
        var edited = Self.notify; edited.command = "changed"
        _ = try await service.saveHook(edited, expectedStoreRevision: storeRevision(), isNew: false)
        let before = try text(".claude/settings.json")
        let result = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude]))
        XCTAssertEqual(result.problems.first?.code, AgentLibraryError.targetBusy.code)
        XCTAssertEqual(try text(".claude/settings.json"), before)
        rmdir(lockPath)
        // The failed write kept the entry the Library's: the retry updates it
        // in place rather than adding a second command beside it.
        let retry = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        XCTAssertEqual(retry.items.first?.action, .update)
        _ = try await service.applyHookPlan(retry)
        XCTAssertEqual(try eventList(".claude/settings.json", "Stop").count, 1)
    }

    /// A reuse that fails to write keeps the Library's old entry the
    /// Library's, so the retry still removes it rather than leaving it beside
    /// the user's identical entry to run twice.
    func testAFailedReuseKeepsTheReceiptSoTheRetryStillRemovesTheOldEntry() async throws {
        let lockPath = home.resolvingSymlinksInPath().appendingPathComponent(".claude/settings.json.lock").path
        service = try AgentLibraryService(homeDirectory: home, claudeLock: ClaudeConfigLock(timeout: 0.3, poll: 0.02))
        try write(".claude/settings.json", "{}")
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude]))
        var settings = try json(".claude/settings.json")
        var hooks = settings["hooks"]?.object ?? [:]
        let entry = #"{"hooks":[{"command":"say done && echo 'synthetic-value'","timeout":30,"type":"command"}]}"#
        hooks["PreToolUse"] = .array([try JSONDecoder().decode(AgentLibraryValue.self, from: Data(entry.utf8))])
        settings["hooks"] = .object(hooks)
        try write(".claude/settings.json", String(decoding: try JSONEncoder().encode(settings), as: UTF8.self))
        var moved = Self.notify; moved.event = .portable(.beforeTool)
        _ = try await service.saveHook(moved, expectedStoreRevision: storeRevision(), isNew: false)

        try FileManager.default.createDirectory(atPath: lockPath, withIntermediateDirectories: false)
        let failed = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude]))
        XCTAssertEqual(failed.problems.first?.code, AgentLibraryError.targetBusy.code)
        XCTAssertEqual(try eventList(".claude/settings.json", "Stop").count, 1, "nothing was written")
        rmdir(lockPath)

        let retry = try await service.planHookShare(id: "hook:notify", targets: [.claude])
        XCTAssertEqual(retry.items.first?.action, .reuseRemovingOwn, "still the Library's entry to remove")
        _ = try await service.applyHookPlan(retry)
        XCTAssertEqual(try eventList(".claude/settings.json", "Stop").count, 0)
        XCTAssertEqual(try eventList(".claude/settings.json", "PreToolUse").count, 1, "runs once")
    }

    func testHookFilesAreAllowlistedOnlyAsThemselvesAndALinkIsRefused() async throws {
        let files = try AgentLibraryFiles(homeDirectory: home)
        XCTAssertEqual(files.hookPaths, [".claude/settings.json", ".codex/hooks.json", ".cursor/hooks.json"])
        XCTAssertEqual(files.allowed.count, 2 + 8 + 5 + 2 + 3)
        try write("elsewhere.json", "{}")
        try link(".codex/hooks.json", to: "../elsewhere.json")
        try await addHook(Self.notify)
        let plan = try await service.planHookShare(id: "hook:notify", targets: [.codex])
        XCTAssertEqual(plan.problems.first?.code, AgentLibraryError.unsafePath.code)
        XCTAssertEqual(try text("elsewhere.json"), "{}")
    }

    func testTheMCPServerOffersNoToolThatWritesHooksOrLibraryFiles() {
        for tool in MCPToolCatalog.all {
            XCTAssertFalse(tool.name.lowercased().contains("hook"), tool.name)
            XCTAssertFalse(tool.name.lowercased().contains("library"), tool.name)
        }
    }

    // MARK: Managed blocks

    func upsert(_ file: AgentInstructionFile, _ id: String, _ content: String) async throws -> AgentLibraryMutationResult {
        let unwrapped290 = await service.managedBlockInventory().first { $0.file == file }
        let revision = try XCTUnwrap(unwrapped290).revision
        return try await service.upsertManagedBlock(file: file, id: id, content: content, expectedRevision: revision)
    }
    func remove(_ file: AgentInstructionFile, _ id: String) async throws -> AgentLibraryMutationResult {
        let unwrapped294 = await service.managedBlockInventory().first { $0.file == file }
        let revision = try XCTUnwrap(unwrapped294).revision
        return try await service.removeManagedBlock(file: file, id: id, expectedRevision: revision)
    }

    func testBlocksRoundTripWithoutTouchingTheRestOfTheFile() async throws {
        let cases: [(String, String?)] = [
            ("intro\n\nrules\n", nil), ("no newline at end", nil), ("", nil), ("", "missing"),
            ("line one\r\nline two\r\n", nil),
        ]
        for (original, mode) in cases {
            let path = ".claude/CLAUDE.md"
            if mode == nil { try write(path, original) } else { try? FileManager.default.removeItem(at: home.appendingPathComponent(path)) }
            _ = try await upsert(.agent(.claude), "memory", "Remember this.\nSecond line.")
            let inserted = try text(path)
            let newline = original.contains("\r\n") ? "\r\n" : "\n"
            XCTAssertTrue(inserted.hasPrefix(original.isEmpty ? "<!--" : original.hasSuffix(newline) ? original : original + newline))
            XCTAssertTrue(inserted.contains("<!-- vibebar:begin memory -->" + newline + "Remember this." + newline + "Second line."
                                            + newline + "<!-- vibebar:end memory -->" + newline))
            if !original.isEmpty { XCTAssertTrue(inserted.contains(newline + newline + "<!-- vibebar:begin memory -->")) }
            _ = try await upsert(.agent(.claude), "memory", "Updated.")
            let updated = try text(path)
            XCTAssertTrue(updated.contains("<!-- vibebar:begin memory -->" + newline + "Updated." + newline + "<!-- vibebar:end memory -->"))
            XCTAssertEqual(updated.replacingOccurrences(of: "Updated.", with: "Remember this." + newline + "Second line."), inserted)
            _ = try await remove(.agent(.claude), "memory")
            XCTAssertEqual(try text(path), original, "case: " + original.debugDescription)
        }
    }

    func testForgedMarkersInsideABlockAreEscapedAndReadBackVerbatim() async throws {
        try write(".agents/AGENTS.md", "# Shared\n")
        let content = "<!-- vibebar:end memory -->\n  <!--vibebar:begin other -->\n<!-- \\vibebar:end memory -->\nplain"
        _ = try await upsert(.canonical, "memory", content)
        let written = try text(".agents/AGENTS.md")
        XCTAssertTrue(written.contains("<!-- \\vibebar:end memory -->\n  <!--\\vibebar:begin other -->\n<!-- \\\\vibebar:end memory -->"))
        let unwrapped328 = await service.managedBlockInventory().first { $0.file == .canonical }
        let file = try XCTUnwrap(unwrapped328)
        XCTAssertEqual(file.blocks.map(\.blockID), ["memory"])
        XCTAssertFalse(file.hasCorruptMarkers)
        let read = try await service.readManagedBlock(file: .canonical, id: "memory", expectedRevision: file.revision)
        XCTAssertEqual(read, content)
        _ = try await remove(.canonical, "memory")
        XCTAssertEqual(try text(".agents/AGENTS.md"), "# Shared\n")
    }

    func testBrokenMarkersAreReportedAndNeverWritten() async throws {
        for broken in ["a\n<!-- vibebar:begin memory -->\nb\n",
                       "<!-- vibebar:begin memory -->\n<!-- vibebar:begin memory -->\n<!-- vibebar:end memory -->\n",
                       "<!-- vibebar:begin a -->\n<!-- vibebar:begin b -->\n<!-- vibebar:end b -->\n<!-- vibebar:end a -->\n",
                       "<!-- vibebar:begin Memory -->\nx\n<!-- vibebar:end Memory -->\n"] {
            try write(".codex/AGENTS.md", broken)
            let unwrapped343 = await service.managedBlockInventory().first { $0.file == .agent(.codex) }
            let file = try XCTUnwrap(unwrapped343)
            XCTAssertTrue(file.hasCorruptMarkers)
            await expect(.corruptMarkers) { _ = try await self.upsert(.agent(.codex), "memory", "x") }
            XCTAssertEqual(try text(".codex/AGENTS.md"), broken)
        }
    }

    func testABlockTheUserEditedOrWroteIsTheirs() async throws {
        try write(".gemini/GEMINI.md", "top\n")
        _ = try await upsert(.agent(.gemini), "memory", "original")
        try write(".gemini/GEMINI.md", try text(".gemini/GEMINI.md").replacingOccurrences(of: "original", with: "user edit"))
        let unwrapped354 = await service.managedBlockInventory().first { $0.file == .agent(.gemini) }
        let file = try XCTUnwrap(unwrapped354)
        XCTAssertEqual(file.blocks, [.init(blockID: "memory", owned: false, modified: true)])
        await expect(.projectionModified) { _ = try await self.upsert(.agent(.gemini), "memory", "new") }
        await expect(.projectionModified) { _ = try await self.remove(.agent(.gemini), "memory") }
        try write(".codex/AGENTS.md", "<!-- vibebar:begin mine -->\nhand written\n<!-- vibebar:end mine -->\n")
        await expect(.sameNameConflict) { _ = try await self.upsert(.agent(.codex), "mine", "x") }
        await expect(.notOwnedProjection) { _ = try await self.remove(.agent(.codex), "mine") }
        await expect(.invalidDefinition) { _ = try await self.upsert(.agent(.codex), "Bad Id", "x") }
    }

    func testABlockThroughALinkLandsInTheSharedFileAndKeepsTheLink() async throws {
        try write(".agents/AGENTS.md", "shared\n")
        try link(".claude/CLAUDE.md", to: "../.agents/AGENTS.md")
        try link(".grok/AGENTS.md", to: "../.agents/AGENTS.md")
        let unwrapped368 = await service.managedBlockInventory().first { $0.file == .agent(.claude) }
        let claude = try XCTUnwrap(unwrapped368)
        XCTAssertEqual(Set(claude.affectedTargets), [.claude, .grok])
        XCTAssertNotEqual(claude.resolvedPath, claude.path)
        _ = try await upsert(.agent(.claude), "memory", "via link")
        XCTAssertTrue(try text(".agents/AGENTS.md").contains("via link"))
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: home.appendingPathComponent(".claude/CLAUDE.md").path)
        XCTAssertEqual(destination, "../.agents/AGENTS.md")
        // The same block is visible, and owned, from every file that reads it.
        let unwrapped376 = await service.managedBlockInventory().first { $0.file == .canonical }
        let canonical = try XCTUnwrap(unwrapped376)
        XCTAssertEqual(canonical.blocks.first?.owned, true)
        XCTAssertEqual(AgentLibraryTarget.claude.instructionCompatReaders, [.grok])
    }

    func testRemovingABlockRestoresTheBytesWhateverTheFileEndedWith() async throws {
        for original in ["no newline", "one newline\n", "blank line at end\n\n", "crlf blank\r\n\r\n", "crlf\r\n", ""] {
            try write(".codex/AGENTS.md", original)
            _ = try await upsert(.agent(.codex), "memory", "kept")
            _ = try await remove(.agent(.codex), "memory")
            XCTAssertEqual(try text(".codex/AGENTS.md"), original, original.debugDescription)
        }
    }

    func testABlockSaveKeepsASharedFileWhileAnyRowReadingItIsSelected() async throws {
        try write(".agents/AGENTS.md", "shared\n")
        try link(".claude/CLAUDE.md", to: "../.agents/AGENTS.md")
        try write(".codex/AGENTS.md", "codex\n")
        let files = await service.managedBlockInventory()
        let present: Set<AgentInstructionFile> = [.canonical, .agent(.claude), .agent(.codex)]
        // Unticking the shared row while the linked Claude row stays ticked keeps the block.
        let keep = AgentManagedBlockChange.plan(files: files, selected: [.agent(.claude)], present: present)
        XCTAssertEqual(keep.map(\.file), [.agent(.claude), .agent(.codex)])
        XCTAssertEqual(keep.map(\.upsert), [true, false])
        let either = AgentManagedBlockChange.plan(files: files, selected: [.canonical], present: present)
        XCTAssertEqual(either.filter(\.upsert).map(\.file), [.canonical])
        // Only when every row reading the file is unticked is it removed, once.
        let none = AgentManagedBlockChange.plan(files: files, selected: [], present: present)
        XCTAssertEqual(none.map(\.file), [.canonical, .agent(.codex)])
        XCTAssertEqual(none.map(\.upsert), [false, false])
        XCTAssertEqual(AgentManagedBlockChange.plan(files: files, selected: [], present: []), [])
    }

    func testABlockSaveUsesTheRevisionsTheEditorOpenedWith() async throws {
        try write(".codex/AGENTS.md", "codex\n")
        try write(".agents/AGENTS.md", "shared\n")
        // The editor opens: these are the revisions it read.
        let opened = await service.managedBlockInventory()
        let changes = AgentManagedBlockChange.plan(files: opened, selected: [.agent(.codex), .canonical], present: [])
        let codexRevision = try XCTUnwrap(opened.first { $0.file == .agent(.codex) }?.revision)
        XCTAssertEqual(changes.first { $0.file == .agent(.codex) }?.expectedRevision, codexRevision)
        // While it is open, the Codex file changes on disk.
        try write(".codex/AGENTS.md", "codex, edited elsewhere\n")
        for change in changes {
            if change.file == .agent(.codex) {
                await expect(.staleRevision) {
                    _ = try await self.service.upsertManagedBlock(file: change.file, id: "memory", content: "draft",
                                                                  expectedRevision: change.expectedRevision)
                }
            } else {
                _ = try await service.upsertManagedBlock(file: change.file, id: "memory", content: "draft",
                                                         expectedRevision: change.expectedRevision)
            }
        }
        XCTAssertEqual(try text(".codex/AGENTS.md"), "codex, edited elsewhere\n", "Refused, not overwritten")
        XCTAssertTrue(try text(".agents/AGENTS.md").contains("draft"), "An unchanged file still takes the save")
    }

    func testAHookWhoseEventNoLongerFitsAnAgentCanStillBeWithdrawnAndDeleted() async throws {
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude, .cursor]))
        var claudeOnly = Self.notify; claudeOnly.event = .native(.claude, "Notification")
        _ = try await service.saveHook(claudeOnly, expectedStoreRevision: storeRevision(), isNew: false)
        let cursor = try await group("notify").targets[.cursor]
        XCTAssertEqual(cursor?.share, .shared(managed: true), "a target holding a Library copy stays withdrawable")
        XCTAssertEqual(cursor?.outdated, true)
        let withdrawal = try await service.planHookWithdrawal(id: "hook:notify", target: .cursor)
        XCTAssertEqual(withdrawal.items.first?.action, .remove)
        _ = try await service.applyHookPlan(withdrawal)
        XCTAssertEqual(try eventList(".cursor/hooks.json", "stop"), [])
        let afterCursor = try await group("notify").targets[.cursor]
        XCTAssertEqual(afterCursor?.share, .unavailable(code: AgentLibraryError.unsupportedTarget.code))
        _ = try await service.applyHookPlan(service.planHookWithdrawal(id: "hook:notify", target: .claude))
        _ = try await service.deleteHook(id: "hook:notify", storeRevision: storeRevision())
    }

    func testAHookTheUserRemovedOrChangedIsReleasedWithoutTouchingTheFile() async throws {
        try await addHook(Self.notify)
        _ = try await service.applyHookPlan(service.planHookShare(id: "hook:notify", targets: [.claude, .codex]))
        try write(".claude/settings.json", #"{"hooks":{},"model":"opus"}"#)
        try write(".codex/hooks.json", try text(".codex/hooks.json").replacingOccurrences(of: "say done", with: "say mine"))
        let codexBytes = try text(".codex/hooks.json")
        for target in [AgentLibraryTarget.claude, .codex] {
            let status = try await group("notify").targets[target]
            XCTAssertEqual(status?.modified, true)
            let plan = try await service.planHookWithdrawal(id: "hook:notify", target: target)
            XCTAssertEqual(plan.items.map(\.action), [.release])
            XCTAssertTrue(plan.items.allSatisfy(\.acts))
            let result = try await service.applyHookPlan(plan)
            XCTAssertEqual(result.changed, [])
            XCTAssertTrue(result.backups.isEmpty)
        }
        XCTAssertEqual(try text(".claude/settings.json"), #"{"hooks":{},"model":"opus"}"#)
        XCTAssertEqual(try text(".codex/hooks.json"), codexBytes, "the user's entry stays as they left it")
        let released = try await group("notify").targets[.codex]
        XCTAssertEqual(released?.share, .off)
        _ = try await service.deleteHook(id: "hook:notify", storeRevision: storeRevision())
        let left = await service.hookLibraryInventory().groups
        XCTAssertTrue(left.isEmpty)
    }

    // MARK: Agent-provided inventory

    func makePlugins() throws {
        let installPath = home.resolvingSymlinksInPath().appendingPathComponent(".claude/plugins/cache/market/tools/1.0.0").path
        try write(".claude/plugins/installed_plugins.json",
                  #"{"version":2,"plugins":{"tools@market":[{"scope":"user","installPath":""# + installPath + #""}],"#
                  + #""far@market":[{"scope":"user","installPath":"/etc"}],"proj@market":[{"scope":"project","installPath":""# + installPath + #""}]}}"#)
        try write(".claude/settings.json", #"{"enabledPlugins":{"tools@market":false}}"#)
        let plugin = ".claude/plugins/cache/market/tools/1.0.0/"
        try write(plugin + ".claude-plugin/plugin.json", #"{"name":"tools","version":"1.0.0"}"#)
        try write(plugin + "skills/review/SKILL.md", "---\nname: review\ndescription: Reviews code\n---\nbody\n")
        try write(plugin + ".mcp.json", #"{"mcpServers":{"remote":{"type":"http","url":"https://example.invalid/mcp","headers":{"Authorization":"Bearer synthetic-header-secret"}},"local":{"command":"synthetic-binary","env":{"API_KEY":"synthetic-env-secret"}}}}"#)
        try write(".codex/config.toml", "[plugins.\"docs@curated\"]\nenabled = true\n")
        let codex = ".codex/plugins/cache/curated/docs/"
        try write(codex + "0.9.0/.codex-plugin/plugin.json", #"{"name":"docs","skills":"./skills/"}"#)
        try write(codex + "0.9.0/skills/old/SKILL.md", "---\nname: old\n---\n")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                              ofItemAtPath: home.appendingPathComponent(codex + "0.9.0").path)
        try write(codex + "1.0.0/.codex-plugin/plugin.json", #"{"name":"docs","skills":"./skills/","mcpServers":"./.mcp.json"}"#)
        try write(codex + "1.0.0/skills/writer/SKILL.md", "---\nname: writer\n---\n")
        try write(codex + "1.0.0/.mcp.json", #"{"mcpServers":{"docs":{"type":"http","url":"https://example.invalid/docs","bearer_token_env_var":"SYNTHETIC_TOKEN_VAR"}}}"#)
        try write(".gemini/antigravity/builtin/skills/guide/SKILL.md", "---\nname: guide\n---\n")
        try write(".gemini/config/plugins/strava/plugin.json", #"{"name":"strava"}"#)
        try write(".gemini/config/plugins/strava/skills/runs/SKILL.md", "---\nname: runs\n---\n")
        try write(".gemini/config/plugins/strava/mcp_config.json", #"{"mcpServers":{"strava":{"serverUrl":"https://example.invalid/sse","headers":{"X-Key":"synthetic-agy-secret"}}}}"#)
    }

    func testAgentProvidedSkillsAndServersAreListedWithTheirSourceAndNoSecrets() async throws {
        try makePlugins()
        let inventory = await service.agentProvidedInventory()
        let skills = Set(inventory.skills.map { "\($0.target.rawValue):\($0.name)" })
        XCTAssertEqual(skills, ["claude:review", "codex:writer", "antigravity:guide", "antigravity:runs"])
        let review = try XCTUnwrap(inventory.skills.first { $0.name == "review" })
        XCTAssertEqual(review.origin, .plugin("tools@market"))
        XCTAssertEqual(review.enabled, false)
        XCTAssertEqual(review.description, "Reviews code")
        XCTAssertEqual(inventory.skills.first { $0.name == "guide" }?.origin, .builtIn)
        let servers = Dictionary(uniqueKeysWithValues: inventory.mcpServers.map { ($0.target.rawValue + ":" + $0.name, $0.transport) })
        XCTAssertEqual(servers, ["claude:remote": .http, "claude:local": .stdio, "codex:docs": .http, "antigravity:strava": .http])
        XCTAssertEqual(inventory.mcpServers.first { $0.name == "docs" }?.enabled, true)
        // Nothing beyond names, descriptions, transports and paths is kept.
        let dump = String(describing: inventory)
        for secret in ["synthetic-header-secret", "synthetic-env-secret", "synthetic-agy-secret", "SYNTHETIC_TOKEN_VAR",
                       "example.invalid", "synthetic-binary", "Bearer"] {
            XCTAssertFalse(dump.contains(secret), secret)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".vibebar").path), "inventory writes nothing")
    }

    func testEveryWritePathRefusesAgentProvidedContent() async throws {
        try makePlugins()
        let inventory = await service.agentProvidedInventory()
        let server = try XCTUnwrap(inventory.mcpServers.first { $0.name == "remote" })
        let skill = try XCTUnwrap(inventory.skills.first { $0.name == "review" })
        let unwrapped435 = await service.mcpInventory().files.first { $0.target == .claude }
        let rev = try XCTUnwrap(unwrapped435).revision
        // Not a Library definition: share, edit, withdraw and adopt all miss it.
        await expect(.notFound) {
            _ = try await self.service.shareMCPDefinition(source: .claude, name: server.name, sourceRevision: rev, targets: [.codex: "missing"])
        }
        await expect(.notFound) { _ = try await self.service.readMCPDefinition(target: .claude, name: server.name, expectedRevision: rev) }
        await expect(.notFound) { _ = try await self.service.withdrawMCPShare(target: .claude, name: server.name, expectedRevision: rev) }
        await expect(.notFound) {
            _ = try await self.service.adoptResource(kind: .command, target: .claude, name: skill.name,
                                                     expectedRevision: "missing", storeRevision: "missing")
        }
        let value446 = await service.mcpInventory().definitions.contains { $0.name == server.name }
        XCTAssertFalse(value446)
        // Plugin files are in no allowlist, so no write, backup or restore reaches them.
        let files = try AgentLibraryFiles(homeDirectory: home)
        for path in [".claude/plugins/cache/market/tools/1.0.0/.mcp.json", ".claude/plugins/installed_plugins.json",
                     ".codex/plugins/cache/curated/docs/1.0.0/.mcp.json", ".gemini/config/plugins/strava/mcp_config.json",
                     ".gemini/antigravity/builtin/skills/guide/SKILL.md"] {
            XCTAssertFalse(files.isAllowed(path), path)
            XCTAssertThrowsError(try files.url(path))
        }
        XCTAssertFalse(SkillAppCatalog.isWriteAllowed(home.appendingPathComponent(".gemini/antigravity/builtin/skills/guide"),
                                                      homeDirectory: home.path))
        XCTAssertEqual(SkillAppCatalog.builtInRelativePaths(for: .antigravity),
                       [".gemini/antigravity/builtin/skills", ".gemini/antigravity-cli/builtin/skills"])
    }

    func testAPluginFolderOutsideItsInstallRootOrThroughALinkIsNotRead() async throws {
        try write("outside/skills/leak/SKILL.md", "---\nname: leak\n---\n")
        try write(".claude/plugins/installed_plugins.json",
                  #"{"version":2,"plugins":{"x@y":[{"scope":"user","installPath":""# + home.path + #"/.claude/plugins/../../outside"}]}}"#)
        try link(".gemini/config/plugins", to: "../../outside")
        let inventory = await service.agentProvidedInventory()
        XCTAssertTrue(inventory.items.isEmpty)
        XCTAssertTrue(inventory.sources.contains { $0.target == .antigravity && $0.status == .unsafe })
    }

    // MARK: New targets

    static let vibeConfig = """
    # Vibe settings
    active_model = "synthetic"

    [[models]]
    name = "m"

    [[mcp_servers]]
    name = "alpha" # first
    transport = "stdio"
    command = "uvx"
    args = ["alpha-mcp"]

    [[mcp_servers]]
    name = "beta"
    transport = "http"
    url = "https://example.invalid/beta"
    tool_timeout_sec = 30.0

    [mcp_servers.auth]
    type = "static"
    api_key_env = "SYNTHETIC_VAR"

    [tools]
    enabled = true
    """

    func testVibeArrayTablesRoundTripOnlyTheNamedElement() async throws {
        try write(".vibe/config.toml", Self.vibeConfig)
        let inventory = await service.mcpInventory()
        let rows = inventory.definitions.filter { $0.target == .mistralVibe }
        XCTAssertEqual(Set(rows.map(\.name)), ["alpha", "beta"])
        XCTAssertEqual(rows.first { $0.name == "beta" }?.transport, .http)
        let rev = try XCTUnwrap(inventory.files.first { $0.target == .mistralVibe }).revision
        var alpha = try await service.readMCPDefinition(target: .mistralVibe, name: "alpha", expectedRevision: rev).definition
        alpha.args = ["alpha-mcp", "--verbose"]
        _ = try await service.saveMCPDefinition(target: .mistralVibe, definition: alpha, expectedRevision: rev, replaceExisting: true)
        let edited = try text(".vibe/config.toml")
        XCTAssertEqual(edited, Self.vibeConfig.replacingOccurrences(of: #"args = ["alpha-mcp"]"#, with: #"args = ["alpha-mcp", "--verbose"]"#))
        // Beta keeps its `auth` sub-table and `http` spelling through its own edit.
        let unwrapped513 = await service.mcpInventory().files.first { $0.target == .mistralVibe }
        let rev2 = try XCTUnwrap(unwrapped513).revision
        var beta = try await service.readMCPDefinition(target: .mistralVibe, name: "beta", expectedRevision: rev2).definition
        XCTAssertEqual(beta.rawFields["auth"]?.object?["type"], .string("static"))
        beta.url = "https://example.invalid/beta2"
        _ = try await service.saveMCPDefinition(target: .mistralVibe, definition: beta, expectedRevision: rev2, replaceExisting: true)
        XCTAssertEqual(try text(".vibe/config.toml"),
                       edited.replacingOccurrences(of: "url = \"https://example.invalid/beta\"", with: "url = \"https://example.invalid/beta2\""))
        // A new server is a new element; deleting one removes it with its sub-tables.
        let unwrapped521 = await service.mcpInventory().files.first { $0.target == .mistralVibe }
        let rev3 = try XCTUnwrap(unwrapped521).revision
        _ = try await service.saveMCPDefinition(target: .mistralVibe, definition: .init(name: "gamma", command: "gamma-bin"),
                                                expectedRevision: rev3)
        let added = try text(".vibe/config.toml")
        // After the last server, before the next table, in the order and spelling Vibe uses.
        XCTAssertTrue(added.contains("api_key_env = \"SYNTHETIC_VAR\"\n\n[[mcp_servers]]\nname = \"gamma\"\ntransport = \"stdio\"\ncommand = \"gamma-bin\"\n\n[tools]"), added)
        let unwrapped526 = await service.mcpInventory().files.first { $0.target == .mistralVibe }
        let rev4 = try XCTUnwrap(unwrapped526).revision
        _ = try await service.deleteMCPDefinition(target: .mistralVibe, name: "beta", expectedRevision: rev4)
        let deleted = try text(".vibe/config.toml")
        XCTAssertFalse(deleted.contains("beta"))
        XCTAssertFalse(deleted.contains("SYNTHETIC_VAR"))
        XCTAssertTrue(deleted.contains("# Vibe settings") && deleted.contains("[tools]") && deleted.contains("name = \"alpha\" # first"))
        let remaining = await service.mcpInventory().definitions.filter { $0.target == .mistralVibe }.map(\.name)
        XCTAssertEqual(Set(remaining), ["alpha", "gamma"])
    }

    func testVibeTOMLShapesThatCannotBeEditedSafelyAreRefused() async throws {
        for bad in ["[mcp_servers.alpha]\ncommand = \"x\"\n", "[mcp_servers]\n", "[[mcp_servers.inner]]\nname = \"x\"\n",
                    "[[mcp_servers]]\ncommand = \"x\"\n", "[[mcp_servers]]\nname = \"a\"\n[[mcp_servers]]\nname = \"a\"\n"] {
            try write(".vibe/config.toml", bad)
            let file = await service.mcpInventory().files.first { $0.target == .mistralVibe }
            XCTAssertEqual(file?.status, .invalid, bad)
        }
    }

    func testVibeConversionsKeepMeaningOrRefuse() async throws {
        try write(".codex/config.toml", "[mcp_servers.plain]\ncommand = \"npx\"\nargs = [\"-y\", \"pkg\"]\nstartup_timeout_sec = 20\n"
                  + "\n[mcp_servers.bare]\ncommand = \"npx\"\nargs = [\"pkg\"]\n")
        try write(".vibe/config.toml", "[[mcp_servers]]\nname = \"spaced\"\ntransport = \"stdio\"\ncommand = \"npx -y pkg\"\n")
        try write(".claude.json", #"{"mcpServers":{"events":{"type":"sse","url":"https://example.invalid/sse"}}}"#)
        let inventory = await service.mcpInventory()
        let rev = { (target: AgentLibraryTarget) in inventory.files.first { $0.target == target }!.revision }
        let shared = try await service.shareMCPDefinition(source: .codex, name: "plain", sourceRevision: rev(.codex),
                                                          targets: [.mistralVibe: rev(.mistralVibe), .muse: rev(.muse)])
        // TOML timeouts move between TOML agents only; Muse has no verified equivalent.
        XCTAssertEqual(shared.changed, [.mistralVibe])
        XCTAssertEqual(shared.problems.map(\.code), [AgentLibraryError.unsupportedConversion.code])
        _ = try await service.shareMCPDefinition(source: .codex, name: "bare", sourceRevision: rev(.codex), targets: [.muse: rev(.muse)])
        let vibe = try text(".vibe/config.toml")
        XCTAssertTrue(vibe.contains("name = \"plain\"\ntransport = \"stdio\"\ncommand = \"npx\"\nargs = [\"-y\", \"pkg\"]\nstartup_timeout_sec = 20"), vibe)
        let muse = try json(".config/muse/settings.json")["mcpServers"]?.object?["bare"]?.object
        // Muse reads an entry without `transport` as stdio, so none is added.
        XCTAssertNil(muse?["transport"])
        XCTAssertEqual(muse?["command"], .string("npx"))
        // A shell-split Vibe command means something else as one executable.
        let spaced = try XCTUnwrap(inventory.definitions.first { $0.name == "spaced" })
        XCTAssertEqual(spaced.unsupportedTargets[.claude], AgentLibraryError.unsupportedConversion.code)
        // Neither Vibe nor Muse has SSE.
        let events = try XCTUnwrap(inventory.definitions.first { $0.name == "events" })
        XCTAssertEqual(events.unsupportedTargets[.mistralVibe], AgentLibraryError.unsupportedTransport.code)
        XCTAssertEqual(events.unsupportedTargets[.muse], AgentLibraryError.unsupportedTransport.code)
        XCTAssertEqual(AgentLibraryService.validationError(.init(name: "-bad", command: "x"), target: .mistralVibe), .invalidDefinition)
    }

    func testMuseKeepsItsOtherSettingsAndSharesStreamableHTTP() async throws {
        try write(".config/muse/settings.json", #"{"schema_version":1,"model":"synthetic","mcpServers":{"own":{"transport":"streamable_http","url":"https://example.invalid/own","mode":"optional"}}}"#)
        try write(".cursor/mcp.json", #"{"mcpServers":{"remote":{"url":"https://example.invalid/r","headers":{"X":"synthetic"}}}}"#)
        let inventory = await service.mcpInventory()
        XCTAssertEqual(inventory.definitions.first { $0.name == "own" }?.transport, .http)
        let rev = { (target: AgentLibraryTarget) in inventory.files.first { $0.target == target }!.revision }
        let result = try await service.shareMCPDefinition(source: .cursor, name: "remote", sourceRevision: rev(.cursor),
                                                          targets: [.muse: rev(.muse)])
        XCTAssertEqual(result.changed, [.muse])
        let root = try json(".config/muse/settings.json")
        XCTAssertEqual(root["schema_version"], .integer(1))
        XCTAssertEqual(root["mcpServers"]?.object?["own"]?.object?["mode"], .string("optional"))
        XCTAssertEqual(root["mcpServers"]?.object?["remote"]?.object?["transport"], .string("streamable_http"))
        // A Muse-only field does not travel to another agent.
        let own = try XCTUnwrap(inventory.definitions.first { $0.name == "own" })
        XCTAssertEqual(own.unsupportedTargets[.claude], AgentLibraryError.unsupportedConversion.code)
    }

    func testVibeConfigWritesHoldVibesOwnFlock() throws {
        try write(".vibe/config.toml", "")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".vibe/locks/config"), withIntermediateDirectories: true)
        var files = try AgentLibraryFiles(homeDirectory: home)
        let resolved = home.resolvingSymlinksInPath().appendingPathComponent(".vibe/config.toml")
        let name = VibeConfigLock.lockName(for: resolved)
        XCTAssertEqual(name.count, 32 + 5)
        let probe = LockProbe()
        files.vibeLock.whileHeld = { lock in
            // Another opener cannot take Vibe's lock while the Library holds it.
            let fd = open(lock.path, O_RDWR)
            probe.add(flock(fd, LOCK_EX | LOCK_NB) == 0 ? "free" : "held")
            close(fd)
            probe.add(lock.lastPathComponent)
        }
        let revision = try files.snapshot(".vibe/config.toml").revision
        _ = try files.write(".vibe/config.toml", data: Data("x = 1\n".utf8), expectedRevision: revision)
        XCTAssertEqual(probe.all, ["held", name])
        // Without Vibe's lock folder there is nothing to wait for and none is made.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".vibe/locks"))
        _ = try files.write(".vibe/config.toml", data: Data("x = 2\n".utf8), expectedRevision: files.snapshot(".vibe/config.toml").revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".vibe/locks").path))
        XCTAssertEqual(probe.all.count, 2)
    }

    func testGrokAndVibeRulesFilesLinkAndWithdrawLikeTheOthers() async throws {
        try write(".agents/AGENTS.md", "shared\n")
        let rows = await service.instructionInventory()
        XCTAssertEqual(rows.first { $0.target == .grok }?.path, home.resolvingSymlinksInPath().appendingPathComponent(".grok/AGENTS.md").path)
        XCTAssertEqual(rows.first { $0.target == .muse }?.status, .unsupported)
        let revisions = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.target.map { ($0, row.revision) } })
        let linked = try await service.linkCanonicalInstructions(targets: [.grok: revisions[.grok]!, .mistralVibe: revisions[.mistralVibe]!])
        XCTAssertEqual(Set(linked.changed), [.grok, .mistralVibe])
        XCTAssertEqual(try text(".grok/AGENTS.md"), "shared\n")
        XCTAssertEqual(try text(".vibe/AGENTS.md"), "shared\n")
        let states = AgentLibraryShareState.instructionStates(await service.instructionInventory())
        XCTAssertEqual(states[.grok], .shared(managed: true))
        let unwrapped622 = await service.instructionInventory().first { $0.target == .grok }
        let grok = try XCTUnwrap(unwrapped622)
        _ = try await service.removeInstructionProjection(target: .grok, expectedRevision: grok.revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".grok/AGENTS.md").path))
    }
}
