import XCTest
@testable import VibeBarCore

/// The tools a daily maintenance agent ("gardener") uses to finish routine
/// tidying on its own: settling volatility, keeping a forget's reason,
/// merging several notes into one, re-homing a note, replacing a hub's lead,
/// the cwd project's rank in `memory.context`, and the review queue's
/// next-step lines. Every vault here is a temporary directory.
final class MemoryGardenerToolsTests: XCTestCase {
    private typealias V = MemoryTestVault
    private typealias T = MCPTestSupport

    private func ready(_ vault: MemoryTestVault) async throws -> MemoryEngine {
        let engine = try vault.engine()
        await engine.reconcile()
        return engine
    }

    private func readOnly<R>(_ vault: MemoryTestVault, _ folder: String, _ body: () async throws -> R) async rethrows -> R {
        let path = vault.url(folder).path
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        return try await body()
    }

    /// A volatile note last verified on 2026-09-01: stale on 2026-11-30.
    private func staleNote(id: String, title: String, body: String) -> String {
        V.note(id: id, title: title, extra: ["verified: 2026-09-01"], body: body)
            .replacingOccurrences(of: "volatility: stable", with: "volatility: volatile")
    }

    private func lines(_ text: String) -> Set<String> { Set(text.components(separatedBy: "\n")) }

    // MARK: 1. memory.verify settles volatility

    func testVerifyLowersVolatilityOnlyWithEvidenceAndLeavesTheStaleQueue() async throws {
        let vault = try V()
        let original = staleNote(id: V.ulid(1), title: "Release 1.9 shipped", body: "Release 1.9 shipped on 2026-08-20.\n")
        try vault.write("notes/2026/release.md", original)
        let engine = try await ready(vault)
        let before = await engine.review()
        XCTAssertTrue(before.entries.contains { $0.category == .stale && $0.id == V.ulid(1) })

        let silenced = await engine.verify(handle: V.ulid(1), evidence: [], volatility: .stable)
        XCTAssertEqual(silenced.action, .refused)
        XCTAssertTrue(silenced.message.contains("needs 'evidence'"), silenced.message)
        XCTAssertEqual(vault.read("notes/2026/release.md"), original, "a refused call changes nothing")

        let settled = await engine.verify(handle: V.ulid(1), evidence: ["release notes of 1.9"], volatility: .stable)
        XCTAssertEqual(settled.action, .verified, settled.message)
        XCTAssertTrue(settled.message.contains("Volatility changed from volatile to stable"), settled.message)
        let after = vault.read("notes/2026/release.md")
        XCTAssertEqual(lines(original).subtracting(lines(after)), [
            "volatility: volatile", "verified: 2026-09-01", "source: user-stated", "updated: 2026-11-01T09:00:00+08:00"
        ])
        XCTAssertTrue(after.contains("volatility: stable"))
        XCTAssertTrue(after.hasSuffix("Release 1.9 shipped on 2026-08-20.\n"), "the body is byte-preserved")
        let review = await engine.review()
        XCTAssertFalse(review.entries.contains { $0.category == .stale && $0.id == V.ulid(1) })

        // Raising needs no evidence; the same value is reported, not rewritten.
        let raised = await engine.verify(handle: V.ulid(1), evidence: [], volatility: .volatile)
        XCTAssertEqual(raised.action, .verified, raised.message)
        XCTAssertTrue(vault.read("notes/2026/release.md").contains("volatility: volatile"))
        let same = await engine.verify(handle: V.ulid(1), evidence: [], volatility: .volatile)
        XCTAssertTrue(same.message.contains("Volatility stays volatile"), same.message)
    }

    // MARK: 2. memory.forget keeps the reason

