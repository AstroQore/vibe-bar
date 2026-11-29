import XCTest
@testable import VibeBarCore

/// Retrieval filters, domain boundaries and the managed hub block: each test
/// pins one review finding on PR 474.
final class MemoryRetrievalBoundaryTests: XCTestCase {
    private typealias V = MemoryTestVault

    // MARK: A2 — superseded domain notes never reach another project's brief

    func testContextLeavesOutSupersededNotesIncludingSegregatedOnes() async throws {
        let vault = try V()
        for n in 0..<8 {
            try vault.write("notes/b\(n).md", V.note(
                id: V.ulid(10 + n), title: "Billing \(n)", body: "billing pipeline detail \(n) billing pipeline\n"
            ))
        }
        try vault.write("company/notes/old.md", V.note(
            id: V.ulid(30), title: "Acme billing pipeline", status: "superseded", scope: "company",
            extra: ["superseded_by: [\(V.ulid(31))]"], body: "billing pipeline detail at acme, the old way\n"
        ))
        try vault.write("notes/old-global.md", V.note(
            id: V.ulid(32), title: "Old billing pipeline", status: "superseded",
            extra: ["superseded_by: [\(V.ulid(10))]"], body: "billing pipeline detail billing pipeline, retired\n"
        ))
        let engine = try vault.engine()
        await engine.reconcile()

        let context = await engine.context(cwd: "/Users/example/work/other", task: "billing pipeline detail")
        let items = context.sections.flatMap(\.items)
        XCTAssertFalse(items.contains { $0.id == V.ulid(30) }, "a superseded domain note must not pass as 'no domain'")
        XCTAssertFalse(items.contains { $0.status == MemoryNoteStatus.superseded.rawValue })

        // memory.search leaves superseded notes out unless asked.
        let plain = await engine.search(MemorySearchRequest(query: "billing pipeline detail", limit: 20, maxChars: 40_000))
        XCTAssertFalse(plain.items.contains { $0.id == V.ulid(32) })
        let asked = await engine.search(MemorySearchRequest(
            query: "billing pipeline detail", limit: 20, maxChars: 40_000, includeSuperseded: true
        ))
        let old = try XCTUnwrap(asked.items.first { $0.id == V.ulid(32) })
        XCTAssertTrue(old.flags.contains("superseded"))
    }

    // MARK: A3 — retired project hubs are not the cwd's project

    func testArchivedOrSupersededProjectHubIsNotUsedForContext() async throws {
        for status in ["archived", "superseded"] {
            let vault = try V()
            try vault.write("hubs/vibe-bar.md", V.note(
                id: V.ulid(1), title: "Vibe Bar", kind: "hub", status: status, scope: "project:vibe-bar",
                extra: status == "superseded" ? ["superseded_by: [\(V.ulid(9))]"] : [],
                body: "# Vibe Bar\n\n\(MemoryMarkdown.managedBlockBegin)\nforgotten hub state\n\(MemoryMarkdown.managedBlockEnd)\n"
            ))
            let engine = try vault.engine()
            await engine.reconcile()
            let hub = await engine.projectHub(forWorkingDirectory: "/Users/example/Code/vibe-bar")
            XCTAssertNil(hub, status)
            let context = await engine.context(cwd: "/Users/example/Code/vibe-bar", task: nil)
            XCTAssertNil(context.project, status)
            XCTAssertFalse(context.sections.flatMap(\.items).contains { $0.text.contains("forgotten hub state") }, status)
        }
    }

    // MARK: A4 — filters act before the candidate cap

