import XCTest
@testable import VibeBarCore

/// Cold folders stay out of `memory.review`, `memory.save` can create a
/// hub, and `memory.verify` promotes a candidate. Every vault here is a
/// synthetic one in a temporary directory.
final class MemoryMigrationPrereqTests: XCTestCase {
    private typealias V = MemoryTestVault

    private func ready(_ vault: MemoryTestVault, judge: any MemoryJudge = MemoryRuleJudge()) async throws -> MemoryEngine {
        let engine = try vault.engine(judge: judge)
        await engine.reconcile()
        return engine
    }

    private func status(_ vault: MemoryTestVault, _ path: String) -> String? {
        MemoryNoteParser.parse(relativePath: path, text: vault.read(path), folderClass: .normal).statusRaw
    }

    // MARK: Review excludes cold folders

    /// One note per review bucket, all under `archive/`.
    private func writeEveryBucket(_ vault: MemoryTestVault, folder: String) throws {
        try vault.write("\(folder)/candidate.md", V.note(id: V.ulid(101), title: "Old candidate", status: "candidate", body: "c\n"))
        try vault.write("\(folder)/contra.md", V.note(
            id: V.ulid(102), title: "Old contradiction", extra: ["contradicts: [\(V.ulid(101))]"], body: "x\n"
        ))
        try vault.write("\(folder)/plan (conflict 1).md", V.note(id: V.ulid(103), title: "Sync copy", body: "y\n"))
        try vault.write("\(folder)/stale.md", V.note(
            id: V.ulid(104), title: "Stale volatile", extra: ["verified: 2026-09-01"], body: "z\n"
        ).replacingOccurrences(of: "volatility: stable", with: "volatility: volatile"))
        try vault.write("\(folder)/big.md", V.note(
            id: V.ulid(105), title: "Big", body: String(repeating: "long line of text\n", count: 800)
        ))
        try vault.write("\(folder)/plain.md", "No front matter at all.\n")
        try vault.write("\(folder)/a/dup.md", V.note(id: V.ulid(106), title: "Dup one", body: "d1\n"))
        try vault.write("\(folder)/b/dup.md", V.note(id: V.ulid(107), title: "Dup two", body: "d2\n"))
        try vault.write("\(folder)/runbook.md", V.note(id: V.ulid(108), title: "Deploy runbook", kind: "runbook", body: "r\n"))
        try vault.write("\(folder)/p1.md", V.note(
            id: V.ulid(109), title: "Shared rule", scope: "project:alpha", entities: ["alpha"], body: "s1\n"
        ))
        try vault.write("\(folder)/p2.md", V.note(
            id: V.ulid(110), title: "Shared rule", scope: "project:beta", entities: ["beta"], body: "s2\n"
        ))
    }

