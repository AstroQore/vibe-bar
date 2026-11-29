import XCTest
@testable import VibeBarCore

/// Domain-boundary refusals, partial-write honesty and the daily pass: each
/// test pins one review finding on PR 474.
final class MemoryWriteSafetyTests: XCTestCase {
    private typealias V = MemoryTestVault

    private func ready(_ vault: MemoryTestVault, judge: any MemoryJudge = MemoryRuleJudge()) async throws -> MemoryEngine {
        let engine = try vault.engine(judge: judge)
        await engine.reconcile()
        return engine
    }

    /// Makes `folder` unwritable for the duration of `body`, so the next
    /// write there fails the way a full disk or a locked folder would.
    private func readOnly<T>(_ vault: MemoryTestVault, _ folder: String, _ body: () async throws -> T) async rethrows -> T {
        let path = vault.url(folder).path
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        return try await body()
    }

    // MARK: A1 — caller-written links do not cross a domain boundary

    func testSaveAndSupersedeRefuseLinksIntoAnotherDomain() async throws {
        let vault = try V(config: """
            {"format": 2, "restricted": ["company", "team"], "timezone": "Asia/Shanghai", "generator": "00000000-0000-4000-8000-000000000001"}
            """)
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        try vault.write("team/hubs/rota.md", V.note(id: V.ulid(2), title: "Rota", kind: "hub", body: "# Rota\n"))
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(3), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", body: "# Vibe Bar\n"))
        let engine = try await ready(vault)
        let before = vault.markdownFiles()

        let refusedCases: [MemorySaveRequest] = [
            MemorySaveRequest(text: "See [[company/hubs/acme]] for the plan.", scope: "global"),
            MemorySaveRequest(text: "See [[acme]] for the plan.", scope: "global"),
            MemorySaveRequest(text: "See ![[acme#Plan|the plan]].", scope: "global"),
            MemorySaveRequest(text: "See [the plan](company/hubs/acme.md).", scope: "global"),
            MemorySaveRequest(text: "See [the plan](../../company/hubs/acme.md).", scope: "global"),
            MemorySaveRequest(text: "Plain text.", why: "because of [[acme]]", scope: "global"),
            MemorySaveRequest(text: "Plain text two.", evidence: ["[[company/hubs/acme]]"], scope: "global"),
            MemorySaveRequest(text: "Team rota links [[acme]].", scope: "team"),
            MemorySaveRequest(text: "Acme links the team [[team/hubs/rota]].", scope: "company")
        ]
        for request in refusedCases {
            let result = await engine.save(request)
            XCTAssertEqual(result.action, .refused, request.text)
            XCTAssertTrue(result.message.contains("segregated domain"), result.message)
            XCTAssertTrue(result.message.contains("acme") || result.message.contains("rota"), result.message)
        }
        XCTAssertEqual(vault.markdownFiles(), before, "a refused save writes nothing")

        // Allowed: inside the domain, from a domain note to the outside, a
        // dangling link, and links inside code.
        let inside = await engine.save(MemorySaveRequest(text: "Acme rollout follows [[acme]].", scope: "company"))
        XCTAssertEqual(inside.action, .created, inside.message)
        let outward = await engine.save(MemorySaveRequest(text: "Acme uses [[vibe-bar]] for quotas.", scope: "company"))
        XCTAssertEqual(outward.action, .created, outward.message)
        let dangling = await engine.save(MemorySaveRequest(text: "Someday write [[a-future-note]].", scope: "global"))
        XCTAssertEqual(dangling.action, .created, dangling.message)
        let code = await engine.save(MemorySaveRequest(text: "Syntax example: `[[acme]]` and\n```\n[[company/hubs/acme]]\n```", scope: "global"))
        XCTAssertEqual(code.action, .created, code.message)

        // supersede and verify follow the old note's domain.
        let global = await engine.save(MemorySaveRequest(text: "The quota poll runs every minute.", scope: "global"))
        let crossing = await engine.supersede(handle: global.id!, text: "The quota poll follows [[acme]].", evidence: [], why: "x", author: "t")
        XCTAssertEqual(crossing.action, .refused)
        XCTAssertTrue(vault.read(global.path!).contains("status: active"))
        let verify = await engine.verify(handle: global.id!, evidence: ["see [[company/hubs/acme]]"])
        XCTAssertEqual(verify.action, .refused)
        XCTAssertFalse(vault.read(global.path!).contains("acme"))
        let fromDomain = await engine.supersede(handle: inside.id!, text: "Acme rollout now follows [[acme]] and [[vibe-bar]].", evidence: [], why: "x", author: "t")
        XCTAssertEqual(fromDomain.action, .superseded, fromDomain.message)
    }

