import XCTest
@testable import VibeBarCore

/// `memory.context` as harnesses call it: small `maxChars` budgets, items
/// that degrade to headlines instead of vanishing, preferences that are never
/// a bare heading, the body-only relevance floor, proximity in large notes,
/// and time words as fillers. Every vault here is temporary and synthetic.
final class MemoryContextBudgetTests: XCTestCase {
    private typealias V = MemoryTestVault
    private let cwd = "/Users/example/Documents/scratch"

    private func ready(_ vault: MemoryTestVault) async throws -> MemoryEngine {
        let engine = try vault.engine()
        await engine.reconcile()
        return engine
    }

    private func relevantPaths(_ result: MemoryContextResult) -> [String] {
        result.sections.first { $0.title == "Relevant to the task" }?.items.map(\.path) ?? []
    }

    // MARK: Budget

    func testSmallMaxCharsIsRaisedToTheFloorAndSaysSo() async throws {
        let vault = try V()
        let long = String(repeating: "The relay keeps a socket open for the tunnel and retries on failure. ", count: 12)
        for n in 1...8 {
            try vault.write("notes/2026/relay-\(n).md", V.note(
                id: V.ulid(n), title: "Relay tunnel note \(n)", body: "# Relay tunnel note \(n)\n\n\(long)\n"))
        }
        let engine = try await ready(vault)
        let result = await engine.context(cwd: cwd, task: "relay tunnel", maxChars: 950)
        let notice = try XCTUnwrap(result.notice)
        XCTAssertTrue(notice.contains("maxChars 950 raised to \(MemoryEngine.contextMinimumMaxChars), the smallest useful brief"), notice)
        XCTAssertEqual(notice.components(separatedBy: "raised to").count, 2, "said once")
        let text = MemoryFormatting.text(result)
        XCTAssertFalse(text.contains("No memory for this task yet."), text)
        XCTAssertGreaterThanOrEqual(relevantPaths(result).count, 2, text)
        XCTAssertLessThanOrEqual(text.count, MemoryEngine.contextMinimumMaxChars + 400, "the floor is the budget")

        let roomy = await engine.context(cwd: cwd, task: "relay tunnel")
        XCTAssertFalse(roomy.notice?.contains("raised") ?? false, "the default budget is not raised")
        XCTAssertEqual(MemoryEngine.contextDefaultMaxChars, 3_000)
    }

    func testItemsThatDoNotFitBecomeHeadlinesAndContextTextHasNoLink() async throws {
        let vault = try V()
        let long = String(repeating: "The relay keeps a socket open for the tunnel and retries on failure. ", count: 14)
        for n in 1...6 {
            try vault.write("notes/2026/relay-\(n).md", V.note(
                id: V.ulid(n), title: "Relay tunnel note \(n)", body: "# Relay tunnel note \(n)\n\n\(long)\n"))
        }
        // Preferences take their share first, leaving less than six
        // excerpts need.
        for n in 1...4 {
            try vault.write("notes/2026/pref-\(n).md", V.note(
                id: V.ulid(20 + n), title: "Preference \(n)", kind: "preference",
                body: "# Preference \(n)\n\n" + String(repeating: "Keep answers short and plain. ", count: 8) + "\n"))
        }
        let engine = try await ready(vault)
        let result = await engine.context(cwd: cwd, task: "relay tunnel", maxChars: 200)
        let items = result.sections.flatMap(\.items)
        XCTAssertEqual(relevantPaths(result).count, 6, "every relevant note is at least a headline: \(items.map(\.title))")
        XCTAssertTrue(items.contains { $0.flags.contains("headline") }, "the budget degrades instead of dropping")
        let text = MemoryFormatting.text(result)
        XCTAssertFalse(text.contains("obsidian://"), text)
        XCTAssertTrue(text.contains("id \(V.ulid(1))"), text)
        let headline = try XCTUnwrap(items.first { $0.flags.contains("headline") })
        let line = MemoryFormatting.contextText(headline)
        XCTAssertFalse(line.contains("\n"), line)
        XCTAssertTrue(line.contains("· id \(headline.id) · matched: relay, tunnel"), line)

        // JSON keeps the link; search text keeps it too.
        let json = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertTrue(json.contains("obsidian:"), json)
        let search = await engine.search(MemorySearchRequest(query: "relay tunnel"))
        XCTAssertTrue(MemoryFormatting.text(search).contains("obsidian://open?vault="))
    }

