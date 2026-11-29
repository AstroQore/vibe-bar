import Foundation
import XCTest
@testable import VibeBarCore

/// Search highlighting, display titles and Markdown export for the
/// Sessions page.
final class SessionSearchHighlightTests: XCTestCase {
    func testMatchesTheIndexRule() {
        let text = "Build FAILED, then build passed. 构建失败后重新构建。"
        let ranges = SessionSearchHighlight.ranges(in: text, query: "  build ")
        XCTAssertEqual(ranges.map { String(text[$0]) }, ["Build", "build"])
        XCTAssertEqual(SessionSearchHighlight.ranges(in: text, query: "构建").count, 2)
        // A single CJK character is a substring like any other.
        XCTAssertEqual(SessionSearchHighlight.ranges(in: text, query: "失").count, 1)
        // The whole query, not its words.
        XCTAssertTrue(SessionSearchHighlight.ranges(in: text, query: "build then").isEmpty)
        // No diacritic folding: the trigram index does not fold either.
        XCTAssertTrue(SessionSearchHighlight.ranges(in: "résumé", query: "resume").isEmpty)
        XCTAssertTrue(SessionSearchHighlight.ranges(in: text, query: "   ").isEmpty)
    }

    func testIsBounded() {
        let text = String(repeating: "ab", count: 1_000)
        XCTAssertEqual(SessionSearchHighlight.ranges(in: text, query: "a", limit: 7).count, 7)
        XCTAssertEqual(SessionSearchHighlight.ranges(in: text, query: "a", limit: 1_000, scanLimit: 10).count, 5)
        // A match straddling the scan limit is not reported.
        XCTAssertEqual(SessionSearchHighlight.ranges(in: "xxab", query: "ab", scanLimit: 3).count, 0)
    }

    func testContains() {
        XCTAssertTrue(SessionSearchHighlight.contains("Hello World", query: "world"))
        XCTAssertFalse(SessionSearchHighlight.contains(nil, query: "world"))
        XCTAssertFalse(SessionSearchHighlight.contains("Hello", query: ""))
    }
}

final class SessionDisplayTitleTests: XCTestCase {
    private func summary(
        _ provider: SessionProvider,
        id: String,
        title: String?,
        summary: String? = nil
    ) -> SessionSummary {
        SessionSummary(provider: provider, sessionID: id, title: title, summary: summary, sourcePath: "/Users/example/\(id)")
    }

    func testAntigravityPlaceholderFallsThrough() {
        let id = "6529ee47-1111-2222-3333-444455556666"
        let placeholder = "Conversation 6529ee47…"
        XCTAssertEqual(SessionSummary.placeholderTitle(provider: .antigravity, sessionID: id), placeholder)
        XCTAssertTrue(summary(.antigravity, id: id, title: placeholder).hasPlaceholderTitle)
        XCTAssertNil(SessionDisplayTitle.resolve(summary: summary(.antigravity, id: id, title: placeholder), listingTitle: nil))
        XCTAssertEqual(
            SessionDisplayTitle.resolve(summary: summary(.antigravity, id: id, title: placeholder, summary: "Fix the login flow"), listingTitle: nil),
            "Fix the login flow"
        )
        // A real title that happens to start the same way is kept.
        XCTAssertEqual(
            SessionDisplayTitle.resolve(summary: summary(.antigravity, id: id, title: "Conversation about caching"), listingTitle: nil),
            "Conversation about caching"
        )
        // Another harness's identical words are its title.
        XCTAssertEqual(
            SessionDisplayTitle.resolve(summary: summary(.codex, id: id, title: placeholder), listingTitle: nil),
            placeholder
        )
    }

