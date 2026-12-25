import XCTest
@testable import VibeBarCore

/// The brand-mark and naming rules moved from the Mac's `ProviderBrandIcon`
/// and `ProviderHierarchy.swift` into `VibeBarSyncKit` (`ProviderMarks.swift`,
/// `ProviderCatalog`). Every table below is what those files answered at
/// 476ee254, before the move, so the move is proven to change nothing a
/// surface draws or titles. A deliberate change to a mark or a name updates
/// the table here in the same commit.
final class ProviderMarkSnapshotTests: XCTestCase {
    /// vendor / product / tool, exactly as `ProviderHierarchyCatalog` held them.
    private let hierarchy: [String: (String, String, String)] = [
        "codex": ("OpenAI", "ChatGPT Agentic", "Codex"),
        "chatgptChat": ("OpenAI", "ChatGPT Chat", "ChatGPT Chat"),
        "claude": ("Anthropic", "Claude", "Claude Code"),
        "gemini": ("Google AI", "Gemini Web", "Gemini Web"),
        "antigravity": ("Google AI", "AntiGravity", "AntiGravity"),
        "grok": ("SpaceXSI", "Grok", "Grok"),
        "copilot": ("GitHub", "Copilot", "GitHub Copilot"),
        "alibaba": ("Alibaba", "Bailian", "Coding Plan"),
        "alibabaTokenPlan": ("Alibaba", "Bailian", "Token Plan"),
        "zai": ("Zhipu", "GLM", "GLM Coding Plan"),
        "minimax": ("MiniMax", "MiniMax", "MiniMax Token Plan"),
        "kimi": ("Moonshot", "Kimi", "Kimi Coding Plan"),
        "cursor": ("SpaceXSI", "Grok Build", "Grok Build"),
        "muse": ("Meta AI", "Muse Code", "Muse Code"),
        "museAgent": ("Meta AI", "Muse", "Muse"),
        "devin": ("Cognition", "Devin", "Devin"),
        "mistralVibe": ("Mistral AI", "Mistral Vibe", "Mistral Vibe"),
        "mimo": ("Xiaomi", "MiMo", "MiMo Token Plan"),
        "iflytek": ("iFlytek", "Spark", "Spark Coding Plan"),
        "tencentHunyuan": ("Tencent", "Hunyuan", "Hunyuan Coding Plan"),
        "tencentTokenPlan": ("Tencent", "Hunyuan", "Hunyuan Token Plan"),
        "volcengine": ("ByteDance", "Doubao", "Doubao Coding Plan"),
        "volcengineAgentPlan": ("ByteDance", "Doubao", "Doubao Agent Plan"),
        "baiduQianfan": ("Baidu", "Qianfan", "Qianfan Coding Plan"),
        "openCodeGo": ("OpenCode", "OpenCode Go", "OpenCode Go"),
        "vercelTokenPass": ("Vercel", "Token Pass", "Vercel Token Pass"),
        "kilo": ("Kilo", "Kilo", "Kilo"),
        "kiro": ("Kiro", "Kiro", "Kiro"),
        "ollama": ("Ollama", "Ollama", "Ollama"),
        "openRouter": ("OpenRouter", "OpenRouter", "OpenRouter"),
        "warp": ("Warp", "Warp", "Warp"),
        "deepSeek": ("DeepSeek", "DeepSeek", "DeepSeek"),
        "typeSafe": ("TypeSafe", "TypeSafe", "TypeSafe"),
        "noQuotaHarness": ("Other harnesses", "Other harnesses", "Other harnesses"),
    ]