    func testOmittedItemsNeverReadAsNoMemory() {
        let empty = MemoryContextResult(project: nil, sections: [], omitted: 0, notice: nil)
        XCTAssertEqual(MemoryFormatting.text(empty), "No memory for this task yet.")
        let squeezed = MemoryContextResult(project: nil, sections: [], omitted: 10, notice: nil)
        let text = MemoryFormatting.text(squeezed)
        XCTAssertFalse(text.contains("No memory"), text)
        XCTAssertTrue(text.contains("10 relevant item(s) did not fit maxChars"), text)
        XCTAssertTrue(text.contains("memory.search"), text)
    }

    // MARK: Preferences

    func testAPreferenceIsNeverOnlyAHeadingAndTheHubListYieldsToItsNotes() async throws {
        let vault = try V()
        let sentences = (1...40).map { "Rule \($0) says keep the answer short and cite the source." }.joined(separator: " ")
        try vault.write("notes/2026/pref-long.md", V.note(
            id: V.ulid(1), title: "Answer style", kind: "preference",
            body: "# Answer style\n\n## Writing\n\n\(sentences)\n"))
        try vault.write("notes/2026/pref-short.md", V.note(
            id: V.ulid(2), title: "Reply language", kind: "preference", body: "# Reply language\n\nReply in Chinese.\n"))
        try vault.write("user/preferences.md", V.note(
            id: V.ulid(3), title: "User preferences", kind: "hub",
            body: "# User preferences\n\n<!-- vibebar:begin state -->\n- Answer style · preference\n- Reply language · preference\n<!-- vibebar:end -->\n"))
        let engine = try await ready(vault)
        let result = await engine.context(cwd: cwd, task: nil)
        let preferences = try XCTUnwrap(result.sections.first { $0.title == "Preferences" })
        XCTAssertEqual(Set(preferences.items.map(\.id)), [V.ulid(1), V.ulid(2)], "the hub's title list is left out when its notes show")
        let long = try XCTUnwrap(preferences.items.first { $0.id == V.ulid(1) })
        XCTAssertTrue(long.flags.contains("headline") || long.text.hasPrefix("Rule 1 says"), long.text)
        XCTAssertFalse(long.text.hasPrefix("#"), "never a bare heading: \(long.text)")
        if !long.flags.contains("headline") {
            XCTAssertTrue(long.text.hasSuffix(MemoryEngine.contextPointer), long.text)
            XCTAssertTrue(long.text.contains("source."), "cut at a sentence: \(long.text)")
        }
        XCTAssertTrue(preferences.items.first { $0.id == V.ulid(2) }?.text.contains("Reply in Chinese.") ?? false)

        // Without preference notes the hub's list stands in for them.
        let bare = try V()
        try bare.write("user/preferences.md", vault.read("user/preferences.md"))
        let bareEngine = try await ready(bare)
        let alone = await bareEngine.context(cwd: cwd, task: nil)
        XCTAssertEqual(alone.sections.first { $0.title == "Preferences" }?.items.map(\.id), [V.ulid(3)])
    }

    func testHeadingOnlyPreferenceBecomesAHeadline() async throws {
        let vault = try V()
        try vault.write("notes/2026/pref-empty.md", V.note(
            id: V.ulid(1), title: "Placeholder", kind: "preference", body: "# Placeholder\n\n## To be written\n"))
        let engine = try await ready(vault)
        let result = await engine.context(cwd: cwd, task: nil)
        let item = try XCTUnwrap(result.sections.first { $0.title == "Preferences" }?.items.first)
        XCTAssertTrue(item.flags.contains("headline"), item.text)
        XCTAssertFalse(MemoryFormatting.text(result).contains("memory.read the id"), MemoryFormatting.text(result))
    }