    // MARK: C7 — a replacement never leaves two active notes

    func testSupersedeThatCannotMarkTheOldNoteLeavesTheReplacementACandidate() async throws {
        let vault = try V()
        try vault.write("notes/legacy/old.md", V.note(id: V.ulid(1), title: "Release branch", body: "The release branch is called stable.\n"))
        let engine = try await ready(vault)
        let oldBefore = vault.read("notes/legacy/old.md")

        let result = await readOnly(vault, "notes/legacy") {
            await engine.supersede(handle: V.ulid(1), text: "The release branch is main with channel tags.", evidence: [], why: "moved", author: "t")
        }
        XCTAssertEqual(result.action, .incomplete, result.message)
        XCTAssertTrue(result.message.contains(V.ulid(1)))
        XCTAssertEqual(vault.read("notes/legacy/old.md"), oldBefore, "the old note is untouched")
        let newText = vault.read(try XCTUnwrap(result.path))
        XCTAssertTrue(newText.contains("status: candidate"), newText)
        XCTAssertTrue(newText.contains("supersedes: [\(V.ulid(1))]"), "the pointer stays for a later fix")
        let records = await engine.records()
        XCTAssertEqual(records.filter { $0.statusValue == .active }.map(\.handle), [V.ulid(1)], "never two active notes")
        let review = await engine.review()
        XCTAssertTrue(review.entries.contains { $0.category == .candidate && $0.id == result.id })

        // Once the folder is writable again the same call completes.
        let retry = await engine.supersede(handle: V.ulid(1), text: "The release branch is main with channel tags.", evidence: [], why: "moved", author: "t")
        XCTAssertEqual(retry.action, .superseded, retry.message)
        XCTAssertTrue(vault.read(retry.path!).contains("status: active"))
        XCTAssertTrue(vault.read("notes/legacy/old.md").contains("status: superseded"))
        XCTAssertEqual(vault.markdownFiles().count, 3, "nothing was deleted or moved")
    }

    func testSaveRecordedAsAnUpdateIsHonestWhenTheOldNoteCannotBeMarked() async throws {
        let vault = try V()
        try vault.write("notes/legacy/old.md", V.note(id: V.ulid(1), title: "Release branch", body: "The release branch is called stable.\n"))
        let engine = try await ready(vault, judge: ScriptedJudge(relation: .update))
        let result = await readOnly(vault, "notes/legacy") {
            await engine.save(MemorySaveRequest(text: "The release branch is called stable and tagged."))
        }
        XCTAssertNotEqual(result.action, .superseded, "a failed status update is not reported as done")
        XCTAssertEqual(result.action, .incomplete, result.message)
        XCTAssertTrue(vault.read("notes/legacy/old.md").contains("status: active"))
        XCTAssertTrue(vault.read(result.path!).contains("status: candidate"))
        let records = await engine.records()
        XCTAssertEqual(records.filter { $0.statusValue == .active }.count, 1)
    }

    /// Self-check: superseding a note that is already superseded would make
    /// a second current replacement.
    func testSupersedingAnAlreadySupersededNoteIsRefused() async throws {
        let vault = try V()
        let engine = try await ready(vault)
        let old = await engine.save(MemorySaveRequest(text: "The build uses make."))
        let first = await engine.supersede(handle: old.id!, text: "The build uses swift build.", evidence: [], why: "x", author: "t")
        XCTAssertEqual(first.action, .superseded)
        let second = await engine.supersede(handle: old.id!, text: "The build uses bazel.", evidence: [], why: "y", author: "t")
        XCTAssertEqual(second.action, .refused)
        XCTAssertTrue(second.message.contains(first.id!), second.message)
        XCTAssertEqual(vault.markdownFiles().count, 2)
    }

    // MARK: C8 — a failed daily write is retried, not marked done