    func testForgetKeepsReasonAndMergedIntoAndReadShowsThem() async throws {
        let vault = try V()
        let original = V.note(id: V.ulid(1), title: "Old copy", body: "The build uses swift build.\n")
        try vault.write("notes/2026/old.md", original)
        try vault.write("notes/2026/current.md", V.note(id: V.ulid(2), title: "Build", body: "The build uses swift build; tests use swift test.\n"))
        try vault.write("notes/2026/gone.md", V.note(id: V.ulid(3), title: "Gone", status: "archived", body: "Gone.\n"))
        try vault.write("company/notes/2026/acme.md", V.note(id: V.ulid(4), title: "Acme", scope: "company", body: "Acme.\n"))
        let engine = try await ready(vault)

        for (target, expected) in [("01JD0000000000000000000999", "no note"), (V.ulid(1), "names the note being forgotten"),
                                   (V.ulid(4), "another domain"), (V.ulid(3), "archived")] {
            let refused = await engine.forget(handle: V.ulid(1), why: "duplicate", mergedInto: target)
            XCTAssertEqual(refused.action, .refused, target)
            XCTAssertTrue(refused.message.contains(expected), refused.message)
            XCTAssertEqual(vault.read("notes/2026/old.md"), original)
        }

        let forgot = await engine.forget(handle: V.ulid(1), why: "duplicate of the build note", mergedInto: V.ulid(2))
        XCTAssertEqual(forgot.action, .archived, forgot.message)
        XCTAssertEqual(forgot.related, [V.ulid(2)])
        let after = vault.read("notes/2026/old.md")
        XCTAssertEqual(lines(original).subtracting(lines(after)), ["status: active"])
        XCTAssertEqual(lines(after).subtracting(lines(original)), [
            "status: archived", "archived_reason: duplicate of the build note", "merged_into: \(V.ulid(2))"
        ])
        let maybeRead = await engine.read(handle: V.ulid(1), section: nil)
        let read = try XCTUnwrap(maybeRead)
        XCTAssertEqual(read.archivedReason, "duplicate of the build note")
        XCTAssertEqual(read.mergedInto, V.ulid(2))
        XCTAssertTrue(MemoryFormatting.text(read).contains("archived because: duplicate of the build note"))
        XCTAssertTrue(MemoryFormatting.text(read).contains("merged into \(V.ulid(2))"))

        let again = await engine.forget(handle: V.ulid(1), why: "still a duplicate")
        XCTAssertTrue(again.message.hasPrefix("Already archived."), again.message)
        XCTAssertTrue(vault.read("notes/2026/old.md").contains("archived_reason: still a duplicate"))
        XCTAssertEqual(vault.markdownFiles().count, 4, "nothing deleted or moved")
    }

    // MARK: 3. memory.supersede with several notes

    func testSupersedeMergesSeveralNotesIntoOne() async throws {
        let vault = try V()
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(9), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", body: "# Vibe Bar\n"))
        for n in 1...3 {
            try vault.write("notes/2026/part-\(n).md", V.note(
                id: V.ulid(n), title: "Release fact \(n)", scope: "project:vibe-bar", entities: ["vibe-bar"],
                body: "Release detail number \(n).\n"
            ))
        }
        let engine = try await ready(vault)
        let merged = await engine.supersede(
            handles: [V.ulid(1), V.ulid(2), V.ulid(3), V.ulid(2)], text: "Releases use main with channel tags.",
            evidence: ["AGENTS.md § 12"], why: "merged three fragments", author: "gardener"
        )
        XCTAssertEqual(merged.action, .superseded, merged.message)
        XCTAssertEqual(merged.related, [V.ulid(1), V.ulid(2), V.ulid(3)], "a handle named twice counts once")
        XCTAssertTrue(merged.message.contains("one replacement for 3 notes"), merged.message)
        let newText = vault.read(try XCTUnwrap(merged.path))
        XCTAssertTrue(newText.contains("supersedes: [\(V.ulid(1)), \(V.ulid(2)), \(V.ulid(3))]"), newText)
        XCTAssertTrue(newText.contains("status: active"))
        XCTAssertTrue(newText.contains("scope: project:vibe-bar"))
        XCTAssertTrue(newText.contains("[[vibe-bar]]"))
        for n in 1...3 {
            let old = vault.read("notes/2026/part-\(n).md")
            XCTAssertTrue(old.contains("status: superseded"), old)
            XCTAssertTrue(old.contains("superseded_by: [\(merged.id!)]"), old)
        }
        let records = await engine.records()
        XCTAssertEqual(records.filter { $0.statusValue == .active && !$0.isHub }.map(\.handle), [merged.id!])

        // The single-handle form still works and refuses an already replaced note.
        let again = await engine.supersede(handles: [V.ulid(1)], text: "x", evidence: [], why: "x", author: "t")
        XCTAssertEqual(again.action, .refused)
        XCTAssertTrue(again.message.contains("already superseded"), again.message)
    }

    func testSupersedeOfSeveralNotesRefusesBeforeWritingAnything() async throws {
        let vault = try V()
        try vault.write("notes/2026/a.md", V.note(id: V.ulid(1), title: "A", body: "Alpha.\n"))
        try vault.write("company/notes/2026/b.md", V.note(id: V.ulid(2), title: "B", scope: "company", body: "Beta.\n"))
        try vault.write("archive/c.md", V.note(id: V.ulid(3), title: "C", body: "Gamma.\n"))
        try vault.write("notes/2026/d.md", V.note(id: V.ulid(4), title: "D", status: "superseded", extra: ["superseded_by: [\(V.ulid(1))]"], body: "Delta.\n"))
        let engine = try await ready(vault)
        let before = vault.markdownFiles().map { ($0, vault.read($0)) }
        for (handles, expected) in [([V.ulid(1), V.ulid(2)], "domain boundary"), ([V.ulid(1), V.ulid(3)], "cold folder"),
                                    ([V.ulid(1), V.ulid(4)], "already superseded"), ([V.ulid(1), "missing-note"], "No note")] {
            let result = await engine.supersede(handles: handles, text: "Merged.", evidence: [], why: "x", author: "t")
            XCTAssertEqual(result.action, .refused, expected)
            XCTAssertTrue(result.message.contains(expected), result.message)
        }
        XCTAssertEqual(vault.markdownFiles().map { ($0, vault.read($0)) }.map(\.1), before.map(\.1))
        XCTAssertEqual(vault.markdownFiles(), before.map(\.0))
    }

