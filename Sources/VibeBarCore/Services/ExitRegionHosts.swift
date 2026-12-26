import Foundation

/// One host an account request goes to, and whether it can say which country
/// it was reached from.
public struct ExitRegionHost: Hashable, Sendable {
    public let name: String
    /// True when the host answers `/cdn-cgi/trace` (Cloudflare). Proxy rules
    /// are per domain, so no other host can answer for one that does not.
    public let isTraceable: Bool

    static func traceable(_ name: String) -> Self { .init(name: name, isTraceable: true) }
    static func untraceable(_ name: String) -> Self { .init(name: name, isTraceable: false) }

    var traceURL: URL? { URL(string: "https://\(name)/cdn-cgi/trace") }
}

/// Every host each refresh path talks to: quota endpoints, sign-in token
/// refreshes and the pages a hidden web view loads.
///
/// **Keep it in step with the adapters.** `ExitRegionHostTableTests` reads
/// the adapters' sources and fails on a host that is not listed for its tool.
/// Mark a host traceable only after an unauthenticated
/// `curl https://<host>/cdn-cgi/trace` answered 200 with a `loc=` line: a
/// wrong `true` blocks the provider for everyone with a rule, a wrong `false`
/// stops it from being checked.
public enum ExitRegionHosts {
    public static func hosts(for subject: ExitRegionSubject) -> [ExitRegionHost] {
        switch subject {
        case let .tool(tool): hosts(for: tool)
        case .console(.anthropic): [.traceable("platform.claude.com")]
        case .console(.openAI): [.traceable("api.openai.com")]
        case .console(.googleCloud):
            [.untraceable("aistudio.google.com"), .untraceable("alkalimakersuite-pa.clients6.google.com")]
        }
    }

    private static func hosts(for tool: ToolType) -> [ExitRegionHost] {
        switch tool {
        case .codex: [.traceable("chatgpt.com"), .traceable("auth.openai.com")]
        case .chatgptChat: [.traceable("chatgpt.com")]
        case .claude: [.traceable("claude.ai"), .traceable("api.anthropic.com")]
        case .gemini: [.untraceable("gemini.google.com")]
        case .grok: [.traceable("grok.com"), .traceable("cli-chat-proxy.grok.com"), .traceable("auth.x.ai")]
        case .cursor: [.untraceable("cursor.com")]
        // Meta's hosts did not answer when the table was made, so whether
        // they have a trace is not known; they are not verified until it is.
        case .muse: [.untraceable("api.meta.ai")]
        case .museAgent: [.untraceable("muse.ai")]
        case .devin: [.untraceable("app.devin.ai")]
        case .mistralVibe: [.traceable("console.mistral.ai")]
        case .alibaba:
            [.untraceable("bailian.console.aliyun.com"), .untraceable("bailian-cs.console.aliyun.com"),
             .untraceable("modelstudio.console.alibabacloud.com"), .untraceable("bailian-singapore-cs.alibabacloud.com")]
        case .alibabaTokenPlan:
            [.untraceable("bailian.console.aliyun.com"), .untraceable("bailian-cs.console.aliyun.com"),
             .untraceable("modelstudio.console.alibabacloud.com")]
        case .copilot: [.untraceable("api.github.com")]
        case .zai: [.untraceable("api.z.ai"), .untraceable("open.bigmodel.cn")]
        case .minimax:
            [.untraceable("api.minimax.io"), .untraceable("www.minimax.io"),
             .untraceable("api.minimaxi.com"), .untraceable("www.minimaxi.com")]
        case .kimi: [.traceable("www.kimi.com"), .traceable("auth.kimi.com")]
        case .mimo: [.untraceable("mimo.mi.com")]
        case .iflytek: [.untraceable("maas.xfyun.cn")]
        case .tencentHunyuan, .tencentTokenPlan: [.untraceable("console.cloud.tencent.com")]
        case .volcengine: [.untraceable("console.volcengine.com")]
        case .volcengineAgentPlan: [.untraceable("open.volcengineapi.com")]
        case .baiduQianfan: [.untraceable("console.bce.baidu.com")]
        case .openCodeGo: [.traceable("opencode.ai")]
        case .vercelTokenPass: [.untraceable("ai-gateway.vercel.sh")]
        case .kilo: [.untraceable("app.kilo.ai")]
        case .ollama: [.untraceable("ollama.com")]
        case .openRouter: [.traceable("openrouter.ai")]
        case .deepSeek: [.untraceable("api.deepseek.com")]
        case .typeSafe: [.traceable("console.typesafe.ai")]
        case .warp: [.untraceable("app.warp.dev")]
        // Vibe Bar asks another local program (Antigravity's language server
        // or CLI, `kiro-cli`), which makes its own requests.
        case .antigravity, .kiro, .noQuotaHarness: []
        }
    }

    /// The hosts one list covers, each once, in table order.
    public static func hosts(
        in scope: ExitRegionScope, consoles: Set<ConsoleCreditProvider> = []
    ) -> [ExitRegionHost] {
        let company: CompanyID
        switch scope {
        case let .tool(tool): return hosts(for: tool)
        case let .company(id): company = id
        }
        let tools = ToolType.quotaProviderCases
            .filter { !RetiredQuotaProviders.contains($0) }
            .map(ExitRegionSubject.tool)
        let consoles = ConsoleCreditProvider.allCases.filter(consoles.contains).map(ExitRegionSubject.console)
        var seen: Set<ExitRegionHost> = []
        return (tools + consoles)
            .filter { $0.companyKey == company.rawValue }
            .flatMap { hosts(for: $0) }
            .filter { seen.insert($0).inserted }
    }
}