    func testEligibilityFiltersApplyBeforeTheLexicalCap() async throws {
        let vault = try V()
        // 100 archived and 100 out-of-scope notes that out-rank the one hit.
        for n in 0..<100 {
            try vault.write("notes/a\(n).md", V.note(
                id: V.ulid(100 + n), title: "Pelican \(n)", status: "archived", body: "pelican pelican pelican\n"
            ))
            try vault.write("notes/s\(n).md", V.note(
                id: V.ulid(300 + n), title: "Pelican other \(n)", scope: "project:other", body: "pelican pelican pelican\n"
            ))
        }
        try vault.write("notes/live.md", V.note(
            id: V.ulid(1), title: "Harbour log", scope: "project:target",
            body: "The harbour log mentions a pelican once, among many other words about boats, tides and ropes.\n"
        ))
        let engine = try vault.engine()
        await engine.reconcile()

        let byScope = await engine.search(MemorySearchRequest(query: "pelican", scope: "project:target"))
        XCTAssertEqual(byScope.items.map(\.id), [V.ulid(1)], "an eligible hit ranked after 200 ineligible ones is found")
        let byProject = await engine.search(MemorySearchRequest(query: "pelican", project: "target"))
        XCTAssertEqual(byProject.items.map(\.id), [V.ulid(1)])
        let byKind = await engine.search(MemorySearchRequest(query: "pelican", kind: .runbook))
        XCTAssertTrue(byKind.items.isEmpty)
        XCTAssertNotNil(byKind.notice)
    }