    func testPartialMergeSaysWhatIsOnDiskAndVerifyFinishesIt() async throws {
        let vault = try V()
        try vault.write("notes/open/one.md", V.note(id: V.ulid(1), title: "Port one", body: "The relay listens on 8443.\n"))
        try vault.write("notes/legacy/two.md", V.note(id: V.ulid(2), title: "Port two", body: "The relay listens on port 8443.\n"))
        try vault.write("notes/legacy/three.md", V.note(id: V.ulid(3), title: "Port three", body: "Relay port is 8443.\n"))
        let engine = try await ready(vault)
        let result = await readOnly(vault, "notes/legacy") {
            await engine.supersede(handles: [V.ulid(1), V.ulid(2), V.ulid(3)], text: "The relay listens on 8443.",
                                   evidence: [], why: "merge", author: "t")
        }
        XCTAssertEqual(result.action, .incomplete, result.message)
        XCTAssertTrue(result.message.contains("\(V.ulid(1)) is already marked superseded"), result.message)
        XCTAssertTrue(result.message.contains("\(V.ulid(2)) and \(V.ulid(3)) are unchanged and still current"), result.message)
        XCTAssertTrue(result.message.contains("memory.verify on \(result.id!)"), result.message)
        XCTAssertTrue(vault.read("notes/open/one.md").contains("status: superseded"))
        XCTAssertTrue(vault.read("notes/legacy/two.md").contains("status: active"))
        XCTAssertTrue(vault.read(result.path!).contains("status: candidate"))

        let finished = await engine.verify(handle: result.id!, evidence: ["checked the relay config"])
        XCTAssertEqual(finished.action, .verified, finished.message)
        XCTAssertTrue(finished.message.contains("Finished the replacement"), finished.message)
        for path in ["notes/open/one.md", "notes/legacy/two.md", "notes/legacy/three.md"] {
            XCTAssertTrue(vault.read(path).contains("status: superseded"), path)
        }
        XCTAssertTrue(vault.read(result.path!).contains("status: active"))
        XCTAssertEqual(vault.markdownFiles().count, 4)
    }

    // MARK: 4. memory.rehome

    func testRehomeMovesScopeAndHubLinkOnly() async throws {
        let vault = try V()
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", body: "# Vibe Bar\n\n<!-- vibebar:begin state -->\n<!-- vibebar:end -->\n"))
        try vault.write("hubs/vibe-bar-memory.md", V.note(id: V.ulid(2), title: "Memory", kind: "hub", scope: "project:vibe-bar-memory", body: "# Memory\n\n<!-- vibebar:begin state -->\n<!-- vibebar:end -->\n"))
        try vault.write("hubs/old-hub.md", V.note(id: V.ulid(3), title: "Old", kind: "hub", status: "archived", scope: "project:old-hub", body: "# Old\n"))
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(4), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        try vault.write("archive/cold.md", V.note(id: V.ulid(5), title: "Cold", scope: "project:vibe-bar", body: "Cold.\n"))
        let original = V.note(id: V.ulid(6), title: "Index budget", scope: "project:vibe-bar", entities: ["vibe-bar", "sqlite"],
                              body: "The memory index pages 50 hits; see [[vibe-bar]].\n")
        try vault.write("notes/2026/budget.md", original)
        let engine = try await ready(vault)

        for (handle, project, expected) in [(V.ulid(6), "nowhere", "No hub named nowhere"), (V.ulid(6), "old-hub", "archived"),
                                            (V.ulid(6), "acme", "domain boundary"), (V.ulid(2), "vibe-bar", "is a hub"),
                                            (V.ulid(5), "vibe-bar-memory", "")] {
            let refused = await engine.rehome(handle: handle, project: project)
            XCTAssertEqual(refused.action, .refused, project)
            XCTAssertTrue(expected.isEmpty || refused.message.contains(expected), refused.message)
        }
        XCTAssertEqual(vault.read("notes/2026/budget.md"), original)
        XCTAssertTrue(vault.read("archive/cold.md").contains("scope: project:vibe-bar"))

        let moved = await engine.rehome(handle: V.ulid(6), project: "vibe-bar-memory")
        XCTAssertEqual(moved.action, .rehomed, moved.message)
        XCTAssertTrue(moved.message.contains("project:vibe-bar to project:vibe-bar-memory"), moved.message)
        let after = vault.read("notes/2026/budget.md")
        XCTAssertEqual(lines(original).subtracting(lines(after)), [
            "scope: project:vibe-bar", "entities: [\"[[vibe-bar]]\", \"[[sqlite]]\"]", "updated: 2026-11-01T09:00:00+08:00"
        ])
        XCTAssertTrue(after.contains("scope: project:vibe-bar-memory"), after)
        XCTAssertTrue(after.contains("entities: [\"[[sqlite]]\", \"[[vibe-bar-memory]]\"]"), after)
        XCTAssertTrue(after.hasSuffix("The memory index pages 50 hits; see [[vibe-bar]].\n"), "the body is untouched")
        XCTAssertTrue(vault.exists("notes/2026/budget.md"), "the file stays where it is")

        let again = await engine.rehome(handle: V.ulid(6), project: "vibe-bar-memory")
        XCTAssertEqual(again.action, .rehomed)
        XCTAssertTrue(again.message.contains("Nothing changed"), again.message)

        // The daily pass now lists it on the new hub only.
        _ = await engine.runMaintenance(briefEnabled: true, force: true)
        XCTAssertTrue(vault.read("hubs/vibe-bar-memory.md").contains("Index budget"))
        XCTAssertFalse(vault.read("hubs/vibe-bar.md").contains("Index budget"))
    }

