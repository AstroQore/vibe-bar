import Foundation
import VibeBarCore

/// Copy for the Models settings section that the pinned `vibe-bar-i18n`
/// catalogue does not have keys for yet.
///
/// Strings belong in that catalogue (`AGENTS.md` § 7.2) and this file is the
/// stop-gap until its keys are tagged and the pin is bumped: each member
/// names the catalogue key it is meant to become, carries the English and
/// Simplified Chinese text, and follows `AppLocalization`'s resolved
/// language on every read — nothing here is stored, so a language change
/// applies at once. When the keys land, replace each member's call sites
/// with the `L10n` member it names and delete this file. It is deliberately
/// not in `Scripts/lint_localization.py`'s manifest: every literal in it is
/// already paired, and the call sites hold no literal.
///
/// Vendor, product and protocol names (OpenAI, Anthropic, Google, Gemini,
/// TypeSafe, Jev, Chat Completions, Messages, generateContent) are
/// identifiers and stay as their owners spell them in both languages.
enum ModelEndpointStrings {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    // MARK: Section — settings.models.*

    /// settings.section.models
    static var sectionTitle: String { pick("Models", "模型") }
    /// settings.models.intro
    static var intro: String {
        pick(
            "Optional. Lets Vibe Bar features ask a model you configure. Off by default: nothing is sent until you turn this on, add an endpoint, route a use to it and allow a kind of data.",
            "可选功能。让 Vibe Bar 的功能调用你自己配置的模型。默认关闭：只有在你打开开关、添加端点、为用途选择端点并允许某类数据外发之后，才会发送内容。"
        )
    }
    /// settings.models.enable
    static var enable: String { pick("Use models", "启用模型调用") }
    /// settings.models.disclosure
    static var disclosure: String {
        pick(
            "What leaves this Mac: only the text a feature puts in a request, sent to the base URL you entered, with that endpoint's key. Keys stay in the Keychain. Requests and responses are never written to disk or to logs.",
            "离开本机的内容：仅限功能放进请求里的文字，发送到你填写的 Base URL，并附带该端点的密钥。密钥只保存在钥匙串中。请求与响应正文不会写入磁盘或日志。"
        )
    }
    /// settings.models.privacyModeBlocks
    static var privacyModeBlocks: String {
        pick("Privacy mode is on, so nothing is sent — connection tests included.", "隐私模式已开启，不会发送任何内容（包括测试连接）。")
    }
    /// settings.models.demoModeNote
    static var demoModeNote: String {
        pick("Demo mode: nothing is sent and connection tests are simulated.", "演示模式：不会发送任何内容，测试连接为模拟结果。")
    }

    // MARK: Generative endpoints — settings.models.generative.*

    /// settings.models.generative.title
    static var generativeTitle: String { pick("Generative Endpoints", "生成式端点") }
    /// settings.models.generative.intro
    static var generativeIntro: String {
        pick(
            "Models that answer with text. Gemini's OpenAI-compatible entry works as OpenAI-compatible with the base URL https://generativelanguage.googleapis.com/v1beta/openai.",
            "以文本作答的模型。Gemini 的 OpenAI 兼容入口可选 OpenAI 兼容协议，Base URL 填 https://generativelanguage.googleapis.com/v1beta/openai。"
        )
    }
    /// settings.models.generative.add
    static var addEndpoint: String { pick("Add Endpoint", "添加端点") }
    /// settings.models.generative.empty
    static var noEndpoints: String { pick("No endpoints yet.", "尚未添加端点。") }
    /// settings.models.generative.defaultName — {protocol}
    static func defaultEndpointName(protocolName: String) -> String {
        pick("\(protocolName) endpoint", "\(protocolName) 端点")
    }

    /// settings.models.protocol.openAIChat
    static var protocolOpenAI: String { pick("OpenAI-compatible (Chat Completions)", "OpenAI 兼容（Chat Completions）") }
    /// settings.models.protocol.anthropicMessages
    static var protocolAnthropic: String { pick("Anthropic-compatible (Messages)", "Anthropic 兼容（Messages）") }
    /// settings.models.protocol.geminiGenerateContent
    static var protocolGemini: String { pick("Google Gemini (generateContent)", "Google Gemini（generateContent）") }