    func testCursorAgentPlaceholderFallsThrough() {
        let id = "ef677032-aaaa-bbbb-cccc-ddddeeeeffff"
        guard let placeholder = SessionSummary.placeholderTitle(provider: .cursor, sessionID: id) else {
            return XCTFail("the kit names a Cursor placeholder")
        }
        XCTAssertNil(SessionDisplayTitle.resolve(summary: summary(.cursor, id: id, title: placeholder), listingTitle: nil))
        XCTAssertEqual(
            SessionDisplayTitle.resolve(summary: summary(.cursor, id: id, title: placeholder), listingTitle: "Parsed prompt"),
            "Parsed prompt"
        )
        // The placeholder from the structure parse is skipped too.
        XCTAssertEqual(
            SessionDisplayTitle.resolve(summary: summary(.cursor, id: id, title: nil, summary: "Line"), listingTitle: placeholder),
            "Line"
        )
        // New providers have no placeholder: their own words are the title.
        XCTAssertEqual(
            SessionDisplayTitle.resolve(summary: summary(.openCode, id: id, title: placeholder), listingTitle: nil),
            placeholder
        )
    }

    func testChainOrderAndBareIDs() {
        XCTAssertEqual(SessionDisplayTitle.resolve(summary: summary(.codex, id: "abc", title: " Own "), listingTitle: "Parsed"), "Own")
        XCTAssertEqual(SessionDisplayTitle.resolve(summary: summary(.codex, id: "abc", title: "abc"), listingTitle: "Parsed"), "Parsed")
        XCTAssertEqual(SessionDisplayTitle.resolve(summary: summary(.codex, id: "abc", title: nil, summary: "Line"), listingTitle: nil), "Line")
        XCTAssertNil(SessionDisplayTitle.resolve(summary: summary(.codex, id: "abc", title: nil, summary: "abc"), listingTitle: nil))
        // Mistral Vibe: the kit already falls back to the first prompt; a
        // session with neither stays untitled.
        XCTAssertNil(SessionDisplayTitle.resolve(summary: summary(.mistralVibe, id: "m1", title: nil), listingTitle: nil))
    }
}

final class SessionMarkdownExportTests: XCTestCase {
    private let home = "/Users/example"

    private var metadata: SessionMarkdownExport.Metadata {
        SessionMarkdownExport.Metadata(
            harness: "Codex",
            title: "Fix the build",
            projectDirectory: "/Users/example/src/app",
            startedAt: Date(timeIntervalSince1970: 0),
            endedAt: Date(timeIntervalSince1970: 60),
            models: ["gpt-5"],
            sessionID: "s-1"
        )
    }

    private func turns() -> [SessionStructure.Turn] {
        [
            SessionStructure.Turn(
                index: 0,
                status: .completed,
                prompt: SessionStructure.Prompt(origin: .human, text: "Why does /Users/example/src/app fail?"),
                steps: [
                    SessionStructure.Step(kind: .thinking, name: "reasoning", resultSummary: "Look at the log"),
                    SessionStructure.Step(kind: .command, name: "exec_command", argsSummary: "swift build", isError: true),
                    SessionStructure.Step(kind: .note, name: "commentary", resultSummary: "hidden"),
                ],
                finalAnswer: "It fails because of `x`."
            ),
            SessionStructure.Turn(
                index: 1,
                status: .abandoned,
                prompt: SessionStructure.Prompt(origin: .human, text: "Rewound away"),
                finalAnswer: "Gone"
            ),
        ]
    }

    func testConversationExportHasMetadataStepsAndNoThinkingByDefault() throws {
        let text = try SessionMarkdownExport.render(
            turns: turns(),
            metadata: metadata,
            options: .init(homeDirectory: home),
            formatDate: { _ in "DATE" }
        )
        XCTAssertTrue(text.hasPrefix("# Fix the build\n\n- **Harness:** Codex\n- **Project:** `~/src/app`\n- **Time:** DATE – DATE\n- **Models:** `gpt-5`\n- **Session ID:** `s-1`\n"))
        XCTAssertTrue(text.contains("## Turn 1"))
        XCTAssertTrue(text.contains("Why does ~/src/app fail?"))
        XCTAssertTrue(text.contains("- `exec_command` `swift build` ✗"))
        XCTAssertTrue(text.contains("It fails because of `x`."))
        XCTAssertFalse(text.contains("Look at the log"))
        XCTAssertFalse(text.contains("hidden"), "notes are not listed as steps")
        XCTAssertFalse(text.contains("Rewound away"), "abandoned turns are not on the active thread")
        XCTAssertFalse(text.contains("/Users/example"))
        XCTAssertTrue(text.hasSuffix("\n") && !text.hasSuffix("\n\n"))
    }