    // MARK: 5. A hub's lead paragraph

    func testReplaceLeadKeepsThePreviousLeadUnderHistory() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let created = await engine.save(MemorySaveRequest(text: "Vibe Bar 1.9 is current; memory is not yet integrated.", kind: .hub, project: "vibe-bar"))
        XCTAssertEqual(created.action, .created, created.message)
        let path = try XCTUnwrap(created.path)
        let before = vault.read(path)

        let exists = await engine.save(MemorySaveRequest(text: "x", kind: .hub, project: "vibe-bar"))
        XCTAssertTrue(exists.message.contains("replaceLead: true"), exists.message)

        let replaced = await engine.save(MemorySaveRequest(
            text: "Vibe Bar 1.10 is current and serves the memory engine.", kind: .hub,
            project: "vibe-bar", why: "release 1.10", author: "gardener", replaceLead: true
        ))
        XCTAssertEqual(replaced.action, .updated, replaced.message)
        XCTAssertTrue(replaced.message.contains("## History"), replaced.message)
        let after = vault.read(path)
        let beforeDoc = MemoryNoteDocument(text: before)
        let afterDoc = MemoryNoteDocument(text: after)
        XCTAssertEqual(Set(beforeDoc.keys), Set(afterDoc.keys))
        for key in beforeDoc.keys where key != "updated" {
            XCTAssertEqual(beforeDoc.value(key), afterDoc.value(key), key)
        }
        XCTAssertTrue(after.contains("# vibe-bar\n\nVibe Bar 1.10 is current and serves the memory engine.\n\n<!-- vibebar:begin state -->"), after)
        XCTAssertEqual(MemoryMarkdown.managedBlock(in: afterDoc.body), MemoryMarkdown.managedBlock(in: beforeDoc.body))
        XCTAssertTrue(after.contains("## History\n\n### Lead until 2026-11-30\n\nVibe Bar 1.9 is current; memory is not yet integrated.\n\n"
            + "_Replaced by gardener on 2026-11-30: release 1.10_\n"), after)
        XCTAssertTrue(beforeDoc.body.hasPrefix("# vibe-bar\n"))

        let second = await engine.save(MemorySaveRequest(text: "Vibe Bar 1.11 is current.", kind: .hub, project: "vibe-bar", replaceLead: true))
        XCTAssertEqual(second.action, .updated, second.message)
        let third = vault.read(path)
        XCTAssertEqual(third.components(separatedBy: "## History").count, 2, "one History section, entries appended")
        XCTAssertTrue(third.contains("Vibe Bar 1.9 is current"))
        XCTAssertTrue(third.hasSuffix("### Lead until 2026-11-30\n\nVibe Bar 1.10 is current and serves the memory engine.\n\n_Replaced by unknown on 2026-11-30._\n"), third)