    func testOverviewListsTheLatestNotesFirst() async throws {
        let vault = try V()
        let dates = ["2026-11-02", "2026-11-30T09:00:00+08:00", "2026-11-30T02:00:00Z", "not a date", "2026-11-02"]
        for (index, date) in dates.enumerated() {
            try vault.write("notes/n\(index).md", V.note(id: V.ulid(130 + index), title: "Note \(index)", body: "b\n")
                .replacingOccurrences(of: #"(?m)^updated: .*$"#, with: "updated: \(date)", options: .regularExpression))
        }
        let engine = try await ready(vault)
        let all = await engine.overview()
        // 02:00Z is an hour after 09:00+08:00; equal days go by path; no date is last.
        XCTAssertEqual(all.recent.map(\.title), ["Note 2", "Note 1", "Note 4", "Note 0", "Note 3"])
        let two = await engine.overview(recentLimit: 2)
        XCTAssertEqual(two.recent.map(\.title), ["Note 2", "Note 1"])
    }

    func testReviewLeavesColdFoldersOutOfEveryBucket() async throws {
        let vault = try V()
        try writeEveryBucket(vault, folder: "archive")
        // A live note sharing a basename with an archived one is no duplicate.
        // (Tagged, so it is not weakly linked: the queue checks the cold rule only.)
        try vault.write("notes/shared.md", V.note(id: V.ulid(120), title: "Live shared", extra: ["tags: [shared]"], body: "live\n"))
        try vault.write("archive/shared.md", V.note(id: V.ulid(121), title: "Cold shared", body: "cold\n"))
        let engine = try await ready(vault)
        for _ in 0..<MemoryLifecyclePolicy.runbookSkillProposalHits { await engine.recordHits([V.ulid(108)]) }
        await engine.updateState { $0.pendingWrites.append("archive/interrupted.md") }

        let review = await engine.review(limit: 200, includeWeaklyLinked: true, includeMissingAliases: true)
        XCTAssertTrue(review.entries.isEmpty, review.entries.map { "\($0.category) \($0.path)" }.joined(separator: "; "))
        XCTAssertTrue(review.counts.isEmpty, "\(review.counts)")
        XCTAssertEqual(review.omitted, 0)
        let overview = await engine.overview()
        XCTAssertTrue(overview.reviewCounts.isEmpty)
        for scope in ["global", "-company", "project:alpha"] {
            let scoped = await engine.review(limit: 200, scope: scope)
            XCTAssertTrue(scoped.entries.isEmpty, scope)
        }

        // Search and read keep treating cold notes as before.
        let plain = await engine.search(MemorySearchRequest(query: "Deploy runbook", coldFallback: false))
        XCTAssertFalse(plain.items.contains { $0.path.hasPrefix("archive/") })
        let cold = await engine.search(MemorySearchRequest(query: "Deploy runbook", includeCold: true))
        XCTAssertTrue(cold.items.contains { $0.path == "archive/runbook.md" })
        let read = await engine.read(handle: V.ulid(108), section: nil, maxChars: 2_000)
        XCTAssertNotNil(read)
    }

    func testSameNotesOutsideAColdFolderFillEveryNoteBucket() async throws {
        // Control: with `archive` no longer cold, the same files fill every
        // note bucket, so the empty queue above is the cold rule at work.
        let vault = try V(config: """
            {"format": 2, "restricted": ["company"], "cold": [], "timezone": "Asia/Shanghai", "generator": "00000000-0000-4000-8000-000000000001"}
            """)
        try writeEveryBucket(vault, folder: "archive")
        let engine = try await ready(vault)
        for _ in 0..<MemoryLifecyclePolicy.runbookSkillProposalHits { await engine.recordHits([V.ulid(108)]) }
        await engine.updateState { $0.pendingWrites.append("archive/interrupted.md") }
        let review = await engine.review(limit: 200, includeWeaklyLinked: true, includeMissingAliases: true)
        for category in MemoryReviewEntry.Category.allCases where category != .queryMiss {
            XCTAssertNotNil(review.counts[category.rawValue], "\(category) is not filled: \(review.counts)")
        }
    }

    // MARK: memory.save with kind hub

    func testSaveCreatesAHubThatContextAndTheDailyPassUse() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let result = await engine.save(MemorySaveRequest(
            text: "A menu-bar tool for agent memory.", title: "Memory Probe", kind: .hub, project: "Memory Probe",
            evidence: ["README.md"], source: .verified, why: "New project.", author: "claude-code"
        ))
        XCTAssertEqual(result.action, .created, result.message)
        XCTAssertEqual(result.path, "hubs/memory-probe.md")
        XCTAssertTrue(result.message.contains("Created the hub hubs/memory-probe.md"), result.message)
        let text = vault.read("hubs/memory-probe.md")
        let note = MemoryNoteParser.parse(relativePath: "hubs/memory-probe.md", text: text, folderClass: .normal)
        XCTAssertTrue(note.issues.isEmpty, note.issues.map(\.text).joined(separator: "; "))
        XCTAssertEqual(note.kind, .hub)
        XCTAssertEqual(note.status, .active)
        XCTAssertEqual(note.scopeRaw, "project:memory-probe")
        XCTAssertEqual(note.entities, ["[[memory-probe]]"])
        XCTAssertEqual(note.author, "claude-code")
        XCTAssertEqual(note.sourceRaw, "verified")
        XCTAssertTrue(note.isHub)
        let begin = MemoryMarkdown.managedBlockBegin
        XCTAssertTrue(note.body.hasPrefix("# Memory Probe\n\nA menu-bar tool for agent memory.\n\n\(begin)\n"), note.body)
        XCTAssertEqual(MemoryMarkdown.managedBlock(in: note.body), "_Notes linked to this hub, listed by Vibe Bar on 2026-11-30._\n\n_None yet._")
        XCTAssertTrue(note.body.contains("## Why\n\nNew project."))

        // memory.context finds it for a cwd named after the project.
        let context = await engine.context(cwd: "/Users/example/code/memory-probe", task: nil)
        XCTAssertEqual(context.project, "memory-probe")

        // A linked note lands in the block on the next pass.
        let linked = await engine.save(MemorySaveRequest(text: "Memory Probe ships weekly.", project: "memory-probe"))
        XCTAssertTrue(vault.read(linked.path!).contains("[[memory-probe]]"))
        let report = await engine.runMaintenance(briefEnabled: true, force: true)
        XCTAssertTrue(report.hubsUpdated.contains(result.id!), "\(report)")
        let block = MemoryMarkdown.managedBlock(in: MemoryNoteDocument(text: vault.read("hubs/memory-probe.md")).body) ?? ""
        XCTAssertTrue(block.contains("Memory Probe ships weekly."), block)
        XCTAssertTrue(vault.read("hubs/memory-probe.md").contains("A menu-bar tool for agent memory.\n"))
    }

    func testHubGoesIntoTheDomainTheScopeOrCwdNames() async throws {
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        let engine = try await ready(vault)
        let scoped = await engine.save(MemorySaveRequest(text: "Billing service.", kind: .hub, project: "billing", scope: "company"))
        XCTAssertEqual(scoped.path, "company/hubs/billing.md", scoped.message)
        let byCwd = await engine.save(MemorySaveRequest(text: "Acme portal.", kind: .hub, project: "portal", cwd: "/Users/example/work/acme"))
        XCTAssertEqual(byCwd.path, "company/hubs/portal.md", byCwd.message)
        let outside = await engine.save(MemorySaveRequest(text: "Public tool.", kind: .hub, project: "tooling", scope: "project:tooling"))
        XCTAssertEqual(outside.path, "hubs/tooling.md", outside.message)
        let context = await engine.context(cwd: "/Users/example/work/acme/portal", task: nil)
        XCTAssertEqual(context.project, "portal")
    }

    func testHubCreationRefusals() async throws {
        let vault = try V()
        try vault.write("archive/legacy.md", V.note(id: V.ulid(1), title: "Legacy", body: "old\n"))
        try vault.write("notes/2026/existing.md", V.note(id: V.ulid(2), title: "Existing", body: "e\n"))
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(3), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        let engine = try await ready(vault)
        let before = vault.markdownFiles()

        func refused(_ request: MemorySaveRequest, _ expected: String, file: StaticString = #filePath, line: UInt = #line) async {
            let result = await engine.save(request)
            XCTAssertEqual(result.action, .refused, result.message, file: file, line: line)
            XCTAssertTrue(result.message.contains(expected), result.message, file: file, line: line)
        }
        await refused(MemorySaveRequest(text: "x", kind: .hub), "A hub needs 'project'")
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "  "), "A hub needs 'project'")
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "---"), "A hub needs 'project'")
        // Any note with the basename, anywhere, including a cold folder.
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "legacy"), "archive/legacy.md")
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "existing"), "notes/2026/existing.md")
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "Acme"), "company/hubs/acme.md")
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "fresh", scope: "project:other"), "A hub's scope is project:fresh")
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "fresh", scope: "nonsense"), "'scope' must be")
        await refused(MemorySaveRequest(text: "See [[company/hubs/acme]].", kind: .hub, project: "fresh"), "segregated domain 'company'")
        await refused(MemorySaveRequest(text: "token ghp_" + String(repeating: "a", count: 36), kind: .hub, project: "fresh"), "credential")
        await refused(MemorySaveRequest(text: "x \(MemoryMarkdown.managedBlockBegin)", kind: .hub, project: "fresh"), "state-block markers")
        await refused(MemorySaveRequest(text: "x", title: "T \(MemoryMarkdown.managedBlockBegin)", kind: .hub, project: "fresh"), "state-block markers")
        await refused(MemorySaveRequest(text: "x", kind: .hub, project: "fresh \(MemoryMarkdown.managedBlockEnd)"), "state-block markers")
        XCTAssertEqual(vault.markdownFiles(), before)
        let state = await engine.currentState()
        XCTAssertTrue(state.pendingWrites.isEmpty)
    }

    func testHubWriteTargetStaysInHubFoldersAndNeverFollowsALink() async throws {
        let vault = try V()
        let config = MemoryVaultConfig(data: Data(vault.read("_system/memory.json").utf8))!
        for path in ["notes/x.md", "hubs/sub/x.md", "hubs/.x.md", ".hubs/x.md", "archive/hubs/x.md", "hubs/x.txt", "user/preferences.md", "x.md"] {
            XCTAssertThrowsError(try MemoryVaultFiles.check(path, target: .newHub, config: config), path)
        }
        XCTAssertNoThrow(try MemoryVaultFiles.check("hubs/x.md", target: .newHub, config: config))
        XCTAssertNoThrow(try MemoryVaultFiles.check("company/hubs/x.md", target: .newHub, config: config))

        // `hubs/` is a link to a folder outside the vault: refused, nothing written there.
        let outside = vault.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: vault.url("hubs"), withDestinationURL: outside)
        let engine = try await ready(vault)
        let result = await engine.save(MemorySaveRequest(text: "Lead.", kind: .hub, project: "escape"))
        XCTAssertEqual(result.action, .refused)
        XCTAssertTrue(result.message.contains("symbolic link"), result.message)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    func testHubThroughMCPNeedsTheWriteSettingAndListsHubKind() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let schema = MemoryMCPSurface.save.inputSchema["properties"]?["kind"]?["enum"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(schema.contains("hub"))
        let arguments = MCPJSON.object(["text": .string("Lead."), "kind": .string("hub"), "project": .string("gated")])
        let off = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: false)) }
        let refused = try await off.call(name: "memory.save", rawArguments: arguments, clientName: "codex")
        XCTAssertEqual(refused["isError"]?.boolValue, true)
        XCTAssertFalse(vault.exists("hubs/gated.md"))
        let on = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: true)) }
        let created = try await on.call(name: "memory.save", rawArguments: arguments, clientName: "codex")
        XCTAssertEqual(created["isError"]?.boolValue, false)
        XCTAssertTrue(vault.read("hubs/gated.md").contains("author: codex"))
        let missing = try await on.call(name: "memory.save", rawArguments: .object(["text": .string("x"), "kind": .string("hub")]), clientName: nil)
        XCTAssertEqual(missing["isError"]?.boolValue, true)
    }

    // MARK: memory.verify promotes a candidate

    func testVerifyPromotesACandidateOnlyWithEvidence() async throws {
        let vault = try V()
        let original = V.note(id: V.ulid(1), title: "Maybe", status: "candidate", extra: ["# keep this comment"], body: "Maybe true.\n")
        try vault.write("notes/maybe.md", original)
        try vault.write("notes/backed.md", V.note(id: V.ulid(2), title: "Backed", status: "candidate", extra: ["evidence: [ran it]"], body: "b\n"))
        try vault.write("notes/active.md", V.note(id: V.ulid(3), title: "Active", body: "a\n"))
        let engine = try await ready(vault)

        let bare = await engine.verify(handle: V.ulid(1), evidence: [])
        XCTAssertEqual(bare.action, .verified)
        XCTAssertTrue(bare.message.contains("still a candidate"), bare.message)
        XCTAssertTrue(bare.message.contains("needs at least one evidence item"), bare.message)
        XCTAssertEqual(status(vault, "notes/maybe.md"), "candidate")
        XCTAssertTrue(vault.read("notes/maybe.md").contains("verified: 2026-11-30"))
        let blank = await engine.verify(handle: V.ulid(1), evidence: ["  "])
        XCTAssertTrue(blank.message.contains("still a candidate"), blank.message)

        let promoted = await engine.verify(handle: V.ulid(1), evidence: ["swift test passed"])
        XCTAssertTrue(promoted.message.contains("Promoted from candidate to active."), promoted.message)
        XCTAssertEqual(status(vault, "notes/maybe.md"), "active")
        // Byte-preserving: only the named keys changed.
        let before = Set(original.components(separatedBy: "\n"))
        let after = Set(vault.read("notes/maybe.md").components(separatedBy: "\n"))
        func keys(_ lines: Set<String>) -> Set<String> { Set(lines.map { String($0.prefix { $0 != ":" }) }) }
        XCTAssertEqual(keys(before.subtracting(after)), ["status", "updated", "source"])
        XCTAssertEqual(keys(after.subtracting(before)), ["status", "updated", "source", "verified", "evidence"])
        XCTAssertTrue(vault.read("notes/maybe.md").contains("# keep this comment"))

        let already = await engine.verify(handle: V.ulid(2), evidence: [])
        XCTAssertTrue(already.message.contains("Promoted from candidate to active."), already.message)
        XCTAssertEqual(status(vault, "notes/backed.md"), "active")

        let plain = await engine.verify(handle: V.ulid(3), evidence: ["x"])
        XCTAssertFalse(plain.message.contains("Promoted"))
        XCTAssertFalse(plain.message.contains("candidate"))
    }

    func testPromotedContradictionStaysVisible() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let old = await engine.save(MemorySaveRequest(text: "The release branch is called stable."))
        let contra = try await ready(vault, judge: ScriptedJudge(relation: .contradicts))
        let conflict = await contra.save(MemorySaveRequest(text: "The release branch is called main."))
        XCTAssertEqual(conflict.action, .candidate)

        let promoted = await contra.verify(handle: conflict.id!, evidence: ["git branch -a"])
        XCTAssertTrue(promoted.message.contains("Promoted from candidate to active."), promoted.message)
        XCTAssertTrue(promoted.message.contains("contradicts \(old.id!)"), promoted.message)
        XCTAssertTrue(promoted.message.contains("memory.review"), promoted.message)
        XCTAssertEqual(promoted.related, [old.id!])
        XCTAssertEqual(status(vault, conflict.path!), "active")
        XCTAssertTrue(vault.read(conflict.path!).contains("contradicts: [\(old.id!)]"))
        let review = await contra.review()
        XCTAssertTrue(review.entries.contains { $0.category == .conflict && $0.id == conflict.id }, "\(review.entries)")

        // Once the contradicted note is retired, promotion says nothing about it.
        _ = await contra.forget(handle: old.id!, why: "wrong")
        try vault.write("notes/late.md", V.note(
            id: V.ulid(9), title: "Late", status: "candidate", extra: ["contradicts: [\(old.id!)]"], body: "l\n"
        ))
        await contra.reconcile()
        let quiet = await contra.verify(handle: V.ulid(9), evidence: ["checked"])
        XCTAssertTrue(quiet.message.contains("Promoted"), quiet.message)
        XCTAssertFalse(quiet.message.contains("contradicts"), quiet.message)
    }

    func testVerifyFinishesAnInterruptedReplacement() async throws {
        let vault = try V()
        try vault.write("notes/old.md", V.note(id: V.ulid(1), title: "Old", body: "old\n"))
        try vault.write("notes/new.md", V.note(
            id: V.ulid(2), title: "New", status: "candidate", extra: ["supersedes: [\(V.ulid(1))]"], body: "new\n"
        ))
        let engine = try await ready(vault)

        // Without evidence nothing about the pair changes.
        let bare = await engine.verify(handle: V.ulid(2), evidence: [])
        XCTAssertEqual(bare.action, .verified)
        XCTAssertTrue(bare.message.contains("still a candidate"), bare.message)
        XCTAssertTrue(bare.message.contains("needs at least one evidence item"), bare.message)
        XCTAssertFalse(bare.message.contains("memory.supersede"), bare.message)
        XCTAssertEqual(status(vault, "notes/new.md"), "candidate")
        XCTAssertEqual(status(vault, "notes/old.md"), "active")

        let result = await engine.verify(handle: V.ulid(2), evidence: ["checked"])
        XCTAssertEqual(result.action, .verified, result.message)
        XCTAssertTrue(result.message.contains("Finished the replacement: marked \(V.ulid(1)) superseded by \(V.ulid(2))"), result.message)
        XCTAssertTrue(result.message.contains("promoted \(V.ulid(2)) from candidate to active"), result.message)
        XCTAssertEqual(result.related, [V.ulid(1)])
        XCTAssertEqual(status(vault, "notes/new.md"), "active")
        XCTAssertEqual(status(vault, "notes/old.md"), "superseded")
        XCTAssertTrue(vault.read("notes/old.md").contains("superseded_by: [\(V.ulid(2))]"))
        XCTAssertEqual(vault.markdownFiles(), ["notes/new.md", "notes/old.md"], "no second replacement")
        let search = await engine.search(MemorySearchRequest(query: "old"))
        XCTAssertFalse(search.items.contains { $0.id == V.ulid(1) })
    }

    func testVerifyThatCannotMarkTheOldNoteSaysWhatIsOnDisk() async throws {
        let vault = try V()
        // The old note's folder refuses new files, so marking it fails
        // after every check that can run first has passed.
        try vault.write("notes/locked/old.md", V.note(id: V.ulid(1), title: "Old", body: "old\n"))
        try vault.write("notes/new.md", V.note(
            id: V.ulid(2), title: "New", status: "candidate", extra: ["supersedes: [\(V.ulid(1))]"], body: "new\n"
        ))
        let engine = try await ready(vault)
        let locked = vault.url("notes/locked").path
        XCTAssertEqual(chmod(locked, 0o555), 0)
        defer { chmod(locked, 0o755) }
        let result = await engine.verify(handle: V.ulid(2), evidence: ["checked"])
        XCTAssertEqual(result.action, .incomplete, result.message)
        XCTAssertTrue(result.message.contains("could not mark \(V.ulid(1)) superseded"), result.message)
        XCTAssertTrue(result.message.contains("\(V.ulid(1)) is unchanged and still current"), result.message)
        XCTAssertTrue(result.message.contains("call memory.verify on \(V.ulid(2))"), result.message)
        XCTAssertFalse(result.message.contains("memory.supersede"), result.message)
        XCTAssertEqual(status(vault, "notes/new.md"), "candidate")
        XCTAssertTrue(vault.read("notes/new.md").contains("verified: 2026-11-30"))
        XCTAssertEqual(status(vault, "notes/locked/old.md"), "active")
        XCTAssertEqual(vault.markdownFiles(), ["notes/locked/old.md", "notes/new.md"])
        let review = await engine.review()
        XCTAssertTrue(review.entries.contains { $0.category == .candidate && $0.id == V.ulid(2) })

        // Once the folder is writable again, verify finishes the pair.
        XCTAssertEqual(chmod(locked, 0o755), 0)
        let retry = await engine.verify(handle: V.ulid(2), evidence: [])
        XCTAssertTrue(retry.message.contains("Finished the replacement"), retry.message)
        XCTAssertEqual(status(vault, "notes/locked/old.md"), "superseded")
        XCTAssertEqual(status(vault, "notes/new.md"), "active")
    }

    func testVerifyNeverMarksAColdNoteSuperseded() async throws {
        let vault = try V()
        try vault.write("archive/old.md", V.note(id: V.ulid(1), title: "Old", body: "old\n"))
        try vault.write("notes/new.md", V.note(
            id: V.ulid(2), title: "New", status: "candidate", extra: ["supersedes: [\(V.ulid(1))]"], body: "new\n"
        ))
        let engine = try await ready(vault)
        let before = vault.read("archive/old.md")
        let result = await engine.verify(handle: V.ulid(2), evidence: ["checked"])
        XCTAssertEqual(result.action, .verified)
        XCTAssertTrue(result.message.contains("cannot be marked superseded"), result.message)
        XCTAssertFalse(result.message.contains("memory.supersede"), result.message)
        XCTAssertEqual(status(vault, "notes/new.md"), "candidate")
        XCTAssertEqual(vault.read("archive/old.md"), before)
    }

    // MARK: Review fixes

    func testSaveScansProjectForCredentials() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let secret = "ghp_" + String(repeating: "a", count: 36)
        for kind: MemoryNoteKind in [.hub, .fact] {
            let result = await engine.save(MemorySaveRequest(text: "Lead.", kind: kind, project: secret))
            XCTAssertEqual(result.action, .refused, "\(kind)")
            XCTAssertTrue(result.message.contains("credential"), result.message)
            XCTAssertFalse(result.message.contains(secret))
        }
        XCTAssertTrue(vault.markdownFiles().isEmpty)
    }

    func testHubRefusesABasenameOnlyOnDisk() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        // Written after the last scan, so the index has not seen it.
        try vault.write("notes/2026/Acme.md", "Written by Sync.\n")
        try vault.write("_system/brief-notes.md", "system\n")
        try vault.write(".obsidian/plugins/tools.md", "hidden\n")
        let result = await engine.save(MemorySaveRequest(text: "Lead.", kind: .hub, project: "acme"))
        XCTAssertEqual(result.action, .refused, result.message)
        XCTAssertTrue(result.message.contains("notes/2026/Acme.md"), result.message)
        XCTAssertFalse(vault.exists("hubs/acme.md"))
        let system = await engine.save(MemorySaveRequest(text: "Lead.", kind: .hub, project: "brief-notes"))
        XCTAssertEqual(system.action, .refused, system.message)
        // A dot-folder is never looked at.
        let hidden = await engine.save(MemorySaveRequest(text: "Lead.", kind: .hub, project: "tools"))
        XCTAssertEqual(hidden.action, .created, hidden.message)
    }

    func testHubProjectWithADomainLinkIsRefused() async throws {
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        let engine = try await ready(vault)
        let result = await engine.save(MemorySaveRequest(text: "Lead.", kind: .hub, project: "Public [[company/hubs/acme]]"))
        XCTAssertEqual(result.action, .refused, result.message)
        XCTAssertTrue(result.message.contains("segregated domain 'company'"), result.message)
        XCTAssertFalse(vault.exists("hubs/public-company-hubs-acme.md"))
        // A normal save only ever uses the project's kebab slug, which holds no link.
        let fact = await engine.save(MemorySaveRequest(text: "Public tooling fact.", project: "Public [[company/hubs/acme]]"))
        XCTAssertEqual(fact.action, .created, fact.message)
        XCTAssertFalse(vault.read(fact.path!).contains("company/hubs/acme"))
    }

    func testVerifyPromotesWhenTheSupersededPredecessorNamesThisCandidate() async throws {
        let vault = try V()
        try vault.write("notes/old.md", V.note(
            id: V.ulid(1), title: "Old", status: "superseded", extra: ["superseded_by: [\(V.ulid(2))]"], body: "old\n"
        ))
        try vault.write("notes/new.md", V.note(
            id: V.ulid(2), title: "New", status: "candidate", extra: ["supersedes: [\(V.ulid(1))]"], body: "new\n"
        ))
        let engine = try await ready(vault)
        let result = await engine.verify(handle: V.ulid(2), evidence: ["checked"])
        XCTAssertTrue(result.message.contains("Promoted from candidate to active."), result.message)
        XCTAssertEqual(status(vault, "notes/new.md"), "active")
    }

    func testVerifyKeepsACandidateWhosePredecessorHasAnotherReplacement() async throws {
        let vault = try V()
        // B → A was interrupted; a later supersede of A wrote C.
        try vault.write("notes/a.md", V.note(
            id: V.ulid(1), title: "A", status: "superseded", extra: ["superseded_by: [\(V.ulid(3))]"], body: "a\n"
        ))
        try vault.write("notes/b.md", V.note(
            id: V.ulid(2), title: "B", status: "candidate", extra: ["supersedes: [\(V.ulid(1))]"], body: "b\n"
        ))
        try vault.write("notes/c.md", V.note(
            id: V.ulid(3), title: "C", extra: ["supersedes: [\(V.ulid(1))]"], body: "c\n"
        ))
        let engine = try await ready(vault)
        let before = vault.markdownFiles()
        let result = await engine.verify(handle: V.ulid(2), evidence: ["checked"])
        XCTAssertEqual(result.action, .verified)
        XCTAssertTrue(result.message.contains("still a candidate"), result.message)
        XCTAssertTrue(result.message.contains("already superseded by \(V.ulid(3)) (\"C\")"), result.message)
        XCTAssertTrue(result.message.contains("memory.forget this candidate"), result.message)
        XCTAssertFalse(result.message.contains("Promoted"), result.message)
        XCTAssertEqual(result.related, [V.ulid(1), V.ulid(3)])
        XCTAssertEqual(status(vault, "notes/b.md"), "candidate")
        XCTAssertEqual(status(vault, "notes/c.md"), "active")
        XCTAssertEqual(vault.read("notes/a.md").contains("superseded_by: [\(V.ulid(3))]"), true)
        XCTAssertEqual(vault.markdownFiles(), before)
    }
}