    static func protocolName(_ value: ModelWireProtocol) -> String {
        switch value {
        case .openAIChat: protocolOpenAI
        case .anthropicMessages: protocolAnthropic
        case .geminiGenerateContent: protocolGemini
        }
    }

    // MARK: Fields — settings.models.field.*

    /// settings.models.field.name
    static var fieldName: String { pick("Name", "名称") }
    /// settings.models.field.protocol
    static var fieldProtocol: String { pick("Protocol", "协议") }
    /// settings.models.field.baseURL
    static var fieldBaseURL: String { pick("Base URL", "Base URL") }
    /// settings.models.field.modelID
    static var fieldModelID: String { pick("Model ID", "模型 ID") }
    /// settings.models.field.apiKey
    static var fieldAPIKey: String { pick("API key", "API 密钥") }
    /// settings.models.field.urlRejected
    static var urlRejected: String {
        pick(
            "Use an https:// URL without a query. Plain http:// is allowed only for localhost, 127.0.0.1 and [::1].",
            "请使用不带查询参数的 https:// 地址。http:// 仅允许 localhost、127.0.0.1 和 [::1]。"
        )
    }
    /// settings.models.key.saved
    static var keySaved: String { pick("Key saved in the Keychain.", "密钥已保存在钥匙串中。") }
    /// settings.models.key.missing
    static var keyMissing: String {
        pick("No key saved. A model server on this Mac can run without one.", "尚未保存密钥。本机上的模型服务可以不填。")
    }
    /// settings.models.key.remove
    static var removeKey: String { pick("Remove key", "移除密钥") }
    /// settings.models.remove
    static var remove: String { pick("Remove", "移除") }

    // MARK: Connection test — settings.models.test.*

    /// settings.models.test.button
    static var testConnection: String { pick("Test Connection", "测试连接") }
    /// settings.models.test.running
    static var testing: String { pick("Testing…", "测试中…") }
    /// settings.models.test.succeeded — {milliseconds}
    static func testSucceeded(milliseconds: String) -> String {
        pick("Connected · \(milliseconds) ms", "连接成功 · \(milliseconds) 毫秒")
    }
    /// settings.models.test.simulated
    static var testSimulated: String { pick("Connected (simulated in demo mode)", "连接成功（演示模式模拟）") }
    /// settings.models.test.failed — {reason} {milliseconds}
    static func testFailed(reason: String, milliseconds: String) -> String {
        pick("\(reason) · \(milliseconds) ms", "\(reason) · \(milliseconds) 毫秒")
    }
    /// settings.models.test.note
    static var testNote: String {
        pick(
            "A test sends one fixed sentence and no data of yours. It works while models are off, and counts as one request.",
            "测试只发送一句固定文字，不含你的任何数据。模型调用关闭时也可测试，并计为一次请求。"
        )
    }

    // MARK: Decision models — settings.models.decision.*

    /// settings.models.decision.title
    static var decisionTitle: String { pick("Decision Models", "决策模型") }
    /// settings.models.decision.intro
    static var decisionIntro: String {
        pick(
            "Models that return typed judgments — a choice, a yes/no probability, or a score — instead of text. Without one, the generative fallback approximates them with an endpoint above.",
            "返回类型化判断（选项、是/否概率或评分）而非文本的模型。没有决策模型时，可用生成式兜底借助上方的端点近似。"
        )
    }
    /// settings.models.decision.add
    static var addProvider: String { pick("Add Provider", "添加提供方") }
    /// settings.models.decision.empty
    static var noProviders: String { pick("No decision models yet.", "尚未添加决策模型。") }
    /// settings.models.decision.kind.typeSafe
    static var kindTypeSafe: String { pick("TypeSafe (Jev)", "TypeSafe（Jev）") }
    /// settings.models.decision.kind.openAI
    static var kindOpenAI: String { pick("OpenAI Decisions", "OpenAI Decisions") }
    /// settings.models.decision.kind.gemini
    static var kindGemini: String { pick("Gemini Decisions", "Gemini Decisions") }
    /// settings.models.decision.kind.fallback
    static var kindFallback: String { pick("Generative fallback", "生成式兜底") }

