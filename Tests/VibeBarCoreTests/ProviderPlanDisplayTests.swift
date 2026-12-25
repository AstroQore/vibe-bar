import XCTest
@testable import VibeBarCore

final class ProviderPlanDisplayTests: XCTestCase {
    func testSubscriptionFormatsShareProviderAwareTierAndMultiplier() {
        let examples: [(ToolType, String, [String])] = [
            (.codex, "pro", ["ChatGPT Pro 200", "ChatGPT Pro 200", "Pro 200", "Pro 200", "Pro 200"]),
            (.chatgptChat, "pro_lite", ["ChatGPT Pro 100", "ChatGPT Pro 100", "Pro 100", "Pro 100", "Pro 100"]),
            (.claude, "default_claude_max_20x", ["Claude Ultra 20x", "Claude Ultra", "Ultra", "Ultra 20x", "20x"]),
            (.gemini, "Google AI Ultra 5X", ["Google AI Ultra 5x", "Google AI Ultra", "Ultra", "Ultra 5x", "5x"]),
            (.antigravity, "Google AI Ultra Lite", ["Google AI Ultra Lite", "Google AI Ultra Lite", "Ultra Lite", "Ultra Lite", "Ultra Lite"]),
            (.grok, "supergrok_heavy", ["SuperGrok Heavy", "SuperGrok Heavy", "Heavy", "Heavy", "Heavy"]),
            (.cursor, "Pro+", ["Grok Build Pro+", "Grok Build Pro+", "Pro+", "Pro+", "Pro+"]),
            (.codex, "plus", ["ChatGPT Plus", "ChatGPT Plus", "Plus", "Plus", "Plus"])
        ]
        for (tool, rawPlan, expected) in examples {
            for (format, name) in zip(SubscriptionNameFormat.allCases, expected) {
                XCTAssertEqual(ProviderPlanDisplay.displayName(for: tool, rawPlan: rawPlan, format: format), name,
                               "\(tool) / \(format)")
            }
        }
        for format in SubscriptionNameFormat.allCases {
            XCTAssertNil(ProviderPlanDisplay.displayName(for: .codex, rawPlan: " ", format: format))
            XCTAssertEqual(ProviderPlanDisplay.displayName(for: .grok, rawPlan: "SuperGrok", format: format), "SuperGrok")
            XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "Experimental", format: format),
                           [.full, .name].contains(format) ? "Claude Experimental" : "Experimental")
        }
    }

    func testCodexPlanDisplayHumanizesKnownMachineValues() {
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .codex, rawPlan: "pro"), "ChatGPT Pro 200")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .codex, rawPlan: "prolite"), "ChatGPT Pro 100")
        XCTAssertEqual(
            ProviderPlanDisplay.displayName(for: .codex, rawPlan: "enterprise_cbp_usage_based"),
            "ChatGPT Enterprise CBP Usage Based"
        )
    }

    func testClaudePlanDisplayRecognizesRateLimitTiers() {
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "default_claude_max_20x"), "Claude Ultra 20x")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "claude_pro"), "Claude Pro")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "Claude Enterprise Account"), "Claude Enterprise")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "Experimental"), "Claude Experimental")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .gemini, rawPlan: "Ultra"), "Google AI Ultra")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .antigravity, rawPlan: "Google AI Ultra"), "Google AI Ultra")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .grok, rawPlan: "supergrok_heavy"), "SuperGrok Heavy")
    }

    func testCodexCredentialDecodesPlanAndEmailFromIDToken() throws {
        let jwt = try makeJWT(payload: [
            "email": "person@example.com",
            "https://api.openai.com/auth": [
                "chatgpt_plan_type": "prolite",
                "chatgpt_account_id": "acct_from_token"
            ]
        ])
        let json = """
        {
          "auth_mode": "chatgpt",
          "tokens": {
            "access_token": "access-token",
            "id_token": "\(jwt)"
          }
        }
        """

        let credential = try CodexCredentialReader.decode(jsonString: json, source: .cliDetected)

        XCTAssertEqual(credential.email, "person@example.com")
        XCTAssertEqual(credential.plan, "prolite")
        XCTAssertEqual(credential.accountId, "acct_from_token")
    }

    func testClaudeCredentialDecodesRateLimitTier() throws {
        let json = """
        {
          "claudeAiOauth": {
            "accessToken": "access-token",
            "rateLimitTier": "default_claude_max_20x"
          }
        }
        """

        let credential = try ClaudeCredentialReader.decode(jsonString: json, source: .cliDetected)

        XCTAssertEqual(credential.rateLimitTier, "default_claude_max_20x")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: credential.rateLimitTier), "Claude Ultra 20x")
    }

    func testMiscProviderDisplayNamesUseNormalizedPlanNames() {
        XCTAssertEqual(ToolType.kimi.displayName, "Kimi Coding Plan")
        XCTAssertEqual(ToolType.alibaba.displayName, "Alibaba Bailian Coding Plan")
        XCTAssertEqual(ToolType.alibabaTokenPlan.displayName, "Alibaba Bailian Token Plan")
        XCTAssertEqual(ToolType.tencentHunyuan.displayName, "Tencent Hunyuan Coding Plan")
        XCTAssertEqual(ToolType.tencentTokenPlan.displayName, "Tencent Hunyuan Token Plan")
        XCTAssertEqual(ToolType.volcengine.displayName, "Volcengine Coding Plan")
        XCTAssertEqual(ToolType.mimo.displayName, "Xiaomi MiMo Token Plan")
        XCTAssertEqual(ToolType.minimax.displayName, "MiniMax Token Plan")
        XCTAssertEqual(ToolType.zai.displayName, "Zhipu GLM Coding Plan")
        XCTAssertEqual(ToolType.iflytek.displayName, "iFlytek Spark Coding Plan")
        XCTAssertEqual(ToolType.baiduQianfan.displayName, "Baidu Qianfan Coding Plan")
    }

    /// Misc-provider displayName + menuTitle + subtitle used to share
    /// a strict join invariant (`menuTitle + " " + subtitle == displayName`).
    /// The L1/L2/L3 hierarchy split severed that — menuTitle is now
    /// pure L2 product, displayName is curated per-tool, and the misc
    /// providers have a mix of vendor-prefixed (`Alibaba Bailian
    /// Coding Plan`) and vendor-omitted (`Volcengine Coding Plan`,
    /// where the vendor name `ByteDance` is implicit) display forms.
    /// We keep the assertions for the primary tools only because
    /// they're the ones the user mentally maps to the hierarchy.
    func testPrimaryToolHierarchyLevelsAreDistinct() {
        let tools: [ToolType] = [.codex, .claude, .gemini, .antigravity, .grok, .cursor]
        for tool in tools {
            // L1 vendor and L2 product must not be empty.
            XCTAssertFalse(tool.vendorName.isEmpty, "vendorName for \(tool)")
            XCTAssertFalse(tool.productName.isEmpty, "productName for \(tool)")
            XCTAssertFalse(tool.toolName.isEmpty, "toolName for \(tool)")
            // For the primary tools, statusProviderName = L1 vendor.
            XCTAssertEqual(tool.statusProviderName, tool.vendorName,
                           "statusProviderName should equal vendorName for primary tool \(tool)")
            // menuTitle = L2 product.
            XCTAssertEqual(tool.menuTitle, tool.productName,
                           "menuTitle should equal productName for primary tool \(tool)")
        }
        // Related tools share their L1 owner but remain distinct L2
        // SubProviders inside the combined owner card.
        XCTAssertEqual(ToolType.gemini.vendorName, ToolType.antigravity.vendorName)
        XCTAssertNotEqual(ToolType.gemini.productName, ToolType.antigravity.productName)
        XCTAssertNotEqual(ToolType.grok.productName, ToolType.cursor.productName)
        XCTAssertEqual(ToolType.grok.vendorName, ToolType.cursor.vendorName)
        XCTAssertEqual(ToolType.codex.vendorName, "OpenAI")
        XCTAssertEqual(ToolType.claude.vendorName, "Anthropic")
        XCTAssertEqual(ToolType.gemini.vendorName, "Google AI")
        XCTAssertEqual(ToolType.grok.vendorName, "SpaceXSI")
    }

    func testQuotaSubProviderNamesUseOneCanonicalLevel() {
        XCTAssertEqual(ToolType.codex.quotaSubProviderName(), "ChatGPT Agentic")
        XCTAssertEqual(ToolType.claude.quotaSubProviderName(), "Claude")
        XCTAssertEqual(ToolType.gemini.quotaSubProviderName(), "Gemini Web")
        XCTAssertEqual(ToolType.antigravity.quotaSubProviderName(), "AntiGravity")
        XCTAssertEqual(ToolType.grok.quotaSubProviderName(), "Grok")
        XCTAssertEqual(ToolType.cursor.quotaSubProviderName(), "Grok Build")
        XCTAssertEqual(
            ToolType.cursor.quotaSubProviderName(bucketID: "grok_bot_weekly"),
            "Grok Bot"
        )
    }

    func testTierNamesStayWithinTheirOwningProvider() {
        for (raw, expected) in [("go", "Go"), ("plus", "Plus"), ("prolite", "Pro 100"), ("pro_lite", "Pro 100"), ("pro", "Pro 200")] {
            XCTAssertEqual(ProviderPlanDisplay.displayName(for: .chatgptChat, rawPlan: raw), "ChatGPT " + expected)
        }
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .gemini, rawPlan: "pro"), "Google AI Pro")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .cursor, rawPlan: "pro"), "Pro")
        XCTAssertEqual(ProviderPlanDisplay.claudeDisplayName(rateLimitTier: "default_claude_max_5x"), "Max 5x")
        XCTAssertEqual(ProviderPlanDisplay.claudeDisplayName(rateLimitTier: "default_claude_max_20x"), "Ultra 20x")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "Max"), "Claude Max")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "Max 20x", format: .name), "Claude Ultra")
        XCTAssertEqual(ProviderPlanDisplay.displayName(for: .claude, rawPlan: "Ultra"), "Claude Ultra")
        XCTAssertEqual(ClaudePlan.fromCompatibilityLoginMethod("Max 20x"), .ultra)
        for name in ["supergrok", "supergrok_plus", "supergrok_pro", "supergrok_heavy"] {
            XCTAssertNotNil(ProviderPlanDisplay.displayName(for: .grok, rawPlan: name))
        }
    }

    func testGoogleTierIDDoesNotCollapseUltraLiteOrGuessUnknownTiers() {
        XCTAssertEqual(ProviderPlanDisplay.googleAIPlanName(tierId: "g1-ultra-lite-tier", reportedName: "Google AI Ultra"), "Google AI Ultra Lite")
        XCTAssertEqual(ProviderPlanDisplay.googleAIPlanName(tierId: "g1-ultra-tier", reportedName: "Pro"), "Google AI Ultra")
        XCTAssertEqual(ProviderPlanDisplay.googleAIPlanName(tierId: "g1-pro-tier", reportedName: nil), "Google AI Pro")
        XCTAssertEqual(ProviderPlanDisplay.googleAIPlanName(tierId: "future-tier", reportedName: "Google AI Plus"), "Google AI Plus")
        XCTAssertNil(ProviderPlanDisplay.googleAIPlanName(tierId: "future-tier", reportedName: nil))
        XCTAssertEqual(ProviderPlanDisplay.googleAIPlanName(tierId: "g1-ultra-tier", reportedName: "Google AI Ultra 20x"), "Google AI Ultra 20x")
    }

    private func makeJWT(payload: [String: Any]) throws -> String {
        let headerData = try JSONSerialization.data(withJSONObject: ["alg": "none"])
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        return "\(base64URL(headerData)).\(base64URL(payloadData)).signature"
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