    // MARK: Relevance

    func testBodyOnlyNoteCoveringTwoOfSixConceptsIsNotRelevant() async throws {
        let vault = try V()
        try vault.write("user/profile.md", V.note(
            id: V.ulid(1), title: "Family background", kind: "reference",
            body: "# Family background\n\nGrew up in zephyrton; an uncle worked at the quokka office for years.\n"))
        try vault.write("notes/2026/focused.md", V.note(
            id: V.ulid(2), title: "Group photo routine",
            body: "# Group photo routine\n\nThe zephyrton quokka marimba channel posts a tundra photo each morning.\n"))
        try vault.write("notes/2026/other.md", V.note(
            id: V.ulid(3), title: "Glacier falcon survey", body: "# Glacier falcon survey\n\nCounts by season.\n"))
        let engine = try await ready(vault)
        let task = "zephyrton quokka marimba tundra glacier falcon"
        let result = await engine.context(cwd: cwd, task: task)
        let paths = relevantPaths(result)
        XCTAssertFalse(paths.contains("user/profile.md"), "2 of 6 concepts, body only: \(paths)")
        XCTAssertTrue(paths.contains("notes/2026/focused.md"), "4 of 6 in the body passes: \(paths)")
        XCTAssertTrue(paths.contains("notes/2026/other.md"), "title matches keep the existing rule: \(paths)")
    }

    func testLargeScatteredNoteIsMeasuredByItsBestChunk() async throws {
        let vault = try V()
        let filler = String(repeating: "Routine maintenance log line without anything notable. ", count: 6)
        let sections = (1...20).map { index -> String in
            let word = [3: "zephyrton", 9: "quokka", 16: "marimba"][index].map { " The \($0) came up here." } ?? ""
            return "## Thread \(index)\n\n\(filler)\(word)\n"
        }
        let dumpBody = "# Raw memories\n\n" + sections.joined(separator: "\n")
        XCTAssertGreaterThan(MemoryMarkdown.chunks(body: dumpBody).count, MemoryRetrievalOptions.proximityChunkThreshold,
                             "the fixture is a large note")
        try vault.write("notes/2026/dump.md", V.note(id: V.ulid(1), title: "Raw memories", kind: "reference", body: dumpBody))
        try vault.write("notes/2026/focused.md", V.note(
            id: V.ulid(2), title: "Studio notes",
            body: "# Studio notes\n\nThe zephyrton quokka plays the marimba on Fridays.\n"))
        let engine = try await ready(vault)
        let task = "zephyrton quokka marimba"
        let result = await engine.context(cwd: cwd, task: task)
        let paths = relevantPaths(result)
        XCTAssertEqual(paths, ["notes/2026/focused.md"], "\(paths)")
        let search = await engine.search(MemorySearchRequest(query: task))
        XCTAssertEqual(search.items.first?.path, "notes/2026/focused.md")
        if let dump = search.items.first(where: { $0.path == "notes/2026/dump.md" }) {
            XCTAssertEqual(dump.matched.count, 1, "only the best chunk's terms count: \(dump.matched)")
        }
    }

    func testLargeNotePrefersTheChunkThatPassesTheFloor() async throws {
        let vault = try V()
        let filler = String(repeating: "Routine maintenance log line without anything notable. ", count: 6)
        let sections = (1...20).map { index -> String in
            switch index {
            // More terms, all in the body: fails the body-only floor (3 of 6).
            case 4: return "## Thread 4\n\n\(filler) The zephyrton quokka marimba came up here.\n"
            // Fewer terms, one in a heading: passes.
            case 12: return "## Tundra handover\n\n\(filler) The glacier checklist lives here.\n"
            default: return "## Thread \(index)\n\n\(filler)\n"
            }
        }
        let body = "# Shift log\n\n" + sections.joined(separator: "\n")
        XCTAssertGreaterThan(MemoryMarkdown.chunks(body: body).count, MemoryRetrievalOptions.proximityChunkThreshold)
        try vault.write("notes/2026/shift-log.md", V.note(id: V.ulid(1), title: "Shift log", kind: "reference", body: body))
        let engine = try await ready(vault)
        let result = await engine.context(cwd: cwd, task: "zephyrton quokka marimba tundra glacier falcon")
        XCTAssertEqual(relevantPaths(result), ["notes/2026/shift-log.md"], "the passing chunk is chosen")
        let item = try XCTUnwrap(result.sections.first { $0.title == "Relevant to the task" }?.items.first)
        XCTAssertEqual(item.heading.components(separatedBy: " › ").last, "Tundra handover", "the excerpt is the qualifying chunk")
    }