        let same = await engine.save(MemorySaveRequest(text: "Vibe Bar 1.11 is current.", kind: .hub, project: "vibe-bar", replaceLead: true))
        XCTAssertEqual(same.action, .alreadyKnown, same.message)
        XCTAssertEqual(vault.read(path), third)
        XCTAssertEqual(vault.markdownFiles(), [path])
    }

    func testReplaceLeadRefusals() async throws {
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        try vault.write("hubs/sectioned.md", V.note(id: V.ulid(2), title: "Sectioned", kind: "hub", scope: "project:sectioned",
            body: "# Sectioned\n\nLead.\n\n## Notes\n\nMine.\n\n<!-- vibebar:begin state -->\nx\n<!-- vibebar:end -->\n"))
        try vault.write("projects/hubs/deep.md", V.note(id: V.ulid(3), title: "Deep", kind: "hub", scope: "project:deep",
            body: "# Deep\n\nLead.\n\n<!-- vibebar:begin state -->\nx\n<!-- vibebar:end -->\n"))
        let engine = try await ready(vault)
        _ = await engine.save(MemorySaveRequest(text: "Lead.", kind: .hub, project: "tidy"))
        let snapshot = vault.markdownFiles().map { vault.read($0) }

        let cases: [(MemorySaveRequest, String)] = [
            (MemorySaveRequest(text: "x", kind: .hub, project: "absent", replaceLead: true), "No hub named absent"),
            (MemorySaveRequest(text: "x", kind: .fact, project: "tidy", replaceLead: true), "applies only to kind 'hub'"),
            (MemorySaveRequest(text: "x <!-- vibebar:end -->", kind: .hub, project: "tidy", replaceLead: true), "markers"),
            (MemorySaveRequest(text: "x\n\n## Section", kind: .hub, project: "tidy", replaceLead: true), "no headings"),
            (MemorySaveRequest(text: "token ghp_" + String(repeating: "a", count: 36), kind: .hub, project: "tidy", replaceLead: true), "credential"),
            (MemorySaveRequest(text: "See [[company/hubs/acme]].", kind: .hub, project: "tidy", replaceLead: true), "segregated domain"),
            (MemorySaveRequest(text: "x", kind: .hub, project: "sectioned", replaceLead: true), "its own headings"),
            (MemorySaveRequest(text: "x", kind: .hub, project: "deep", replaceLead: true), "hub lead is rewritten only")
        ]
        for (request, expected) in cases {
            let result = await engine.save(request)
            XCTAssertEqual(result.action, .refused, expected)
            XCTAssertTrue(result.message.contains(expected), result.message)
        }
        XCTAssertEqual(vault.markdownFiles().map { vault.read($0) }, snapshot, "nothing was written")

        let config = MemoryVaultConfig()
        XCTAssertNoThrow(try MemoryVaultFiles.check("hubs/x.md", target: .hubLead, config: config))
        XCTAssertNoThrow(try MemoryVaultFiles.check("company/hubs/x.md", target: .hubLead, config: config))
        for path in ["user/preferences.md", "notes/2026/x.md", "archive/hubs/x.md", "hubs/a/x.md", "_system/x.md"] {
            XCTAssertThrowsError(try MemoryVaultFiles.check(path, target: .hubLead, config: config), path)
        }
    }

    // MARK: 6. memory.context ranks the cwd's project first

    func testContextRanksTheCwdProjectAboveALexicalHitInAnotherProjectsTitle() async throws {
        let vault = try V()
        let block = (1...40).map { "- Vibe Bar note number \($0) · fact · id 01JD00000000000000000\(1000 + $0)" }.joined(separator: "\n")
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar",
            body: "# Vibe Bar\n\nThe menu-bar app.\n\n<!-- vibebar:begin state -->\n\(block)\n<!-- vibebar:end -->\n"))
        try vault.write("hubs/debug-agent.md", V.note(id: V.ulid(2), title: "Debug Agent", kind: "hub", scope: "project:debug-agent",
            body: "# Debug Agent\n\nAn agent that inspects other agents.\n"))
        // "bug" in the title: a note matched only in its body must cover more
        // than half of what the task names (`bodyOnlyMinimumConceptShare`).
        try vault.write("notes/2026/quota.md", V.note(id: V.ulid(3), title: "Quota refresh bug", scope: "project:vibe-bar", entities: ["vibe-bar"],
            body: "The quota card refresh had a bug: a stale cookie was reused.\n"))
        let engine = try await ready(vault)

        let result = await engine.context(cwd: "/Users/example/Coding/Gits/vibe-bar", task: "修复 菜单栏 bug")
        XCTAssertEqual(result.project, "vibe-bar")
        let project = try XCTUnwrap(result.sections.first { $0.title == "Project" }, "the project's hub is never dropped")
        XCTAssertEqual(project.items.map(\.id), [V.ulid(1)])
        XCTAssertTrue(project.items[0].text.hasSuffix(MemoryEngine.contextPointer), project.items[0].text)
        let relevant = try XCTUnwrap(result.sections.first { $0.title == "Relevant to the task" })
        let ids = relevant.items.map(\.id)
        let own = try XCTUnwrap(ids.firstIndex(of: V.ulid(3)), "\(ids)")
        if let other = ids.firstIndex(of: V.ulid(2)) {
            XCTAssertLessThan(own, other, "the cwd's project outranks another project's title hit")
        }
        let text = MemoryFormatting.text(result)
        let projectAt = try XCTUnwrap(text.range(of: "## Project")).lowerBound
        if let debugAt = text.range(of: "Debug Agent")?.lowerBound {
            XCTAssertLessThan(projectAt, debugAt)
        }
    }

    // MARK: 7. memory.review says what to do next

    func testReviewClosesWithOneNextLinePerCategoryShown() async throws {
        let vault = try V()
        try vault.write("notes/2026/stale.md", staleNote(id: V.ulid(1), title: "Stale", body: "Stale.\n"))
        try vault.write("notes/2026/candidate.md", V.note(id: V.ulid(2), title: "Maybe", status: "candidate", body: "Maybe.\n"))
        let engine = try await ready(vault)
        let review = await engine.review()
        XCTAssertEqual(Set(review.next.keys), ["stale", "candidate"])
        let text = MemoryFormatting.text(review)
        let next = try XCTUnwrap(text.components(separatedBy: "Next:\n").last)
        XCTAssertEqual(next.components(separatedBy: "\n").count, 2, text)
        XCTAssertTrue(text.contains("stale: re-check, then memory.verify with evidence; pass volatility 'stable'"), text)
        XCTAssertTrue(MemoryReviewEntry.Category.oversized.nextAction.contains("maintenance script"))
        for category in MemoryReviewEntry.Category.allCases {
            XCTAssertLessThanOrEqual(category.nextAction.count, 130, category.rawValue)
        }
        let empty = MemoryFormatting.text(MemoryReviewResult(entries: [], counts: [:], omitted: 0))
        XCTAssertEqual(empty, "The review queue is empty.")
    }

    // MARK: MCP surface

    func testNewArgumentsAndToolWorkUnderBothSpellings() async throws {
        let vault = try V()
        try vault.write("hubs/alpha.md", V.note(id: V.ulid(1), title: "Alpha", kind: "hub", scope: "project:alpha", body: "# Alpha\n"))
        try vault.write("hubs/beta.md", V.note(id: V.ulid(2), title: "Beta", kind: "hub", scope: "project:beta", body: "# Beta\n"))
        try vault.write("notes/2026/a.md", V.note(id: V.ulid(3), title: "Note A", scope: "project:alpha", entities: ["alpha"], body: "A.\n"))
        try vault.write("notes/2026/b.md", V.note(id: V.ulid(4), title: "Note B", body: "B.\n"))
        try vault.write("notes/2026/c.md", V.note(id: V.ulid(5), title: "Note C", body: "C.\n"))
        try vault.write("notes/2026/s.md", staleNote(id: V.ulid(6), title: "Stale", body: "S.\n"))
        let engine = try await ready(vault)
        let server = MCPServer(dataSource: FakeMCPDataSource(), now: { FakeMCPDataSource.epoch })
        server.memory = MemoryMCPSurface { .ready(engine, MemoryMCPPolicy(allowWriteTools: true)) }
        func text(_ response: MCPJSON) -> String { response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "" }

        let list = try T.decode(await server.handle(line: T.line(id: 1, method: "tools/list")))
        XCTAssertTrue(list["result"]?["tools"]?.arrayValue?.contains { $0["name"]?.stringValue == "memory.rehome" } ?? false)
        XCTAssertEqual(MCPToolNaming.canonicalName(for: "memory_rehome"), "memory.rehome")

        let rehomed = try T.decode(await server.handle(line: T.call(id: 2, tool: "memory_rehome", arguments: .object([
            "id": .string(V.ulid(3)), "project": .string("beta")
        ]))))
        XCTAssertFalse(T.isError(rehomed), text(rehomed))
        XCTAssertTrue(text(rehomed).hasPrefix("rehomed:"), text(rehomed))
        XCTAssertTrue(vault.read("notes/2026/a.md").contains("scope: project:beta"))

        let merged = try T.decode(await server.handle(line: T.call(id: 3, tool: "memory.supersede", arguments: .object([
            "ids": .array([.string(V.ulid(4)), .string(V.ulid(5))]), "text": .string("B and C, merged."), "why": .string("dupes")
        ]))))
        XCTAssertFalse(T.isError(merged), text(merged))
        XCTAssertTrue(vault.read("notes/2026/c.md").contains("status: superseded"))
        let neither = try T.decode(await server.handle(line: T.call(id: 4, tool: "memory_supersede", arguments: .object([
            "text": .string("x"), "why": .string("x")
        ]))))
        XCTAssertNotNil(neither["error"], "neither id nor ids is an argument error")

        let settled = try T.decode(await server.handle(line: T.call(id: 5, tool: "memory_verify", arguments: .object([
            "id": .string(V.ulid(6)), "volatility": .string("stable"), "evidence": .array([.string("dated record")])
        ]))))
        XCTAssertTrue(text(settled).contains("Volatility changed from volatile to stable"), text(settled))
        let badEnum = try T.decode(await server.handle(line: T.call(id: 6, tool: "memory.verify", arguments: .object([
            "id": .string(V.ulid(6)), "volatility": .string("forever")
        ]))))
        XCTAssertNotNil(badEnum["error"])

        let forgot = try T.decode(await server.handle(line: T.call(id: 7, tool: "memory_forget", arguments: .object([
            "id": .string(V.ulid(6)), "why": .string("historical"), "mergedInto": .string(V.ulid(3))
        ]))))
        XCTAssertTrue(text(forgot).contains("merged_into"), text(forgot))

        let lead = try T.decode(await server.handle(line: T.call(id: 8, tool: "memory_save", arguments: .object([
            "text": .string("Alpha is the first project."), "kind": .string("hub"), "project": .string("alpha"), "replaceLead": .bool(true)
        ]))))
        // The fixture hub has no marked block, so its lead is not a tool's to replace.
        XCTAssertTrue(T.isError(lead))
        XCTAssertTrue(text(lead).contains("no marked state block"), text(lead))
    }
}