    func testArchivedHitsAboveTheCapDoNotHideAnActiveOne() async throws {
        let vault = try V()
        for n in 0..<100 {
            try vault.write("notes/a\(n).md", V.note(
                id: V.ulid(100 + n), title: "Pelican \(n)", status: "archived", body: "pelican pelican pelican\n"
            ))
        }
        try vault.write("notes/live.md", V.note(
            id: V.ulid(1), title: "Harbour log",
            body: "The harbour log mentions a pelican once, among many other words about boats, tides and ropes.\n"
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let result = await engine.search(MemorySearchRequest(query: "pelican"))
        XCTAssertEqual(result.items.map(\.id), [V.ulid(1)])
        XCTAssertNil(result.notice)
    }

    /// Self-check: the save pipeline's neighbour lookup had the same
    /// "filter after the cap" shape, so a duplicate was created instead of
    /// merged when other scopes out-ranked it.
    func testNeighbourLookupFiltersBeforeItsCap() async throws {
        let vault = try V()
        // Retired copies of the same statement tie with the live note on
        // rank and are indexed first, so they fill any cap taken before the
        // status filter.
        let statement = "The deploy window is Tuesday morning."
        for n in 0..<60 {
            try vault.write("notes/0000/o\(n).md", V.note(
                id: V.ulid(100 + n), title: statement, status: n % 2 == 0 ? "archived" : "superseded",
                extra: n % 2 == 0 ? [] : ["superseded_by: [\(V.ulid(99))]"],
                body: "# \(statement)\n\n\(statement)\n"
            ))
        }
        let engine = try vault.engine()
        await engine.reconcile()
        let first = await engine.save(MemorySaveRequest(text: "The deploy window is Tuesday morning.", evidence: ["a"]))
        XCTAssertEqual(first.action, .created)
        let again = await engine.save(MemorySaveRequest(text: "The deploy window is Tuesday morning.", evidence: ["b"]))
        XCTAssertEqual(again.action, .merged, again.message)
        XCTAssertEqual(again.id, first.id)
    }

    // MARK: A5 — the hub's state block is read from the whole body

    func testHubStateBlockWithAHeadingOrLongerThanAChunkIsComplete() async throws {
        let vault = try V()
        let long = (1...40).map { "- shipped item number \($0) with some words" }.joined(separator: "\n")
        try vault.write("hubs/acme-tools.md", V.note(
            id: V.ulid(1), title: "Acme tools", kind: "hub", scope: "project:acme-tools",
            body: "# Acme tools\n\n\(MemoryMarkdown.managedBlockBegin)\n## Current state\n\nShipping v2 this week.\n\n\(long)\n\nLast line of state.\n\(MemoryMarkdown.managedBlockEnd)\n\nUser text.\n"
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let context = await engine.context(cwd: "/Users/example/Code/acme-tools", task: nil, maxChars: 20_000)
        let project = try XCTUnwrap(context.sections.first { $0.title == "Project" }?.items.first)
        XCTAssertTrue(project.text.hasPrefix("## Current state"), project.text)
        XCTAssertTrue(project.text.contains("Shipping v2 this week."))
        XCTAssertTrue(project.text.hasSuffix("Last line of state."))
        XCTAssertFalse(project.text.contains("User text."))
        XCTAssertFalse(project.text.contains(MemoryMarkdown.managedBlockBegin))
    }

    // MARK: B6 — markers inside code are the user's text

    func testManagedBlockIgnoresMarkersInFencedAndInlineCode() {
        let begin = MemoryMarkdown.managedBlockBegin
        let end = MemoryMarkdown.managedBlockEnd
        let body = """
            # Hub

            How the block looks:

            ```markdown
            \(begin)
            example text
            \(end)
            ```

            Inline: `\(begin)` is the marker.

            \(begin)
            real state
            \(end)

            - [ ] real task
            """
        XCTAssertEqual(MemoryMarkdown.managedBlock(in: body), "real state")
        let replaced = MemoryMarkdown.replacingManagedBlock(in: body, with: "new state")
        XCTAssertNotNil(replaced)
        XCTAssertTrue(replaced!.contains("```markdown\n\(begin)\nexample text\n\(end)\n```"), "the example is untouched")
        XCTAssertTrue(replaced!.contains("\(begin)\nnew state\n\(end)\n\n- [ ] real task"))
        XCTAssertFalse(replaced!.contains("real state"))
        XCTAssertEqual(replaced!.replacingOccurrences(of: "new state", with: "real state"), body, "only the interior changed")
        XCTAssertEqual(MemoryMarkdown.openTasks(in: body), ["real task"])

        // Only an example: no block, nothing to replace.
        let onlyExample = "```\n\(begin)\nexample\n\(end)\n```\n"
        XCTAssertNil(MemoryMarkdown.managedBlock(in: onlyExample))
        XCTAssertNil(MemoryMarkdown.replacingManagedBlock(in: onlyExample, with: "x"))
        // A fenced begin marker alone does not hide later tasks.
        XCTAssertEqual(MemoryMarkdown.openTasks(in: "```\n\(begin)\n```\n- [ ] still listed\n"), ["still listed"])
        // A one-line block, and CRLF bodies, still round-trip.
        XCTAssertEqual(MemoryMarkdown.managedBlock(in: "a \(begin) one line \(end) b"), "one line")
        XCTAssertEqual(MemoryMarkdown.openTasks(in: "\(begin) x \(end)\n- [ ] after\n"), ["after"])
        let crlf = "intro\r\n\(begin)\r\nold\r\n\(end)\r\ntail"
        XCTAssertEqual(MemoryMarkdown.replacingManagedBlock(in: crlf, with: "new"), "intro\r\n\(begin)\r\nnew\r\n\(end)\r\ntail")
    }

    func testMaintenanceRewritesTheRealBlockNotTheFencedExample() async throws {
        let vault = try V()
        let begin = MemoryMarkdown.managedBlockBegin
        let end = MemoryMarkdown.managedBlockEnd
        try vault.write("hubs/vibe-bar.md", V.note(
            id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar",
            body: "Docs:\n\n```\n\(begin)\nexample text\n\(end)\n```\n\n\(begin)\n\(end)\n"
        ))
        try vault.write("notes/ws.md", V.note(
            id: V.ulid(2), title: "Memory page", kind: "workstream", scope: "project:vibe-bar", entities: ["vibe-bar"], body: "w\n"
        ))
        let engine = try vault.engine()
        await engine.reconcile()
        let report = await engine.runMaintenance(briefEnabled: true)
        XCTAssertEqual(report.hubsUpdated, [V.ulid(1)])
        let hub = vault.read("hubs/vibe-bar.md")
        XCTAssertTrue(hub.contains("```\n\(begin)\nexample text\n\(end)\n```"), hub)
        XCTAssertTrue(hub.contains("Memory page · workstream · id \(V.ulid(2))"))
    }
}