    func testAParentHeadingDoesNotAnchorEveryChildOfALargeNote() async throws {
        let vault = try V()
        let filler = String(repeating: "Routine maintenance log line without anything notable. ", count: 6)
        let threads = (1...20).map { index -> String in
            let word = index == 7 ? " The zephyrton came up here." : ""
            return "### Thread \(index)\n\n\(filler)\(word)\n"
        }
        let body = "# Shift log\n\n## Tundra\n\n" + threads.joined(separator: "\n")
        XCTAssertGreaterThan(MemoryMarkdown.chunks(body: body).count, MemoryRetrievalOptions.proximityChunkThreshold)
        try vault.write("notes/2026/shift-log.md", V.note(id: V.ulid(1), title: "Shift log", kind: "reference", body: body))
        let engine = try await ready(vault)
        let result = await engine.context(cwd: cwd, task: "zephyrton quokka marimba tundra glacier falcon")
        XCTAssertEqual(relevantPaths(result), [], "the parent heading 'Tundra' does not count as a heading match in Thread 7")
    }

    func testACommonWordInTheNoteNamesCountsOnceAnInformativeTermMatched() async throws {
        let vault = try V()
        // `grokk` is in every note: common, so on its own it cannot make a
        // note relevant. In the target note's title it says what the note is.
        for n in 1...24 {
            try vault.write("notes/2026/filler-\(n).md", V.note(
                id: V.ulid(n), title: "Session log \(n)", body: "# Session log \(n)\n\nRan grokk for task \(n).\n"))
        }
        try vault.write("notes/2026/target.md", V.note(
            id: V.ulid(50), title: "Grokk credentials", body: "# Grokk credentials\n\nThe login token expired after six hours.\n"))
        let engine = try await ready(vault)
        let ranking = await engine.rankedRetrieval(MemorySearchRequest(query: "grokk expired"))
        XCTAssertTrue(ranking.statistics.common.contains("grokk"), "the fixture makes grokk common")
        let target = try XCTUnwrap(ranking.items.first { $0.path == "notes/2026/target.md" })
        XCTAssertTrue(ranking.isRelevant(target), "\(String(describing: ranking.coverage[target.path]))")
        XCTAssertEqual(ranking.items.filter { ranking.isRelevant($0) }.map(\.path), ["notes/2026/target.md"],
                       "a common word in the body alone still makes nothing relevant")
    }

    // MARK: Query analysis

    func testTimeDeixisIsAFiller() {
        func terms(_ query: String) -> [String] { MemoryQueryAnalyzer.analyze(query).terms.map(\.text) }
        XCTAssertEqual(terms("今日猫照片"), ["猫照片"])
        XCTAssertFalse(terms("飞书 深圳 Office 群 今日猫照片").contains("今日"))
        XCTAssertEqual(terms("今天的日报"), ["日报"])
        XCTAssertEqual(terms("昨天 明天 刚刚 现在 今晚"), [], "time words alone are no query")
        XCTAssertFalse(terms("本周报").isEmpty, "a week word does not swallow 周报")
        XCTAssertFalse(terms("本月报").isEmpty, "a month word does not swallow 月报")
        XCTAssertEqual(terms("会话今天中断"), ["会话", "中断"], "protected words still hold")
    }
}