/// `memory.review` on a vault the size of a migrated one: ~3000 notes, half
/// of them cold, 100 hubs and many fragments sharing a title prefix.
final class MemoryReviewPerformanceTests: XCTestCase {
    private typealias V = MemoryTestVault

    func testReviewOnALargeVaultAnswersWellUnderASecond() async throws {
        let vault = try V()
        for hub in 0..<100 {
            try vault.write("hubs/project-\(hub).md", V.note(
                id: V.ulid(100_000 + hub), title: "Project \(hub)", kind: "hub", scope: "project:project-\(hub)",
                body: "# Project \(hub)\n\nLead.\n\n<!-- vibebar:begin state -->\n<!-- vibebar:end -->\n"
            ))
        }
        for n in 0..<1_400 {
            let hub = n % 100
            try vault.write("notes/\(2020 + n % 6)/fragment-\(n).md", V.note(
                id: V.ulid(n + 1), title: "Vibe Bar release history fragment \(n / 7) part \(n % 7)",
                scope: "project:project-\(hub)", entities: ["project-\(hub)"],
                extra: ["verified: 2026-11-20"],
                body: "# Fragment \(n)\n\nWhat happened in step \(n) of the release on day \(n % 28 + 1).\n"
            ))
        }
        for n in 0..<1_500 {
            try vault.write("archive/\(2018 + n % 5)/cold-\(n).md", V.note(
                id: V.ulid(200_000 + n), title: "Vibe Bar release history fragment \(n / 7) part \(n % 7)",
                scope: "project:project-\(n % 100)", body: "# Cold \(n)\n\nAn old record \(n).\n"
            ))
        }
        let engine = try vault.engine(batchSize: 512)
        await engine.reconcile()
        _ = await engine.review()
        let start = Date()
        let review = await engine.review()
        let elapsed = Date().timeIntervalSince(start)
        print("memory.review on \(vault.markdownFiles().count) notes: \(String(format: "%.3f", elapsed)) s, \(review.entries.count) entries")
        // 0.70 s here before the clock kept its calendar and formatters
        // (12 s on a real vault of this size); about 0.04 s after.
        XCTAssertLessThan(elapsed, 0.3, "review must stay well under a second on a vault this size")
        XCTAssertFalse(review.entries.contains { $0.path.hasPrefix("archive/") })
    }