    /// Asset name (empty for the tool with no mark), draw scale, and the SF
    /// Symbol `ProviderBrandIcon.fallbackSystemImage(for:)` returned.
    private let toolMarks: [String: (String, Double, String)] = [
        "codex": ("ProviderIcon-codex", 1.25, "sparkle.magnifyingglass"),
        "chatgptChat": ("ProviderIcon-codex", 1.25, "sparkle.magnifyingglass"),
        "claude": ("ProviderIcon-claude", 1.25, "sparkles"),
        "alibaba": ("ProviderIcon-alibaba", 1.0, "cube.transparent"),
        "alibabaTokenPlan": ("ProviderIcon-alibaba", 1.0, "creditcard"),
        "gemini": ("ProviderIcon-gemini", 1.25, "sparkle"),
        "antigravity": ("ProviderIcon-antigravity", 1.25, "arrow.up.forward.app"),
        "grok": ("ProviderIcon-grok", 1.25, "x.circle"),
        "copilot": ("ProviderIcon-copilot", 1.0, "chevron.left.forward.slash.chevron.right"),
        "zai": ("ProviderIcon-zai", 1.0, "z.circle"),
        "minimax": ("ProviderIcon-minimax", 1.0, "function"),
        "kimi": ("ProviderIcon-kimi", 1.0, "moon.stars"),
        "cursor": ("ProviderIcon-cursor", 1.25, "cursorarrow.rays"),
        "muse": ("ProviderIcon-muse", 1.25, "infinity"),
        "museAgent": ("ProviderIcon-museagent", 1.25, "m.circle"),
        "devin": ("ProviderIcon-devin", 1.25, "hexagon"),
        "mistralVibe": ("ProviderIcon-mistral-vibe", 1.25, "square.grid.3x3"),
        "mimo": ("ProviderIcon-mimo", 1.0, "m.square.fill"),
        "iflytek": ("ProviderIcon-iflytek", 1.0, "waveform"),
        "tencentHunyuan": ("ProviderIcon-tencentHunyuan", 1.0, "globe.asia.australia"),
        "tencentTokenPlan": ("ProviderIcon-tencentHunyuan", 1.0, "creditcard.circle"),
        "volcengine": ("ProviderIcon-volcengine", 1.0, "flame.fill"),
        "volcengineAgentPlan": ("ProviderIcon-volcengine", 1.0, "flame.circle.fill"),
        "baiduQianfan": ("ProviderIcon-baiduQianfan", 1.0, "pawprint.fill"),
        "vercelTokenPass": ("ProviderIcon-vercel", 1.0, "triangle.fill"),
        "openCodeGo": ("ProviderIcon-opencodego", 1.0, "terminal"),
        "kilo": ("ProviderIcon-kilo", 1.0, "k.circle.fill"),
        "kiro": ("ProviderIcon-kiro", 1.0, "command"),
        "ollama": ("ProviderIcon-ollama", 1.0, "cloud"),
        "openRouter": ("ProviderIcon-openrouter", 1.0, "point.3.connected.trianglepath.dotted"),
        "warp": ("ProviderIcon-warp", 1.0, "terminal.fill"),
        "deepSeek": ("ProviderIcon-deepseek", 1.0, "fish"),
        "typeSafe": ("ProviderIcon-typesafe", 1.0, "t.square"),
        "noQuotaHarness": ("", 1.36, "terminal"),
    ]

    /// Asset name, fallback symbol, accent tool.
    private let brandMarks: [BrandMark: (String, String, ToolType)] = [
        .spaceXAI: ("ProviderIcon-spacexai", "x.circle", .grok),
        .googleAI: ("ProviderIcon-googleai", "g.circle", .gemini),
        .anthropic: ("ProviderIcon-anthropic", "a.circle", .claude),
        .metaAI: ("ProviderIcon-metaai", "m.circle", .muse),
        .cognition: ("ProviderIcon-cognition", "hexagon", .devin),
        .mistralAI: ("ProviderIcon-mistral", "square.grid.3x3", .mistralVibe),
        .grokBot: ("ProviderIcon-grokbot", "circle.dashed", .grok),
        .xSubscription: ("ProviderIcon-xsubscription", "xmark", .grok),
        .codex: ("ProviderIcon-codex-session", "terminal", .codex),
    ]

    func testEveryToolKeepsItsNames() {
        XCTAssertEqual(hierarchy.count, ToolType.allCases.count)
        for tool in ToolType.allCases {
            guard let expected = hierarchy[tool.rawValue] else {
                XCTFail("no snapshot for \(tool.rawValue)"); continue
            }
            XCTAssertEqual(tool.hierarchy.vendor, expected.0, tool.rawValue)
            XCTAssertEqual(tool.hierarchy.product, expected.1, tool.rawValue)
            XCTAssertEqual(tool.hierarchy.tool, expected.2, tool.rawValue)
            XCTAssertEqual(tool.vendorName, expected.0, tool.rawValue)
            XCTAssertEqual(tool.productName, expected.1, tool.rawValue)
            XCTAssertEqual(tool.toolName, expected.2, tool.rawValue)
        }
    }

    func testSubProviderNamesAreUnchanged() {
        for tool in ToolType.allCases {
            XCTAssertEqual(tool.quotaSubProviderName(), hierarchy[tool.rawValue]?.1, tool.rawValue)
            XCTAssertEqual(tool.quotaSubProviderName(bucketID: "weekly"), hierarchy[tool.rawValue]?.1, tool.rawValue)
            let expected = tool == .cursor ? "Grok Bot" : hierarchy[tool.rawValue]?.1
            XCTAssertEqual(tool.quotaSubProviderName(bucketID: "grok_bot_weekly"), expected, tool.rawValue)
        }
    }

