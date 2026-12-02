import XCTest
@testable import VibeBarCore

/// The second review round on PR 474: where the index swap writes, whole
/// preferences in context and the brief, normalised link paths, and a
/// review that stays inside each domain.
final class MemoryReviewFollowUpTests: XCTestCase {
    private typealias V = MemoryTestVault

    private func ready(_ vault: MemoryTestVault) async throws -> MemoryEngine {
        let engine = try vault.engine()
        await engine.reconcile()
        return engine
    }

    // MARK: 1 — the index swap stays in the sidecar directory

    func testIndexSwapLeftoversInTheSidecarAreCleared() async throws {
        let vault = try V()
        try vault.write("notes/a.md", V.note(id: V.ulid(1), title: "Alpha", body: "alpha body\n"))
        // Leftovers of a swap a crash interrupted.
        try FileManager.default.createDirectory(at: vault.sidecar, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            FileManager.default.createFile(atPath: vault.sidecar.appendingPathComponent("index-swap-old.sqlite3" + suffix).path, contents: Data("x".utf8))
        }
        let engine = try await ready(vault)
        func swapFiles() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: vault.sidecar.path)) ?? []).filter { $0.hasPrefix("index-swap-") }
        }
        XCTAssertEqual(swapFiles(), [], "opening the engine clears an interrupted swap")

        // A rebuild swaps through the sidecar directory and leaves nothing.
        await engine.rebuildIndex()
        XCTAssertEqual(swapFiles(), [])
        let found = await engine.search(MemorySearchRequest(query: "alpha body"))
        XCTAssertEqual(found.items.map(\.id), [V.ulid(1)], "the rebuilt index answers")
    }

    // MARK: 2 — a preference enters context whole

    func testPreferenceWithItsOwnH1ChunkEntersContextWhole() async throws {
        let vault = try V()
        try vault.write("notes/prefs.md", V.note(
            id: V.ulid(1), title: "Editing preferences", kind: "preference",
            body: "# Editing preferences\n\n## Indentation\n\nUse four spaces in Swift files.\n\n## Commits\n\nWrite imperative subjects.\n"
        ))
        let engine = try await ready(vault)
        let context = await engine.context(cwd: nil, task: nil)
        let preferences = try XCTUnwrap(context.sections.first { $0.title == "Preferences" })
        let entry = try XCTUnwrap(preferences.items.first { $0.id == V.ulid(1) })
        XCTAssertTrue(entry.text.contains("Use four spaces in Swift files."), entry.text)
        XCTAssertTrue(entry.text.contains("Write imperative subjects."), entry.text)
    }

    func testLongPreferenceIsCutAtAParagraphWithAPointer() async throws {
        let vault = try V()
        let paragraphs = (1...12).map { "Rule \($0):" + String(repeating: " detail", count: 20) }
        try vault.write("notes/rules.md", V.note(
            id: V.ulid(1), title: "House rules", kind: "preference", body: "# House rules\n\n" + paragraphs.joined(separator: "\n\n") + "\n"
        ))
        let engine = try await ready(vault)
        let context = await engine.context(cwd: nil, task: nil, maxChars: 2_000)
        let entry = try XCTUnwrap(context.sections.flatMap(\.items).first { $0.id == V.ulid(1) })
        XCTAssertTrue(entry.text.contains(paragraphs[0]))
        XCTAssertFalse(entry.text.contains(paragraphs[11]))
        XCTAssertTrue(entry.text.hasSuffix(MemoryEngine.contextPointer), entry.text)
        // 2 000 is under the context floor, so the brief's budget is the floor.
        XCTAssertLessThanOrEqual(MemoryFormatting.text(context).count, MemoryEngine.contextMinimumMaxChars + 200)
    }

    // MARK: 3 — a pinned user hub enters the brief

    func testPinnedUserHubEntersTheVaultBriefOnly() async throws {
        let vault = try V()
        try vault.write("user/preferences.md", V.note(
            id: V.ulid(1), title: "User preferences", kind: "hub", entities: ["user"], extra: ["pinned: true"],
            body: "# User preferences\n\nReply in the language of the question.\n"
        ))
        try vault.write("user/unpinned.md", V.note(
            id: V.ulid(2), title: "Unpinned", kind: "hub", body: "# Unpinned\n\nNot in the brief.\n"
        ))
        let engine = try await ready(vault)
        let brief = await engine.briefText()
        XCTAssertTrue(brief.contains("Reply in the language of the question."), brief)
        XCTAssertFalse(brief.contains("Not in the brief."))
        let company = await engine.briefText(domain: "company")
        XCTAssertFalse(company.contains("Reply in the language"), "the user hub is outside every domain")
    }

    // MARK: 4 — link paths are normalised before the domain check

    func testLinkPathsAreNormalisedBeforeTheDomainCheck() async throws {
        let vault = try V()
        try vault.write("company/hubs/acme.md", V.note(id: V.ulid(1), title: "Acme", kind: "hub", scope: "company", body: "# Acme\n"))
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(2), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar", body: "# Vibe Bar\n"))
        let engine = try await ready(vault)
        let before = vault.markdownFiles()

        let crossing = [
            "See [ref](notes/../company/hubs/acme.md).",
            "See [ref](./notes/./../company/hubs/acme.md).",
            "See [[hubs/../company/hubs/acme]].",
            "See [ref](/notes/2026/../../company/hubs/acme.md)."
        ]
        for text in crossing {
            let result = await engine.save(MemorySaveRequest(text: text, scope: "global"))
            XCTAssertEqual(result.action, .refused, text)
            XCTAssertTrue(result.message.contains("segregated domain 'company'"), result.message)
        }
        let escaping = ["See [x](../../../outside.md).", "See [x](/../outside.md).", "See [[notes/../../outside]]."]
        for text in escaping {
            let result = await engine.save(MemorySaveRequest(text: text, scope: "global"))
            XCTAssertEqual(result.action, .refused, text)
            XCTAssertTrue(result.message.contains("above the vault root"), result.message)
        }
        XCTAssertEqual(vault.markdownFiles(), before, "a refused save writes nothing")

        // A relative link that stays outside every domain is kept.
        let kept = await engine.save(MemorySaveRequest(text: "Quotas live in [the hub](../../hubs/vibe-bar.md).", scope: "global"))
        XCTAssertEqual(kept.action, .created, kept.message)
    }

    // MARK: 5 — review compares notes within one domain

    func testReviewDoesNotRevealASegregatedNoteThroughAName() async throws {
        let vault = try V()
        try vault.write("notes/plan.md", V.note(id: V.ulid(1), title: "Plan", body: "outside plan\n"))
        try vault.write("company/notes/plan.md", V.note(id: V.ulid(2), title: "Plan", scope: "company", body: "inside plan\n"))
        try vault.write("notes/fri.md", V.note(id: V.ulid(3), title: "Deploy on Fridays", scope: "project:alpha", body: "a\n"))
        try vault.write("company/notes/fri.md", V.note(id: V.ulid(4), title: "Deploy on Fridays", scope: "project:beta", body: "b\n"))
        let engine = try await ready(vault)
        await engine.updateState { $0.pendingWrites = ["company/notes/half.md"] }

        for scope in [nil, "-company"] as [String?] {
            let review = await engine.review(scope: scope)
            XCTAssertFalse(review.entries.contains { $0.category == .duplicate }, "\(scope ?? "all"): \(review.entries)")
            XCTAssertFalse(review.entries.contains { $0.category == .proposal }, "\(scope ?? "all"): \(review.entries)")
        }
        let outside = await engine.review(scope: "-company")
        XCTAssertFalse(outside.entries.contains { $0.path.hasPrefix("company/") }, "\(outside.entries)")

        // Within one domain the same findings still appear.
        try vault.write("notes/sub/plan.md", V.note(id: V.ulid(5), title: "Plan two", body: "second plan\n"))
        try vault.write("notes/fri2.md", V.note(id: V.ulid(6), title: "Deploy on Fridays", scope: "project:gamma", body: "c\n"))
        await engine.reconcile()
        let again = await engine.review(scope: "-company")
        XCTAssertTrue(again.entries.contains { $0.category == .duplicate && $0.path == "notes/plan.md" })
        XCTAssertTrue(again.entries.contains { $0.category == .proposal })
    }
}
