/// Names every client shows for a quota-axis tool. They live with the
/// cases so the Mac and the iPhone cannot disagree about what a provider
/// is called.
extension ToolType {
    /// The single hierarchy entry every L1/L2/L3 accessor reads from.
    public var hierarchy: ProviderHierarchy {
        switch self {
        case .codex:            return ProviderHierarchyCatalog.codex
        case .chatgptChat:       return ProviderHierarchyCatalog.chatgptChat
        case .claude:           return ProviderHierarchyCatalog.claude
        case .gemini:           return ProviderHierarchyCatalog.gemini
        case .antigravity:      return ProviderHierarchyCatalog.antigravity
        case .grok:             return ProviderHierarchyCatalog.grok
        case .copilot:          return ProviderHierarchyCatalog.copilot
        case .alibaba:          return ProviderHierarchyCatalog.alibaba
        case .alibabaTokenPlan: return ProviderHierarchyCatalog.alibabaTokenPlan
        case .zai:              return ProviderHierarchyCatalog.zai
        case .minimax:          return ProviderHierarchyCatalog.minimax
        case .kimi:             return ProviderHierarchyCatalog.kimi
        case .cursor:           return ProviderHierarchyCatalog.cursor
        case .muse:             return ProviderHierarchyCatalog.muse
        case .museAgent:        return ProviderHierarchyCatalog.museAgent
        case .devin:            return ProviderHierarchyCatalog.devin
        case .mistralVibe:      return ProviderHierarchyCatalog.mistralVibe
        case .mimo:             return ProviderHierarchyCatalog.mimo
        case .iflytek:          return ProviderHierarchyCatalog.iflytek
        case .tencentHunyuan:   return ProviderHierarchyCatalog.tencentHunyuan
        case .tencentTokenPlan: return ProviderHierarchyCatalog.tencentTokenPlan
        case .volcengine:       return ProviderHierarchyCatalog.volcengine
        case .volcengineAgentPlan: return ProviderHierarchyCatalog.volcengineAgentPlan
        case .baiduQianfan:     return ProviderHierarchyCatalog.baiduQianfan
        case .openCodeGo:       return ProviderHierarchyCatalog.openCodeGo
        case .vercelTokenPass:  return ProviderHierarchyCatalog.vercelTokenPass
        case .kilo:             return ProviderHierarchyCatalog.kilo
        case .kiro:             return ProviderHierarchyCatalog.kiro
        case .ollama:           return ProviderHierarchyCatalog.ollama
        case .openRouter:       return ProviderHierarchyCatalog.openRouter
        case .deepSeek:         return ProviderHierarchyCatalog.deepSeek
        case .typeSafe:         return ProviderHierarchyCatalog.typeSafe
        case .warp:             return ProviderHierarchyCatalog.warp
        case .noQuotaHarness:   return ProviderHierarchyCatalog.noQuotaHarness
        }
    }

    /// Long-form name used by Spotlight-y surfaces (system menu items,
    /// account-list aliases). Primary tools use the L3 tool name from
    /// `hierarchy` directly; misc tools keep their curated long form
    /// because the hierarchy can't capture distinctions like
    /// "Alibaba Bailian Coding Plan" vs "Alibaba Bailian Token Plan".
    public var displayName: String {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .cursor, .muse, .museAgent, .devin, .mistralVibe, .noQuotaHarness:
            return hierarchy.tool
        case .alibaba:          return "Alibaba Bailian Coding Plan"
        case .alibabaTokenPlan: return "Alibaba Bailian Token Plan"
        case .copilot:          return "GitHub - Copilot"
        case .zai:              return "Zhipu GLM Coding Plan"
        case .minimax:          return "MiniMax Token Plan"
        case .kimi:             return "Kimi Coding Plan"
        case .mimo:             return "Xiaomi MiMo Token Plan"
        case .iflytek:          return "iFlytek Spark Coding Plan"
        case .tencentHunyuan:   return "Tencent Hunyuan Coding Plan"
        case .tencentTokenPlan: return "Tencent Hunyuan Token Plan"
        case .volcengine:       return "Volcengine Coding Plan"
        case .volcengineAgentPlan: return "Volcengine Agent Plan"
        case .baiduQianfan:     return "Baidu Qianfan Coding Plan"
        case .openCodeGo:       return "OpenCode Go"
        case .vercelTokenPass:  return "Vercel Token Pass"
        case .kilo:             return "Kilo"
        case .kiro:             return "Kiro"
        case .ollama:           return "Ollama"
        case .openRouter:       return "OpenRouter"
        case .deepSeek:         return hierarchy.tool
        case .typeSafe:         return hierarchy.tool
        case .warp:             return "Warp"
        }
    }
}