    func testClockStillReadsEveryDateShape() {
        let clock = MemoryClock(timeZone: TimeZone(identifier: "Asia/Shanghai")!, now: { V.fixedNow })
        XCTAssertEqual(clock.parse("2026-11-30"), clock.parse("2026-11-30T00:00:00+08:00"))
        XCTAssertEqual(clock.parse("2026-11-30T12:00:00Z"), V.fixedNow)
        XCTAssertEqual(clock.parse("2026-11-30T12:00:00.250Z"), V.fixedNow.addingTimeInterval(0.25))
        XCTAssertEqual(clock.parse("2026-11-30 later"), clock.parse("2026-11-30"))
        XCTAssertNil(clock.parse("2026-02-30"))
        XCTAssertNil(clock.parse("2026-13-01"))
        XCTAssertNil(clock.parse("yesterday"))
        XCTAssertNil(clock.parse(" "))
        XCTAssertEqual(clock.day(V.fixedNow), "2026-11-30")
    }
}

/// Review findings on the gardener tools: inputs that could brick a hub,
/// case-folded hub keys, and CRLF hubs.
final class MemoryGardenerToolsFollowUpTests: XCTestCase {
    private typealias V = MemoryTestVault

    private func ready(_ vault: MemoryTestVault) async throws -> MemoryEngine {
        let engine = try vault.engine()
        await engine.reconcile()
        return engine
    }

