import XCTest
@testable import VibeBarCore

/// Kit 0.14 marks a child session with `providerVariant` `subagent:<parent>`
/// (DeepSeek Harness delegations, OpenCode child sessions, Mistral Vibe's
/// unified-store sub-agents). Those providers have no structure parser, so
/// the Sessions list nests them from the variant alone.
final class SessionKitChildRowsTests: XCTestCase {
    private func summary(_ provider: SessionProvider, id: String, variant: String? = nil) -> SessionSummary {
        SessionSummary(
            provider: provider,
            sessionID: id,
            providerVariant: variant,
            title: "t",
            sourcePath: "/Users/example/store/\(id)"
        )
    }

    func testKitChildVariantNestsAsSubagent() {
        let child = summary(.openCode, id: "ses_child", variant: SessionSummary.subagentVariant(parentSessionID: "ses_parent"))
        let entry = SessionThreadTree.Entry(id: "c", summary: child, structureKind: nil, structureParentID: nil)
        XCTAssertEqual(entry.kind, .subagent)
        XCTAssertEqual(entry.parentID, "ses_parent")

        let parent = SessionThreadTree.Entry(
            id: "p", summary: summary(.openCode, id: "ses_parent"), structureKind: nil, structureParentID: nil
        )
        XCTAssertNil(parent.kind)
        XCTAssertNil(parent.parentID)

        let tree = SessionThreadTree(entries: [entry, parent])
        XCTAssertEqual(tree.roots.map(\.id), ["p"])
        XCTAssertEqual(tree.roots.first?.descendants, ["c"])
    }

    /// The list row's chip and the masthead read one rule: a kit child is a
    /// subagent even with no structure parse.
    func testKitChildRowsShowTheSubagentChip() {
        let child = summary(.openCode, id: "ses_child", variant: SessionSummary.subagentVariant(parentSessionID: "ses_parent"))
        XCTAssertEqual(SessionThreadTree.fallbackKind(for: child), .subagent)
        XCTAssertNil(SessionThreadTree.fallbackKind(for: summary(.openCode, id: "ses_parent")))
        XCTAssertNil(SessionThreadTree.fallbackKind(for: summary(.workBuddy, id: "w", variant: "cli")))
    }

    /// The harness column counts kit children among its folded threads, so
    /// its total less the threads equals the roots the list shows.
    func testHarnessColumnCountsKitChildrenAsThreads() async throws {
        let directory = try SessionStructureFixtures.temporaryDirectory("kit-threads")
        defer { try? FileManager.default.removeItem(at: directory) }
        let structure = SessionStructureService(
            store: SessionStructureStore(url: directory.appendingPathComponent("session_structure.sqlite3"))
        )
        let parent = summary(.openCode, id: "ses_parent")
        let child = summary(.openCode, id: "ses_child", variant: SessionSummary.subagentVariant(parentSessionID: "ses_parent"))
        let other = summary(.openCode, id: "ses_other")
        let rows = [parent, child, other]
        let visible: [Harness: Set<String>] = [.openCode: Set(rows.map(\.sourcePath))]
        let kit: [Harness: Set<String>] = [.openCode: [child.sourcePath, "/Users/example/store/not-listed"]]

        let threads = await structure.threadCounts(visiblePaths: visible, kitThreadPaths: kit)
        XCTAssertEqual(threads[.openCode], 1, "only a listed kit child counts")
        let tree = SessionThreadTree(entries: rows.map {
            SessionThreadTree.Entry(id: $0.id, summary: $0, structureKind: nil, structureParentID: nil)
        })
        XCTAssertEqual(rows.count - (threads[.openCode] ?? 0), tree.roots.count)
        let none = await structure.threadCounts(visiblePaths: visible)
        XCTAssertNil(none[.openCode], "without the kit rows the column claimed no threads")
    }

    func testStructureParseWinsOverTheVariant() {
        let child = summary(.deepSeekHarness, id: "a", variant: SessionSummary.subagentVariant(parentSessionID: "b"))
        let entry = SessionThreadTree.Entry(id: "a", summary: child, structureKind: .fork, structureParentID: "z")
        XCTAssertEqual(entry.kind, .fork)
        XCTAssertEqual(entry.parentID, "z")
    }

    func testOtherVariantsStayRoots() {
        for variant in ["cli", "workbuddy", "codebuddy", "claude-subagent"] {
            let entry = SessionThreadTree.Entry(
                id: variant, summary: summary(.workBuddy, id: variant, variant: variant),
                structureKind: nil, structureParentID: nil
            )
            XCTAssertNil(entry.kind, variant)
            XCTAssertNil(entry.parentID, variant)
        }
    }

    /// The new providers are listed but read-only: the kit refuses to plan a
    /// delete, and the Sessions page asks the same question before offering it.
    func testNewProvidersAreReadOnly() {
        for provider in [SessionProvider.deepSeekHarness, .openCode, .workBuddy] {
            XCTAssertFalse(provider.supportsDeletion, provider.rawValue)
        }
        XCTAssertEqual(SessionProvider.workBuddy.defaultHarness, .workBuddy)
        XCTAssertEqual(SessionProvider.openCode.defaultHarness, .openCode)
        XCTAssertEqual(SessionProvider.deepSeekHarness.defaultHarness, .deepSeekHarness)
    }

    /// `sessions.*` take their enums from the kit's own cases, so a provider
    /// the kit adds is addressable without a second list here.
    func testMCPEnumsCoverTheNewProvidersAndHarnesses() {
        for raw in ["deepSeekHarness", "openCode", "workBuddy"] {
            XCTAssertTrue(MCPToolCatalog.sessionProviderValues.contains(raw), raw)
        }
        for raw in ["deepSeekHarness", "openCode", "workBuddy", "codeBuddy"] {
            XCTAssertTrue(MCPToolCatalog.harnessValues.contains(raw), raw)
        }
    }
}