    func testThinkingAndMessagesOnly() throws {
        let thinking = try SessionMarkdownExport.render(
            turns: turns(), metadata: metadata,
            options: .init(includeThinking: true, homeDirectory: home)
        )
        XCTAssertTrue(thinking.contains("- _Thinking:_ Look at the log"))
        let messages = try SessionMarkdownExport.render(
            turns: turns(), metadata: metadata,
            options: .init(scope: .messagesOnly, includeThinking: true, homeDirectory: home)
        )
        XCTAssertFalse(messages.contains("exec_command"))
        XCTAssertFalse(messages.contains("Look at the log"))
        XCTAssertTrue(messages.contains("It fails because"))
    }

    func testRawMessagesClipToolOutputAndKeepRoles() throws {
        let long = String(repeating: "x", count: SessionMarkdownExport.toolMessageLimit + 50) + "TAIL"
        let messages = [
            SessionMessage(seq: 0, role: .user, text: "Hello", timestamp: nil),
            SessionMessage(seq: 1, role: .tool, text: "```fence``` " + long, timestamp: nil),
            SessionMessage(seq: 2, role: .assistant, text: "Done", timestamp: nil),
        ]
        var meta = metadata
        meta.partialNote = "Only the first 3 messages."
        let full = try SessionMarkdownExport.render(messages: messages, metadata: meta, options: .init(homeDirectory: home))
        XCTAssertTrue(full.contains("> Only the first 3 messages."))
        XCTAssertTrue(full.contains("**Tool**\n\n````\n"), "the fence outgrows the backticks inside")
        XCTAssertFalse(full.contains("TAIL"))
        let only = try SessionMarkdownExport.render(messages: messages, metadata: meta, options: .init(scope: .messagesOnly, homeDirectory: home))
        XCTAssertFalse(only.contains("**Tool**"))
        XCTAssertTrue(only.contains("**You**\n\nHello") && only.contains("**Assistant**\n\nDone"))
    }

    func testCancellation() {
        XCTAssertThrowsError(try SessionMarkdownExport.render(
            turns: turns(), metadata: metadata, options: .init(homeDirectory: home), isCancelled: { true }
        ))
    }

    func testHomeAbbreviationRespectsPathBoundaries() {
        XCTAssertEqual(
            SessionMarkdownExport.abbreviatingHome("/Users/example/a and /Users/examples/b and /Users/example", homeDirectory: home),
            "~/a and /Users/examples/b and ~"
        )
    }

    func testSuggestedFileNameIsOneSafeSegment() {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let name = SessionMarkdownExport.suggestedFileName(harness: "Claude Code", title: "../Fix: the /build?\n", sessionID: "s", date: date)
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(":"))
        XCTAssertFalse(name.hasPrefix("."))
        XCTAssertTrue(name.hasPrefix("Claude-Code-Fix-the-build-"))
        XCTAssertTrue(name.hasSuffix(".md"))
        XCTAssertEqual(
            SessionMarkdownExport.suggestedFileName(harness: "Codex", title: "///", sessionID: "019a-b", date: nil),
            "Codex-019a-b.md"
        )
        XCTAssertTrue(SessionMarkdownExport.suggestedFileName(harness: "Codex", title: "修复构建", sessionID: "s", date: nil).contains("修复构建"))
        XCTAssertLessThanOrEqual(
            SessionMarkdownExport.suggestedFileName(harness: "Codex", title: String(repeating: "a", count: 500), sessionID: "s", date: nil).count,
            123
        )
    }
}