    func testReplaceLeadRefusesFencesHeadingsAndRenderedCrossDomainLinks() async throws {
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        let engine = try await ready(vault)
        let created = await engine.save(MemorySaveRequest(text: "Lead.", kind: .hub, project: "tidy"))
        let path = try XCTUnwrap(created.path)
        let before = vault.read(path)
        let cases: [(MemorySaveRequest, String)] = [
            (MemorySaveRequest(text: "Run:\n```\nswift build", kind: .hub, project: "tidy", replaceLead: true), "code fence"),
            (MemorySaveRequest(text: "Run:\n\n```\nswift build\n```", kind: .hub, project: "tidy", replaceLead: true), "code fence"),
            (MemorySaveRequest(text: "a\n```\nb\n~~~", kind: .hub, project: "tidy", replaceLead: true), "code fence"),
            (MemorySaveRequest(text: "a\n````\nb\n```", kind: .hub, project: "tidy", replaceLead: true), "code fence"),
            (MemorySaveRequest(text: "a\n   ~~~~~\nb", kind: .hub, project: "tidy", replaceLead: true), "code fence"),
            (MemorySaveRequest(text: "x", kind: .hub, project: "tidy", why: "see\n~~~\nopen", replaceLead: true), "code fence"),
            (MemorySaveRequest(text: "x", kind: .hub, project: "tidy", why: "```\n[[company/hubs/acme]]\n```", replaceLead: true), "code fence"),
            (MemorySaveRequest(text: "x", kind: .hub, project: "tidy", why: "because\n## Notes", replaceLead: true), "no headings"),
            (MemorySaveRequest(text: "x", kind: .hub, project: "tidy", why: "moved to [[company/hubs/acme]]", replaceLead: true), "segregated domain")
        ]
        for (request, expected) in cases {
            let result = await engine.save(request)
            XCTAssertEqual(result.action, .refused, expected)
            XCTAssertTrue(result.message.contains(expected), result.message)
        }
        XCTAssertEqual(vault.read(path), before)

        // Inline code is fine, and the block stays where every reader finds it.
        let inline = await engine.save(MemorySaveRequest(
            text: "Build with `swift build`; links look like `[[company/hubs/acme]]`.", kind: .hub, project: "tidy",
            why: "use `swift test` too", replaceLead: true
        ))
        XCTAssertEqual(inline.action, .updated, inline.message)
        let after = vault.read(path)
        XCTAssertNotNil(MemoryMarkdown.managedBlock(in: MemoryNoteDocument(text: after).body))
        XCTAssertTrue(after.contains("_Replaced by unknown on 2026-11-30: use `swift test` too_"), after)
        let again = await engine.save(MemorySaveRequest(text: "Plain lead.", kind: .hub, project: "tidy", why: "tidy", replaceLead: true))
        XCTAssertEqual(again.action, .updated, again.message)
        XCTAssertEqual(vault.read(path).components(separatedBy: "## History").count, 2)
        XCTAssertFalse(MemoryMarkdown.containsFenceLine("inline `code` only"))
        XCTAssertTrue(MemoryMarkdown.containsFenceLine("a\n  ```swift\nb"))
    }

    func testReplaceLeadKeepsACRLFHubsLineEndings() async throws {
        let vault = try V()
        let text = V.note(id: V.ulid(1), title: "Crlf", kind: "hub", scope: "project:crlf",
                          body: "# Crlf\n\nOld lead.\n\n<!-- vibebar:begin state -->\nx\n<!-- vibebar:end -->\n\n\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        try vault.write("hubs/crlf.md", text)
        let engine = try await ready(vault)
        let result = await engine.save(MemorySaveRequest(text: "New lead.", kind: .hub, project: "crlf", replaceLead: true))
        XCTAssertEqual(result.action, .updated, result.message)
        let after = vault.read("hubs/crlf.md")
        XCTAssertFalse(after.replacingOccurrences(of: "\r\n", with: "").contains("\n"), "every line ends in CRLF")
        XCTAssertTrue(after.contains("<!-- vibebar:end -->\r\n\r\n## History\r\n\r\n### Lead until 2026-11-30\r\n\r\nOld lead.\r\n"), after)
        XCTAssertTrue(after.contains("\r\n\r\nNew lead.\r\n\r\n<!-- vibebar:begin state -->"), after)
    }

    func testRehomeAndContextCompareHubKeysCaseInsensitively() async throws {
        let vault = try V()
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", body: "# Vibe Bar\n"))
        try vault.write("hubs/sub.md", V.note(id: V.ulid(2), title: "Sub", kind: "hub", scope: "project:sub", body: "# Sub\n"))
        try vault.write("hubs/debug-agent.md", V.note(id: V.ulid(3), title: "Debug Agent", kind: "hub", scope: "project:debug-agent", body: "# Debug Agent\n"))
        try vault.write("notes/2026/a.md", V.note(id: V.ulid(4), title: "Mixed case bug", scope: "project:Vibe-Bar", entities: ["Vibe-Bar"],
                                                  body: "The quota card had a bug.\n"))
        let engine = try await ready(vault)
        let context = await engine.context(cwd: "/Users/example/Code/vibe-bar", task: "修复 bug")
        let ids = context.sections.first { $0.title == "Relevant to the task" }?.items.map(\.id) ?? []
        let own = try XCTUnwrap(ids.firstIndex(of: V.ulid(4)), "\(ids)")
        if let other = ids.firstIndex(of: V.ulid(3)) { XCTAssertLessThan(own, other) }

        let moved = await engine.rehome(handle: V.ulid(4), project: "sub")
        XCTAssertEqual(moved.action, .rehomed, moved.message)
        let text = vault.read("notes/2026/a.md")
        XCTAssertTrue(text.contains("entities: [\"[[sub]]\"]"), text)
        XCTAssertFalse(text.contains("Vibe-Bar"), text)
    }
}