    static func kindName(_ kind: DecisionProviderKind) -> String {
        switch kind {
        case .typeSafe: kindTypeSafe
        case .openAIDecisions: kindOpenAI
        case .geminiDecisions: kindGemini
        case .generativeFallback: kindFallback
        }
    }

    /// settings.models.decision.fallbackEndpoint
    static var fallbackEndpoint: String { pick("Uses endpoint", "使用端点") }
    /// settings.models.decision.calibrated
    static var calibrated: String { pick("Calibrated probabilities.", "概率经过校准。") }
    /// settings.models.decision.notCalibrated
    static var notCalibrated: String {
        pick("Probabilities are the model's own estimates, not calibrated.", "概率为模型自行估计，未经校准。")
    }

    // MARK: Routing — settings.models.routing.*

    /// settings.models.routing.title
    static var routingTitle: String { pick("Uses", "用途路由") }
    /// settings.models.routing.decision
    static var routeDecision: String { pick("Judgments", "判断类") }
    /// settings.models.routing.generation
    static var routeGeneration: String { pick("Text generation", "生成类") }
    /// settings.models.routing.off
    static var routeOff: String { pick("Off", "关闭") }
    /// settings.models.routing.note
    static var routingNote: String {
        pick("A use set to Off makes every feature that needs it skip that step.", "设为关闭的用途，依赖它的功能会跳过相应步骤。")
    }

    // MARK: Data classes — settings.models.data.*

    /// settings.models.data.title
    static var dataTitle: String { pick("Data That May Be Sent", "允许外发的数据") }
    /// settings.models.data.intro
    static var dataIntro: String {
        pick("Every request names the kind of data it carries. A kind that is off is never sent.", "每个请求都会声明所含数据的类别。未允许的类别永远不会发送。")
    }
    /// settings.models.data.metadataOnly
    static var dataMetadataOnly: String { pick("Metadata only", "仅元数据") }
    /// settings.models.data.metadataOnlyDetail
    static var dataMetadataOnlyDetail: String {
        pick("Counts, tool names, model IDs and times — no text you or an agent wrote.", "计数、工具名、模型 ID 与时间，不含你或代理写下的文字。")
    }
    /// settings.models.data.memoryNote
    static var dataMemoryNote: String { pick("Memory notes", "记忆笔记") }
    /// settings.models.data.memoryNoteDetail
    static var dataMemoryNoteDetail: String {
        pick("Notes Vibe Bar derived and you can read in the app.", "Vibe Bar 整理出、你可以在应用里查看的笔记。")
    }
    /// settings.models.data.sessionExcerpt
    static var dataSessionExcerpt: String { pick("Session excerpts", "会话摘录") }
    /// settings.models.data.sessionExcerptDetail
    static var dataSessionExcerptDetail: String {
        pick("Text quoted from your agent session logs.", "引用自代理会话日志的原文。")
    }

    static func dataClassName(_ value: ModelDataClass) -> String {
        switch value {
        case .metadataOnly: dataMetadataOnly
        case .memoryNote: dataMemoryNote
        case .sessionExcerpt: dataSessionExcerpt
        }
    }

    static func dataClassDetail(_ value: ModelDataClass) -> String {
        switch value {
        case .metadataOnly: dataMetadataOnlyDetail
        case .memoryNote: dataMemoryNoteDetail
        case .sessionExcerpt: dataSessionExcerptDetail
        }
    }

    // MARK: Budget — settings.models.budget.*

