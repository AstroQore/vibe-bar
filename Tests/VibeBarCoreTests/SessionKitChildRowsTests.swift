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
