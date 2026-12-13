import XCTest
@testable import VibeBarCore

final class MemoryWriteTests: XCTestCase {
    private typealias V = MemoryTestVault

    private func ready(_ vault: MemoryTestVault, judge: any MemoryJudge = MemoryRuleJudge()) async throws -> MemoryEngine {
        let engine = try vault.engine(judge: judge)
        await engine.reconcile()
        return engine
    }

    func testRefusesSecretsAndStoresNothing() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let samples = [
            "token is ghp_" + String(repeating: "a", count: 36),
            "aws AKIA" + String(repeating: "B", count: 16),
            "-----BEGIN OPENSSH PRIVATE KEY-----",
            "api_key=abcdef123456",
            "Authorization: Bearer abcdefghijklmnop",
            "clone https://user:hunter2@example.com/repo.git",
            "xoxb-" + String(repeating: "1", count: 20)
        ]
        for text in samples {
            let result = await engine.save(MemorySaveRequest(text: text))
            XCTAssertEqual(result.action, .refused, text)
            XCTAssertFalse(result.message.contains("hunter2"))
        }
        let evidence = await engine.save(MemorySaveRequest(text: "fine text", evidence: ["sk-proj-abcdefghijklmnop"]))
        XCTAssertEqual(evidence.action, .refused)
        XCTAssertTrue(vault.markdownFiles().isEmpty)
    }

    func testCreatesWellFormedNoteWithUniqueName() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let result = await engine.save(MemorySaveRequest(
            text: "The MCP socket lives at ~/.vibebar/mcp.sock.", kind: .fact, project: "vibe-bar",
            evidence: ["AGENTS.md § 5.1"], source: .verified, why: "Agents keep asking.", author: "claude-code"
        ))
        XCTAssertEqual(result.action, .created)
        let path = try XCTUnwrap(result.path)
        XCTAssertTrue(path.hasPrefix("notes/2026/2026-11-30-the-mcp-socket-lives-at-vibebar-mcp-sock-"), path)
        XCTAssertNotNil(path.range(of: #"-[0-9a-f]{4}\.md$"#, options: .regularExpression))
        let note = MemoryNoteParser.parse(relativePath: path, text: vault.read(path), folderClass: .normal)
        XCTAssertTrue(note.issues.isEmpty, note.issues.map(\.text).joined(separator: "; "))
        XCTAssertEqual(note.author, "claude-code")
        XCTAssertEqual(note.scopeRaw, "project:vibe-bar")
        XCTAssertEqual(note.entities, ["[[vibe-bar]]"])
        XCTAssertEqual(note.sourceRaw, "verified")
        XCTAssertEqual(note.verified, "2026-11-30")
        XCTAssertEqual(note.created, "2026-11-30T20:00:00+08:00")
        XCTAssertTrue(note.body.contains("## Why\n\nAgents keep asking."))

        // Claiming verified without evidence is downgraded.
        let claim = await engine.save(MemorySaveRequest(text: "An unrelated quokka habit.", source: .verified))
        XCTAssertEqual(claim.action, .created)
        XCTAssertTrue(claim.message.contains("unverified"))
        XCTAssertTrue(vault.read(claim.path!).contains("source: unverified"))
    }

    func testSameFactMergesEvidenceInsteadOfCreating() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let first = await engine.save(MemorySaveRequest(text: "Vibe Bar builds with swift build and ships ad-hoc signed.", evidence: ["one"]))
        let again = await engine.save(MemorySaveRequest(text: "vibe bar builds with Swift build, and ships ad-hoc signed", evidence: ["two"]))
        XCTAssertEqual(again.action, .merged)
        XCTAssertEqual(again.id, first.id)
        let known = await engine.save(MemorySaveRequest(text: "Vibe Bar builds with swift build and ships ad-hoc signed."))
        XCTAssertEqual(known.action, .alreadyKnown)
        XCTAssertEqual(vault.markdownFiles().count, 1)
        let text = vault.read(first.path!)
        XCTAssertTrue(text.contains("evidence: [one, two]") || text.contains("  - one\n  - two"), text)
    }

    func testSupersedeLinksBothWaysAndKeepsOldNote() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let old = await engine.save(MemorySaveRequest(text: "The release branch is called stable."))
        let new = await engine.supersede(handle: old.id!, text: "The release branch is main with channel tags.", evidence: [], why: "Branch model changed", author: "codex")
        XCTAssertEqual(new.action, .superseded)
        XCTAssertEqual(new.related, [old.id!])
        let oldText = vault.read(old.path!)
        XCTAssertTrue(oldText.contains("status: superseded"))
        XCTAssertTrue(oldText.contains("superseded_by: [\(new.id!)]"))
        let newText = vault.read(new.path!)
        XCTAssertTrue(newText.contains("supersedes: [\(old.id!)]"))
        let oldNote = MemoryNoteParser.parse(relativePath: old.path!, text: oldText, folderClass: .normal)
        XCTAssertFalse(oldNote.issues.contains { $0.code == .supersededWithoutLink })

        // A judge that says "update" supersedes from save as well.
        let judged = try await ready(vault, judge: ScriptedJudge(relation: .update))
        let update = await judged.save(MemorySaveRequest(text: "The release branch is main with channel tags and an updates branch."))
        XCTAssertEqual(update.action, .superseded)
        let contra = try await ready(vault, judge: ScriptedJudge(relation: .contradicts))
        let conflict = await contra.save(MemorySaveRequest(text: "The release branch is main with channel tags only."))
        XCTAssertEqual(conflict.action, .candidate)
        XCTAssertTrue(vault.read(conflict.path!).contains("status: candidate"))
        let review = await contra.review()
        XCTAssertTrue(review.entries.contains { $0.category == .conflict && $0.id == conflict.id })
    }

    func testForgetChangesOnlyStatusAndVerifyUpdatesDate() async throws {
        let vault = try V()
        let original = V.note(id: V.ulid(1), title: "Keep me", extra: ["# user comment", "custom: [x, y]"], body: "Body stays.\n")
        try vault.write("notes/keep.md", original)
        let engine = try await ready(vault)
        let forgot = await engine.forget(handle: V.ulid(1), why: "obsolete")
        XCTAssertEqual(forgot.action, .archived)
        let after = vault.read("notes/keep.md")
        // Only the status changes, and the reason is kept beside it (§ 8).
        let originalLines = original.components(separatedBy: "\n")
        let afterLines = after.components(separatedBy: "\n")
        XCTAssertEqual(afterLines.filter { !originalLines.contains($0) }, ["status: archived", "archived_reason: obsolete"])
        XCTAssertEqual(originalLines.filter { !afterLines.contains($0) }, ["status: active"])
        XCTAssertTrue(after.hasSuffix("---\nBody stays.\n"))
        let hidden = await engine.search(MemorySearchRequest(query: "Body stays"))
        XCTAssertTrue(hidden.items.isEmpty)

        try vault.write("notes/check.md", V.note(id: V.ulid(2), title: "Check", body: "Check me.\n"))
        await engine.reconcile()
        let verified = await engine.verify(handle: V.ulid(2), evidence: ["ran the command"])
        XCTAssertEqual(verified.action, .verified)
        let text = vault.read("notes/check.md")
        XCTAssertTrue(text.contains("verified: 2026-11-30"))
        XCTAssertTrue(text.contains("source: verified"))
        XCTAssertTrue(text.contains("updated: 2026-11-30T20:00:00+08:00"))
        XCTAssertTrue(text.contains("evidence: [ran the command]"))
        XCTAssertTrue(text.contains("created: 2026-11-01T09:00:00+08:00"))

        let unknown = await engine.verify(handle: "01JD0000000000000000000999", evidence: [])
        XCTAssertEqual(unknown.action, .refused)
    }

    func testColdFoldersAreNeverRewritten() async throws {
        let vault = try V()
        try vault.write("archive/old.md", V.note(id: V.ulid(1), title: "Old", body: "old\n"))
        let engine = try await ready(vault)
        let result = await engine.forget(handle: V.ulid(1), why: "x")
        XCTAssertEqual(result.action, .refused)
        XCTAssertTrue(vault.read("archive/old.md").contains("status: active"))
    }

    func testPathGuardRefusesEscapesSymlinksAndDotFolders() throws {
        let vault = try V()
        let config = MemoryVaultConfig(data: Data(vault.read("_system/memory.json").utf8))!
        let files = MemoryVaultFiles(root: vault.root)
        for path in ["../outside.md", "/abs/notes/x.md", "notes/../x.md", ".obsidian/x.md", "notes/.hidden/x.md", "notes/2026/./x.md"] {
            XCTAssertThrowsError(try files.write(Data(), to: path, target: .newNote, config: config, exclusive: true), path)
        }
        XCTAssertThrowsError(try files.write(Data(), to: "hubs/x.md", target: .newNote, config: config, exclusive: true))
        XCTAssertThrowsError(try files.write(Data(), to: "archive/x.md", target: .frontMatter, config: config, exclusive: false))
        XCTAssertThrowsError(try files.write(Data(), to: "_system/other.md", target: .brief, config: config, exclusive: false))
        XCTAssertThrowsError(try files.write(Data(), to: "company/_BRIEF.md", target: .frontMatter, config: config, exclusive: false))

        // A symlinked folder inside the vault that points outside.
        let outside = vault.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault.url("notes"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: vault.url("notes/2027"), withDestinationURL: outside)
        XCTAssertThrowsError(try files.write(Data("x".utf8), to: "notes/2027/escape.md", target: .newNote, config: config, exclusive: true))
        XCTAssertTrue((try FileManager.default.contentsOfDirectory(atPath: outside.path)).isEmpty)
        // A symlinked note.
        try Data("target".utf8).write(to: outside.appendingPathComponent("t.md"))
        try FileManager.default.createDirectory(at: vault.url("hubs"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: vault.url("hubs/link.md"), withDestinationURL: outside.appendingPathComponent("t.md"))
        XCTAssertThrowsError(try files.write(Data("x".utf8), to: "hubs/link.md", target: .frontMatter, config: config, exclusive: false))
        XCTAssertThrowsError(try files.read("hubs/link.md"))
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("t.md"), encoding: .utf8), "target")
        // Exclusive writes never replace.
        try files.write(Data("one".utf8), to: "notes/2026/a.md", target: .newNote, config: config, exclusive: true)
        XCTAssertThrowsError(try files.write(Data("two".utf8), to: "notes/2026/a.md", target: .newNote, config: config, exclusive: true))
        XCTAssertEqual(vault.read("notes/2026/a.md"), "one")
    }

    func testConcurrentSavesAreSerialized() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let results = await withTaskGroup(of: MemoryWriteResult.self) { group in
            for n in 0..<24 {
                group.addTask {
                    await engine.save(MemorySaveRequest(text: "Distinct fact number \(n) about animal \(UUID().uuidString.prefix(6))", author: "agent-\(n % 3)"))
                }
            }
            var all: [MemoryWriteResult] = []
            for await result in group { all.append(result) }
            return all
        }
        XCTAssertEqual(results.filter { $0.action == .created }.count, 24)
        XCTAssertEqual(Set(results.compactMap(\.id)).count, 24)
        let files = vault.markdownFiles()
        XCTAssertEqual(files.count, 24)
        for path in files {
            let note = MemoryNoteParser.parse(relativePath: path, text: vault.read(path), folderClass: .normal)
            XCTAssertTrue(note.issues.isEmpty, path)
        }
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: vault.root.path).filter { $0.contains(".vibebar-") }
        XCTAssertTrue(leftovers.isEmpty)
        let state = await engine.currentState()
        XCTAssertTrue(state.pendingWrites.isEmpty)
    }

    func testNotKeptAndDomainAttribution() async throws {
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(2), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", entities: ["vibe-bar"], body: "# Vibe Bar\n"))
        let engine = try await ready(vault)
        let skipped = try await ready(vault, judge: ScriptedJudge(keep: false))
        let notKept = await skipped.save(MemorySaveRequest(text: "small talk"))
        XCTAssertEqual(notKept.action, .notKept)

        // cwd inside a domain project → written in that domain, linked to its hub.
        let inDomain = await engine.save(MemorySaveRequest(text: "Acme deploys on Tuesdays.", cwd: "/Users/example/work/acme"))
        XCTAssertTrue(inDomain.path!.hasPrefix("company/notes/2026/"), inDomain.path!)
        XCTAssertTrue(vault.read(inDomain.path!).contains("[[acme]]"))
        // Explicit scope wins over cwd.
        let outside = await engine.save(MemorySaveRequest(text: "Tuesday deploy policy in general.", scope: "global", cwd: "/Users/example/work/acme"))
        XCTAssertTrue(outside.path!.hasPrefix("notes/"))
        let explicit = await engine.save(MemorySaveRequest(text: "Acme invoices go to finance.", scope: "company"))
        XCTAssertTrue(explicit.path!.hasPrefix("company/notes/"))
        // A note outside never links a domain hub, even when asked for that project.
        let crossing = await engine.save(MemorySaveRequest(text: "Public acme library notes.", project: "acme", scope: "global"))
        XCTAssertTrue(crossing.path!.hasPrefix("notes/"))
        XCTAssertFalse(vault.read(crossing.path!).contains("[[acme]]"))
        // A domain judge is used only when no scope is given; uncertain follows cwd.
        let judged = try await ready(vault, judge: ScriptedJudge(domain: .domain("company")))
        let judgedSave = await judged.save(MemorySaveRequest(text: "Quarterly numbers live in the shared drive."))
        XCTAssertTrue(judgedSave.path!.hasPrefix("company/"))
        let unsure = try await ready(vault, judge: ScriptedJudge(domain: .uncertain))
        let unsureSave = await unsure.save(MemorySaveRequest(text: "Laptop stickers are fun."))
        XCTAssertTrue(unsureSave.path!.hasPrefix("notes/"))
        let bad = await engine.save(MemorySaveRequest(text: "x y z", scope: "nonsense"))
        XCTAssertEqual(bad.action, .refused)
    }

    func testNeighboursAndSupersedeNeverCrossDomains() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let inside = await engine.save(MemorySaveRequest(text: "The deploy window is Tuesday morning.", evidence: ["a"], scope: "company"))
        let outside = await engine.save(MemorySaveRequest(text: "The deploy window is Tuesday morning.", evidence: ["b"], scope: "global"))
        XCTAssertEqual(outside.action, .created, "an identical fact outside the domain is not merged into it")
        XCTAssertNotEqual(inside.id, outside.id)
        XCTAssertFalse(vault.read(inside.path!).contains("- b") || vault.read(inside.path!).contains(", b"))
        let replaced = await engine.supersede(handle: inside.id!, text: "The deploy window is Wednesday.", evidence: [], why: "moved", author: "x")
        XCTAssertTrue(replaced.path!.hasPrefix("company/notes/"))
    }

    func testCandidateAgeingArchivesOnlyStatus() async throws {
        let vault = try V()
        try vault.write("notes/old.md", V.note(id: V.ulid(1), title: "Old cand", status: "candidate", body: "x\n")
            .replacingOccurrences(of: "updated: 2026-11-01T09:00:00+08:00", with: "updated: 2026-10-01T09:00:00+08:00"))
        try vault.write("notes/new.md", V.note(id: V.ulid(2), title: "New cand", status: "candidate", body: "y\n")
            .replacingOccurrences(of: "updated: 2026-11-01T09:00:00+08:00", with: "updated: 2026-11-25T09:00:00+08:00"))
        let before = vault.read("notes/old.md")
        let engine = try await ready(vault)
        let report = await engine.runMaintenance(briefEnabled: false)
        XCTAssertEqual(report.archivedCandidates, [V.ulid(1)])
        XCTAssertEqual(vault.read("notes/old.md"), before.replacingOccurrences(of: "status: candidate", with: "status: archived"))
        XCTAssertTrue(vault.read("notes/new.md").contains("status: candidate"))
    }

    func testBriefHubBlocksAndGeneratorRule() async throws {
        let vault = try V(config: """
            {"format": 2, "restricted": ["company"], "timezone": "Asia/Shanghai", "brief": {"maxChars": 900}, "generator": "00000000-0000-4000-8000-000000000001"}
            """)
        try vault.write("hubs/vibe-bar.md", V.note(
            id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", entities: ["vibe-bar"],
            body: "Intro.\n\n\(MemoryMarkdown.managedBlockBegin)\n\(MemoryMarkdown.managedBlockEnd)\n\nMine.\n\n- [ ] open item\n"
        ))
        try vault.write("notes/ws.md", V.note(id: V.ulid(2), title: "Memory page", kind: "workstream", scope: "project:vibe-bar", entities: ["vibe-bar"], body: "w\n"))
        try vault.write("notes/pin.md", V.note(id: V.ulid(3), title: "Pinned one", extra: ["pinned: true"], body: "Pinned excerpt text.\n"))
        try vault.write("notes/pin2.md", V.note(id: V.ulid(4), title: "Pinned two", extra: ["pinned: true"], body: String(repeating: "long ", count: 200) + "\n"))
        try vault.write("company/notes/c.md", V.note(id: V.ulid(5), title: "Company pinned", scope: "company", entities: ["vibe-bar"], extra: ["pinned: true"], body: "Company excerpt.\n"))
        try vault.write("company/hubs/acme.md", V.note(
            id: V.ulid(6), title: "Acme", kind: "hub", scope: "company",
            body: "\(MemoryMarkdown.managedBlockBegin)\n\(MemoryMarkdown.managedBlockEnd)\n"
        ))
        try vault.write("company/notes/d.md", V.note(id: V.ulid(7), title: "Acme fact", scope: "company", entities: ["acme"], body: "Acme.\n"))
        try vault.write("notes/outside-acme.md", V.note(id: V.ulid(8), title: "Public acme fact", entities: ["acme"], body: "Public.\n"))

        // A Mac that is not the generator writes neither.
        let other = try await ready(vault, judge: MemoryRuleJudge())
        let otherEngine = try vault.engine(deviceID: "00000000-0000-4000-8000-000000000099")
        await otherEngine.reconcile()
        let skipped = await otherEngine.runMaintenance(briefEnabled: true)
        XCTAssertFalse(skipped.briefWritten)
        XCTAssertFalse(vault.exists("_system/BRIEF.md"))
        _ = other

        let engine = try await ready(vault)
        let report = await engine.runMaintenance(briefEnabled: true)
        XCTAssertTrue(report.briefWritten)
        let brief = vault.read("_system/BRIEF.md")
        XCTAssertLessThanOrEqual(brief.count, 900)
        XCTAssertTrue(brief.contains("Pinned excerpt text."))
        XCTAssertTrue(brief.contains("did not fit"), "the long pinned note is left out, not cut")
        XCTAssertFalse(brief.contains("Company"))
        // The hub lists only notes outside every domain.
        let hub = vault.read("hubs/vibe-bar.md")
        XCTAssertTrue(hub.contains("Memory page · workstream · id \(V.ulid(2))"))
        XCTAssertFalse(hub.contains("Company pinned"))
        XCTAssertTrue(hub.hasPrefix(V.note(id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", entities: ["vibe-bar"], body: "Intro.\n")))
        XCTAssertTrue(hub.hasSuffix("\(MemoryMarkdown.managedBlockEnd)\n\nMine.\n\n- [ ] open item\n"))
        // The domain hub lists only its domain; the domain brief exists and stays inside.
        let acme = vault.read("company/hubs/acme.md")
        XCTAssertTrue(acme.contains("Acme fact"))
        XCTAssertFalse(acme.contains("Public acme fact"))
        XCTAssertTrue(vault.read("company/_BRIEF.md").contains("Company excerpt."))
        let domainBriefSearch = await engine.search(MemorySearchRequest(query: "Company excerpt"))
        XCTAssertFalse(domainBriefSearch.items.contains { $0.path.hasSuffix("_BRIEF.md") })
        // Once a day.
        let again = await engine.runMaintenance(briefEnabled: true)
        XCTAssertFalse(again.briefWritten)
    }
    func testRuleSaveRetainsBaselinePolarityAndShortTagFallback() async throws {
        let vault = try V()
        try vault.write("notes/version.md", V.note(
            id: V.ulid(1), title: "Version state", body: "v2.0 is enabled."
        ))
        for offset in 2...12 {
            try vault.write("notes/a-ui-\(offset).md", V.note(
                id: V.ulid(offset), title: "UI guide", body: "Open the guide."
            ))
        }
        try vault.write("notes/z-tag.md", V.note(
            id: V.ulid(13), title: "Display preferences", extra: ["tags: [UI]"], body: "UI"
        ))
        let engine = try await ready(vault)
        let polarity = await engine.save(.init(text: "v2.0 is disabled."))
        XCTAssertEqual(polarity.action, .created)
        let short = await engine.save(.init(text: "UI"))
        XCTAssertEqual(short.action, .alreadyKnown)
        XCTAssertEqual(short.id, V.ulid(13))
    }

}