/// The turn view locating a full-text hit.
@MainActor
final class SessionConversationSearchFocusTests: XCTestCase {
    private func settle(until condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func summary() -> SessionSummary {
        SessionSummary(provider: .codex, sessionID: "s", sourcePath: "/Users/example/s.jsonl")
    }

    func testFindsTheTurnRevealsItOnceAndTintsOnlyIt() async throws {
        let source = SessionConversationModelTests.FakeSource(turns: 25)
        let model = SessionConversationModel(source: source, pageSize: 10, initialTurns: 4, frame: {})
        model.open(summary())
        model.focusSearch("question 3")
        try await settle { model.searchHit?.turn != nil }
        XCTAssertEqual(model.searchHit, .init(query: "question 3", turn: 3))
        try await settle { model.loadedTurnIndices.contains(3) }
        XCTAssertEqual(model.scrollRequest?.itemID, "h3")
        let token = model.scrollRequest?.token

        let tinted = model.items.filter {
            switch $0 {
            case let .prompt(prompt): prompt.highlight != nil
            case let .answer(answer): answer.highlight != nil
            case let .header(header): header.isSearchHit
            default: false
            }
        }
        XCTAssertFalse(tinted.isEmpty)
        XCTAssertTrue(tinted.allSatisfy { $0.turnIndex == 3 })

        // The same query again is not a second scroll.
        model.focusSearch("question 3")
        XCTAssertEqual(model.scrollRequest?.token, token)

        model.focusSearch(nil)
        XCTAssertNil(model.searchHit)
        XCTAssertFalse(model.items.contains {
            if case let .prompt(prompt) = $0 { return prompt.highlight != nil }
            return false
        })
    }

    func testATermNoTurnHoldsLeavesTheTurnUnset() async throws {
        let source = SessionConversationModelTests.FakeSource(turns: 6)
        let model = SessionConversationModel(source: source, pageSize: 10, initialTurns: 4, frame: {})
        model.open(summary())
        model.focusSearch("nowhere to be found")
        try await settle { model.searchHit != nil }
        XCTAssertNil(model.searchHit?.turn)
    }

    func testOpeningAnotherSessionClearsTheHit() async throws {
        let source = SessionConversationModelTests.FakeSource(turns: 6)
        let model = SessionConversationModel(source: source, pageSize: 10, initialTurns: 4, frame: {})
        model.open(summary())
        model.focusSearch("answer")
        try await settle { model.searchHit != nil }
        model.open(SessionSummary(provider: .codex, sessionID: "t", sourcePath: "/Users/example/t.jsonl"))
        XCTAssertNil(model.searchHit)
    }
}

/// The raw view's highlight memo: a seq is a position, not an identity.
final class SessionHighlightMemoTests: XCTestCase {
    func testChangedBodyAtTheSameKeyIsRebuilt() {
        let memo = SessionHighlightMemo<String>(capacity: 8)
        let key = SessionHighlightMemo<String>.Key(subjectID: "codex:s", seq: 4, query: "build", isExpanded: true)
        var builds = 0
        let build: (String) -> String = { text in builds += 1; return "<" + text + ">" }

        XCTAssertEqual(memo.value(for: key, text: "old build log", build: build), "<old build log>")
        XCTAssertEqual(memo.value(for: key, text: "old build log", build: build), "<old build log>")
        XCTAssertEqual(builds, 1, "the same body is served from the memo")

        // The session was re-read and another message now sits at seq 4.
        XCTAssertEqual(memo.value(for: key, text: "new build output", build: build), "<new build output>")
        XCTAssertEqual(builds, 2)
        XCTAssertEqual(memo.count, 1, "the stale entry is replaced, not kept beside it")
    }

    func testRemoveAllAndCapacity() {
        let memo = SessionHighlightMemo<String>(capacity: 2)
        func key(_ seq: Int) -> SessionHighlightMemo<String>.Key {
            .init(subjectID: "s", seq: seq, query: "q", isExpanded: false)
        }
        for seq in 0..<3 { _ = memo.value(for: key(seq), text: "t\(seq)") { $0 } }
        XCTAssertEqual(memo.count, 2)
        var rebuilt = false
        _ = memo.value(for: key(0), text: "t0") { rebuilt = true; return $0 }
        XCTAssertTrue(rebuilt, "the oldest entry was evicted")
        memo.removeAll()
        XCTAssertEqual(memo.count, 0)
    }
}