    /// The merged card's title, as a literal: the catalogue derives it from
    /// the ChatGPT product, so comparing it with that product proves nothing
    /// about what the card reads.
    func testChatGPTQuotaTitleIsUnchanged() {
        XCTAssertEqual(ToolType.chatGPTQuotaTitle, "ChatGPT")
    }

    func testCompanyRepresentativesAreUnchanged() {
        XCTAssertEqual(ToolType.coreProviderRepresentatives,
                       [.codex, .claude, .gemini, .grok, .muse, .devin, .mistralVibe])
    }

    func testEveryToolMarkResolvesAsBefore() {
        XCTAssertEqual(toolMarks.count, ToolType.allCases.count)
        for tool in ToolType.allCases {
            guard let expected = toolMarks[tool.rawValue] else {
                XCTFail("no snapshot for \(tool.rawValue)"); continue
            }
            XCTAssertEqual(tool.markResourceName ?? "", expected.0, tool.rawValue)
            XCTAssertEqual(tool.markDrawScale, expected.1, tool.rawValue)
            XCTAssertEqual(tool.markFallbackSymbol, expected.2, tool.rawValue)
            XCTAssertEqual(ProviderMark.tool(tool).resourceName ?? "", expected.0, tool.rawValue)
        }
    }

    func testEveryBrandMarkResolvesAsBefore() {
        XCTAssertEqual(Set(brandMarks.keys), Set(BrandMark.allCases))
        for (mark, expected) in brandMarks {
            XCTAssertEqual(mark.resourceName, expected.0, mark.rawValue)
            XCTAssertEqual(mark.drawScale, 1.25, mark.rawValue)
            XCTAssertEqual(mark.fallbackSymbol, expected.1, mark.rawValue)
            XCTAssertEqual(mark.accentTool, expected.2, mark.rawValue)
        }
    }

    /// `BrandMark.company(for:)` used to switch on the representative tool.
    func testCompanyMarksAreUnchanged() {
        for tool in ToolType.allCases {
            let expected: BrandMark?
            switch tool.coreProviderRepresentative {
            case .claude?: expected = .anthropic
            case .gemini?: expected = .googleAI
            case .grok?: expected = .spaceXAI
            case .muse?: expected = .metaAI
            case .devin?: expected = .cognition
            case .mistralVibe?: expected = .mistralAI
            default: expected = nil
            }
            XCTAssertEqual(BrandMark.company(for: tool), expected, tool.rawValue)
        }
    }

    func testSubProviderMarksAreUnchanged() {
        for tool in ToolType.allCases {
            for bucket in [nil, "weekly", "grok_bot_weekly", "models"] as [String?] {
                let expected: BrandMark? = (tool == .cursor && bucket == "grok_bot_weekly") ? .grokBot : nil
                XCTAssertEqual(BrandMark.subProvider(tool: tool, bucketID: bucket), expected,
                               "\(tool.rawValue) / \(bucket ?? "nil")")
            }
        }
    }

    /// `HarnessBrandIconView`: the harness's own mark, else its quota tool's or
    /// brand tool's, else a placeholder symbol.
    func testEveryHarnessDrawsWhatItDidBefore() {
        let expected: [Harness: ProviderMark] = [
            .codex: .brand(.codex),
            .chatgptWork: .tool(.codex),
            .claudeCode: .tool(.claude),
            .claudeCowork: .tool(.claude),
            .geminiCLI: .tool(.gemini),
            .antigravity: .tool(.antigravity),
            .grokBuild: .tool(.grok),
            .cursor: .tool(.cursor),
            .grokBot: .brand(.grokBot),
            .museCode: .tool(.muse),
            .museAgent: .tool(.museAgent),
            .devin: .tool(.devin),
            .mistralVibe: .tool(.mistralVibe),
            .deepSeekHarness: .symbol("fish"),
            .openCode: .tool(.openCodeGo),
            .workBuddy: .symbol("briefcase"),
            .codeBuddy: .symbol("curlybraces"),
        ]
        XCTAssertEqual(Set(expected.keys), Set(Harness.allCases))
        for harness in Harness.allCases {
            let entry = ProviderCatalog.harness(rawValue: harness.rawValue)
            XCTAssertEqual(entry?.mark, expected[harness], harness.rawValue)
        }
        let placeholders: [Harness: String] = [.deepSeekHarness: "fish", .workBuddy: "briefcase", .codeBuddy: "curlybraces"]
        for harness in Harness.allCases {
            XCTAssertEqual(ProviderCatalog.harness(rawValue: harness.rawValue)?.placeholderSymbol,
                           placeholders[harness] ?? "terminal", harness.rawValue)
        }
    }
}