    /// settings.models.budget.title
    static var budgetTitle: String { pick("Daily Budget", "每日预算") }
    /// settings.models.budget.requests
    static var budgetRequests: String { pick("Requests per day", "每日请求数") }
    /// settings.models.budget.tokens
    static var budgetTokens: String { pick("Tokens per day", "每日 token 数") }
    /// settings.models.budget.concurrency
    static var budgetConcurrency: String { pick("Concurrent requests", "并发请求数") }
    /// settings.models.budget.timeout
    static var budgetTimeout: String { pick("Timeout (seconds)", "超时（秒）") }
    /// settings.models.budget.today — {requests} {tokens}
    static func budgetToday(requests: String, tokens: String) -> String {
        pick("Today: \(requests) requests · \(tokens) tokens", "今日：\(requests) 次请求 · \(tokens) tokens")
    }
    /// settings.models.budget.exhausted
    static var budgetExhausted: String {
        pick("Today's budget is used up. Calls are refused until tomorrow.", "今日预算已用完，明天之前的调用都会被拒绝。")
    }
    /// settings.models.budget.lastError — {reason} {time}
    static func lastError(reason: String, time: String) -> String {
        pick("Last error: \(reason) · \(time)", "最近错误：\(reason) · \(time)")
    }

    // MARK: Reasons — settings.models.reason.*

    static func reason(_ value: ModelUnavailableReason) -> String {
        switch value {
        /// settings.models.reason.disabled
        case .disabled: pick("Models are off", "模型调用已关闭")
        /// settings.models.reason.notConfigured
        case .notConfigured: pick("Not configured", "尚未配置")
        /// settings.models.reason.notPermitted
        case .notPermitted: pick("This kind of data is not allowed", "该类数据未被允许")
        /// settings.models.reason.privacyMode
        case .privacyMode: pick("Privacy mode is on", "隐私模式已开启")
        /// settings.models.reason.demoMode
        case .demoMode: pick("Demo mode", "演示模式")
        /// settings.models.reason.budgetExhausted
        case .budgetExhausted: pick("Daily budget used up", "今日预算已用完")
        /// settings.models.reason.missingAPIKey
        case .missingAPIKey: pick("No API key saved", "尚未保存 API 密钥")
        /// settings.models.reason.credentialUnavailable
        case .credentialUnavailable: pick("Keychain unavailable", "钥匙串不可用")
        /// settings.models.reason.usageStateUnreadable
        case .usageStateUnreadable: pick("Today's usage record is unreadable; calls resume tomorrow", "今日用量记录无法读取，明天恢复调用")
        /// settings.models.reason.invalidConfiguration
        case .invalidConfiguration: pick("Check the base URL and model ID", "请检查 Base URL 与模型 ID")
        }
    }

    // MARK: Errors — settings.models.error.*

    /// One label per `ModelCallError.category`; also reads the category
    /// string persisted in `model_usage.json`.
    static func errorCategory(_ category: String, status: Int? = nil) -> String {
        switch category {
        /// settings.models.error.authentication
        case "authentication": return pick("API key rejected", "API 密钥被拒绝")
        /// settings.models.error.rateLimited
        case "rateLimited": return pick("Rate limited", "触发限流")
        /// settings.models.error.modelNotFound
        case "modelNotFound": return pick("Model not found", "找不到模型")
        /// settings.models.error.contextLengthExceeded
        case "contextLengthExceeded": return pick("Input too long", "输入超出上下文")
        /// settings.models.error.refused
        case "refused": return pick("Declined by the model", "模型拒绝作答")
        /// settings.models.error.timeout
        case "timeout": return pick("Timed out", "请求超时")
        /// settings.models.error.cancelled
        case "cancelled": return pick("Cancelled", "已取消")
        /// settings.models.error.responseTooLarge
        case "responseTooLarge": return pick("Response too large", "响应过大")
        /// settings.models.error.redirectRefused
        case "redirectRefused": return pick("Redirect refused", "已拒绝重定向")
        /// settings.models.error.network
        case "network": return pick("Network error", "网络错误")
        /// settings.models.error.server — {status}
        case "server": return pick("Server error (HTTP \(status ?? 500))", "服务器错误（HTTP \(status ?? 500)）")
        /// settings.models.error.http — {status}
        case "http": return pick("Request failed (HTTP \(status ?? 0))", "请求失败（HTTP \(status ?? 0)）")
        /// settings.models.error.invalidResponse
        case "invalidResponse": return pick("Unreadable response", "无法解析的响应")
        /// settings.models.error.invalidRequest
        case "invalidRequest": return pick("Invalid request", "请求无效")
        default: return category
        }
    }

    static func error(_ value: ModelCallError) -> String {
        errorCategory(value.category, status: value.status)
    }
}
