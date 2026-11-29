import XCTest
@testable import VibeBarCore

/// The billing half of `Harness`. Naming, ordering and the raw-value
/// storage keys are `AgentSessionKit`'s and are covered by its own
/// `HarnessNamingTests`; what is Vibe Bar's — and tested here — is the
/// mapping onto `ToolType`, the company grouping, and the filter chips.
final class HarnessQuotaTests: XCTestCase {
    /// Gemini Web is a quota SubProvider with no local usage at all. The
    /// deprecated CLI owns the historical tokens under `~/.gemini/tmp`, and
    /// labelling those "Gemini Web" would put a quota name on a usage row.
    func testGeminiHarnessIsNamedForTheCLINotTheWebSubProvider() {
        XCTAssertEqual(Harness.geminiCLI.displayName, "Gemini CLI")
        XCTAssertNotEqual(Harness.geminiCLI.displayName, ToolType.gemini.productName)
    }

    func testEachHarnessMapsToItsQuotaToolAndCompany() {
        let expected: [Harness: (ToolType?, ToolType?)] = [
            .codex:        (.codex, .codex),
            .chatgptWork:  (.codex, .codex),
            .claudeCode:   (.claude, .claude),
            .claudeCowork: (.claude, .claude),
            .geminiCLI:    (.gemini, .gemini),
            .antigravity:  (.antigravity, .gemini),
            .grokBuild:    (.grok, .grok),
            .cursor:       (.cursor, .grok),
            // Grok Bot has no tool of its own — its weekly bucket arrives on
            // Cursor's adapter, so that is also where its company comes from.
            .grokBot:      (.cursor, .grok),
            .museCode:     (.muse, .muse),
            // Muse, the personal agent, is Meta AI's second SubProvider; its
            // harness spends that SubProvider's quota, under Muse Code's
            // company.
            .museAgent:    (.museAgent, .muse),
            .devin:        (.devin, .devin),
            .mistralVibe:  (.mistralVibe, .mistralVibe),
            // Session-only harnesses: listed and searchable, no quota claimed.
            .deepSeekHarness: (nil, nil),
            .openCode:     (nil, nil),
            .workBuddy:    (nil, nil),
            .codeBuddy:    (nil, nil)
        ]
        XCTAssertEqual(expected.count, Harness.allCases.count)
        for harness in Harness.allCases {
            guard let pair = expected[harness] else {
                return XCTFail("\(harness) is missing from the expectation table")
            }
            XCTAssertEqual(harness.quotaTool, pair.0, "\(harness) quota tool")
            XCTAssertEqual(harness.company, pair.1, "\(harness) company")
        }
        XCTAssertEqual(Harness.chatgptWork.companyName, "OpenAI")
        XCTAssertEqual(Harness.grokBot.companyName, "SpaceXAI")
        XCTAssertEqual(Harness.antigravity.companyName, "Google AI")
        XCTAssertEqual(Harness.cursor.companyName, "SpaceXAI")
        XCTAssertEqual(Harness.museCode.companyName, "Meta AI")
        XCTAssertEqual(Harness.museAgent.companyName, "Meta AI")
        XCTAssertEqual(Harness.museAgent.displayName, "Muse")
        XCTAssertEqual(Harness.devin.companyName, "Cognition")
        XCTAssertEqual(Harness.mistralVibe.companyName, "Mistral AI")
        XCTAssertEqual(Harness.deepSeekHarness.companyName, "DeepSeek")
        XCTAssertEqual(Harness.openCode.companyName, "OpenCode")
        XCTAssertEqual(Harness.workBuddy.companyName, "Tencent")
        XCTAssertEqual(Harness.codeBuddy.companyName, "Tencent")
    }

    /// The four harnesses kit 0.14 added have sessions but no quota tool, and
    /// nothing on the quota or usage axis may pick them up by accident.
    func testSessionOnlyHarnessesStayOffTheQuotaAxis() {
        let sessionOnly: [Harness] = [.deepSeekHarness, .openCode, .workBuddy, .codeBuddy]
        XCTAssertEqual(Harness.allCases.filter(\.isSessionOnly), sessionOnly)
        for tool in ToolType.allCases {
            XCTAssertTrue(
                Set(Harness.harnesses(forCompany: tool)).isDisjoint(with: sessionOnly),
                "\(tool) must not claim a session-only harness"
            )
            if let harness = Harness.defaultHarness(for: tool) {
                XCTAssertFalse(harness.isSessionOnly, "\(tool) backfills into a session-only harness")
            }
        }
        // A usage filter naming only session-only harnesses narrows to no tool.
        XCTAssertEqual(UsageEventLedger.floorCheckTools(tools: nil, harnesses: sessionOnly), [])
        XCTAssertEqual(UsageEventLedger.floorCheckTools(tools: nil, harnesses: [.openCode, .claudeCode]), [.claude])
    }