    func testFailedBriefWriteIsRetriedOnTheNextPass() async throws {
        let vault = try V()
        try vault.write("notes/pin.md", V.note(id: V.ulid(1), title: "Pinned", extra: ["pinned: true"], body: "Pinned text.\n"))
        let engine = try await ready(vault)
        let failed = await readOnly(vault, "_system") { await engine.runMaintenance(briefEnabled: true) }
        XCTAssertFalse(failed.briefWritten)
        XCTAssertEqual(failed.failed, [MemoryVaultPaths.briefPath])
        let state = await engine.currentState()
        XCTAssertNil(state.lastBriefDay, "a failed write does not count the day as done")
        XCTAssertNil(state.lastBrief)

        let retried = await engine.runMaintenance(briefEnabled: true)
        XCTAssertTrue(retried.briefWritten, retried.skipped ?? "")
        XCTAssertTrue(retried.failed.isEmpty)
        XCTAssertTrue(vault.read("_system/BRIEF.md").contains("Pinned text."))
        let done = await engine.currentState()
        XCTAssertNotNil(done.lastBriefDay)
        let third = await engine.runMaintenance(briefEnabled: true)
        XCTAssertEqual(third.skipped, "already generated today")
    }

    func testFailedHubOrDomainBriefWriteIsRetried() async throws {
        let vault = try V()
        try vault.write("hubs/vibe-bar.md", V.note(
            id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar",
            body: "\(MemoryMarkdown.managedBlockBegin)\n\(MemoryMarkdown.managedBlockEnd)\n"
        ))
        try vault.write("notes/ws.md", V.note(id: V.ulid(2), title: "Memory page", kind: "workstream", scope: "project:vibe-bar", entities: ["vibe-bar"], body: "w\n"))
        try vault.write("company/notes/c.md", V.note(id: V.ulid(3), title: "Company fact", scope: "company", body: "c\n"))
        let engine = try await ready(vault)
        let failed = await readOnly(vault, "hubs") {
            await readOnly(vault, "company") { await engine.runMaintenance(briefEnabled: true) }
        }
        XCTAssertEqual(Set(failed.failed), ["hubs/vibe-bar.md", "company/_BRIEF.md"])
        let state = await engine.currentState()
        XCTAssertNil(state.lastBriefDay)
        let retried = await engine.runMaintenance(briefEnabled: true)
        XCTAssertEqual(retried.hubsUpdated, [V.ulid(1)])
        XCTAssertEqual(retried.domainBriefs, ["company/_BRIEF.md"])
        XCTAssertTrue(retried.failed.isEmpty)
    }

    // MARK: C9 — a pinned note enters the brief whole

    func testPinnedNoteEntersTheBriefWithItsWholeBody() async throws {
        let vault = try V()
        try vault.write("notes/prefs.md", V.note(
            id: V.ulid(1), title: "Preferences", kind: "preference", extra: ["pinned: true"],
            body: "# Preferences\n\n## Editing\n\nUse four spaces.\n\n## Testing\n\nRun swift test before a PR.\n"
        ))
        let engine = try await ready(vault)
        let brief = await engine.briefText()
        XCTAssertTrue(brief.contains("Use four spaces."), brief)
        XCTAssertTrue(brief.contains("Run swift test before a PR."), brief)
        XCTAssertTrue(brief.contains("#### Editing"), "headings nest under the note's entry")
        XCTAssertFalse(brief.contains("\n# Preferences"), "the H1 is the entry's own title")
    }

    func testPinnedNoteOverTheBudgetIsCutAtAParagraphAndPointsToTheNote() async throws {
        let vault = try V(config: """
            {"format": 2, "restricted": ["company"], "timezone": "Asia/Shanghai", "brief": {"maxChars": 700}, "generator": "00000000-0000-4000-8000-000000000001"}
            """)
        let paragraphs = (1...8).map { "Paragraph \($0):" + String(repeating: " word", count: 20) }
        try vault.write("notes/long.md", V.note(
            id: V.ulid(1), title: "Long pinned", extra: ["pinned: true"], body: paragraphs.joined(separator: "\n\n") + "\n"
        ))
        let engine = try await ready(vault)
        let brief = await engine.briefText()
        XCTAssertLessThanOrEqual(brief.count, 700)
        XCTAssertTrue(brief.contains(paragraphs[0]))
        XCTAssertFalse(brief.contains(paragraphs[7]))
        XCTAssertTrue(brief.contains("Continues in [[long]] (\(V.ulid(1)))"), "BRIEF<<\(brief)>>")
        for paragraph in paragraphs where brief.contains(String(paragraph.prefix(14))) {
            XCTAssertTrue(brief.contains(paragraph), "never cut inside a paragraph")
        }
    }
}