    /// Every cost-aware tool has a harness to attribute rows to. The one tool
    /// with a harness and no cost is Muse: its sessions are listed, but its
    /// cache carries no tokens, so no ledger row ever needs the backfill.
    func testDefaultHarnessCoversEveryCostAwareToolAndNothingElse() {
        XCTAssertEqual(Harness.defaultHarness(for: .codex), .codex)
        XCTAssertEqual(Harness.defaultHarness(for: .claude), .claudeCode)
        XCTAssertEqual(Harness.defaultHarness(for: .gemini), .geminiCLI)
        XCTAssertEqual(Harness.defaultHarness(for: .antigravity), .antigravity)
        XCTAssertEqual(Harness.defaultHarness(for: .grok), .grokBuild)
        XCTAssertEqual(Harness.defaultHarness(for: .cursor), .cursor)
        XCTAssertEqual(Harness.defaultHarness(for: .muse), .museCode)
        XCTAssertEqual(Harness.defaultHarness(for: .devin), .devin)
        XCTAssertEqual(Harness.defaultHarness(for: .mistralVibe), .mistralVibe)
        XCTAssertEqual(Harness.defaultHarness(for: .museAgent), .museAgent)
        XCTAssertFalse(ToolType.museAgent.supportsTokenCost)

        for tool in ToolType.allCases where tool != .museAgent {
            if tool.supportsTokenCost {
                XCTAssertNotNil(
                    Harness.defaultHarness(for: tool),
                    "\(tool) is scanned for cost and needs a harness to attribute rows to"
                )
            } else {
                XCTAssertNil(Harness.defaultHarness(for: tool), "\(tool) has no local harness")
            }
        }
    }

    func testHarnessesGroupUnderTheirCompanyRepresentative() {
        XCTAssertEqual(Harness.harnesses(forCompany: .codex), [.codex, .chatgptWork])
        XCTAssertEqual(Harness.harnesses(forCompany: .claude), [.claudeCode, .claudeCowork])
        XCTAssertEqual(Harness.harnesses(forCompany: .gemini), [.geminiCLI, .antigravity])
        XCTAssertEqual(Harness.harnesses(forCompany: .grok), [.grokBuild, .cursor, .grokBot])
        XCTAssertEqual(Harness.harnesses(forCompany: .muse), [.museCode, .museAgent])
        XCTAssertEqual(Harness.harnesses(forCompany: .museAgent), [.museCode, .museAgent])
        // A non-representative member resolves to the same company list.
        XCTAssertEqual(
            Harness.harnesses(forCompany: .cursor),
            Harness.harnesses(forCompany: .grok)
        )
        XCTAssertTrue(Harness.harnesses(forCompany: .warp).isEmpty)
    }

    /// The filter rows on Sessions and Usage Stats are harness-primary: the
    /// company is a section head that toggles its members, so the group has to
    /// carry the members in display order.
    func testChipGroupsCoverEveryCompanyInOrder() {
        let groups = Harness.chipGroups(companies: ToolType.coreProviderRepresentatives)
        XCTAssertEqual(groups.map(\.company), [.codex, .claude, .gemini, .grok, .muse, .devin, .mistralVibe])
        XCTAssertEqual(
            groups.map(\.harnesses),
            [
                [.codex, .chatgptWork],
                [.claudeCode, .claudeCowork],
                [.geminiCLI, .antigravity],
                [.grokBuild, .cursor, .grokBot],
                [.museCode, .museAgent],
                [.devin],
                [.mistralVibe]
            ]
        )
        XCTAssertEqual(groups.flatMap(\.harnesses), Harness.allCases.filter { !$0.isSessionOnly })
    }

    func testChipGroupsNarrowToTheHarnessesAPageKnowsAbout() {
        let groups = Harness.chipGroups(
            companies: ToolType.coreProviderRepresentatives,
            harnesses: [.cursor, .claudeCode]
        )
        XCTAssertEqual(groups.map(\.company), [.claude, .grok])
        XCTAssertEqual(groups.map(\.harnesses), [[.claudeCode], [.cursor]])
        XCTAssertTrue(
            Harness.chipGroups(
                companies: ToolType.coreProviderRepresentatives,
                harnesses: []
            ).isEmpty
        )
    }

    /// A non-representative member and a company with no harness at all both
    /// have to resolve without producing a duplicate or an empty chip.
    func testChipGroupsNormalizeCompaniesAndDropEmptyOnes() {
        let groups = Harness.chipGroups(companies: [.cursor, .grok, .warp])
        XCTAssertEqual(groups.map(\.company), [.grok])
        XCTAssertEqual(groups.first?.harnesses, [.grokBuild, .cursor, .grokBot])
        XCTAssertEqual(groups.first?.harnessSet, Set([Harness.grokBuild, .cursor, .grokBot]))
    }

    /// Grok Bot's runs happen on xAI's servers, so it has no local tokens at
    /// all and must never become the harness a cost row is attributed to —
    /// not even for Cursor, whose adapter carries its quota bucket.
    func testGrokBotIsNeverADefaultCostHarness() {
        for tool in ToolType.allCases {
            XCTAssertNotEqual(Harness.defaultHarness(for: tool), .grokBot, "\(tool)")
        }
    }
}
