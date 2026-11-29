import Foundation

/// The fixed set of kinds of work a session is filed under.
public enum SessionWorkCategory: String, Codable, CaseIterable, Sendable, Hashable {
    case feature
    case bugFix
    case refactor
    case research
    case ops
    case writing
    case other

    /// What the model reads for each option.
    var modelDescription: String {
        switch self {
        case .feature: "Building something new: a feature, a screen, an endpoint, a capability."
        case .bugFix: "Fixing broken behaviour: a bug, a crash, a failing test, an error."
        case .refactor: "Restructuring existing code without changing behaviour: cleanup, renames, migrations."
        case .research: "Reading, investigating, explaining or reviewing, with few or no edits."
        case .ops: "Operations: builds, releases, deployment, CI, servers, configuration, dependencies."
        case .writing: "Writing prose: documentation, READMEs, posts, translations, specs."
        case .other: "None of the above."
        }
    }
}

/// What a category is decided from: metadata only — no message text.
public struct SessionWorkMetadata: Equatable, Sendable {
    public var key: String
    /// Changes whenever the session's log changes (`SessionFileFingerprint`).
    public var fingerprint: String
    public var title: String?
    /// The project folder's last component, never the full path.
    public var project: String?
    public var gitBranch: String?
    public var prompts: Int
    public var toolCalls: Int
    public var commands: Int
    public var mcpCalls: Int
    public var subagents: Int
    public var failedActions: Int
    public var durationMinutes: Int?

    public init(
        key: String, fingerprint: String, title: String?, project: String?, gitBranch: String?,
        prompts: Int, toolCalls: Int, commands: Int, mcpCalls: Int, subagents: Int,
        failedActions: Int, durationMinutes: Int?
    ) {
        self.key = key
        self.fingerprint = fingerprint
        self.title = title
        self.project = project
        self.gitBranch = gitBranch
        self.prompts = prompts
        self.toolCalls = toolCalls
        self.commands = commands
        self.mcpCalls = mcpCalls
        self.subagents = subagents
        self.failedActions = failedActions
        self.durationMinutes = durationMinutes
    }

    public init(key: String, fingerprint: String, title: String?, projectDir: String?, stats: SessionStats) {
        let minutes = stats.durationMs.map { max(0, $0 / 60_000) }
        self.init(
            key: key, fingerprint: fingerprint, title: title,
            project: projectDir.map { URL(fileURLWithPath: $0).lastPathComponent },
            gitBranch: stats.gitBranch, prompts: stats.promptCount,
            // `toolCallCount` counts every action; the other kinds are subsets.
            toolCalls: max(0, stats.toolCallCount - stats.commandCount - stats.mcpCallCount - stats.subagentCount),
            commands: stats.commandCount, mcpCalls: stats.mcpCallCount, subagents: stats.subagentCount,
            failedActions: stats.failedToolCount, durationMinutes: minutes
        )
    }

    var actions: Int { toolCalls + commands + mcpCalls + subagents }
}

public struct SessionWorkCategoryVerdict: Codable, Equatable, Sendable, Hashable {
    public var category: SessionWorkCategory
    public var confidence: Double
    public var source: InsightSource
    /// The log fingerprint the verdict was made for; a different one means
    /// the session has new content and is judged again.
    public var fingerprint: String
    public var decidedAt: Date
    /// The model was asked at this fingerprint (whatever it answered), so it
    /// is not asked again until the session changes.
    public var modelChecked: Bool

    public init(
        category: SessionWorkCategory, confidence: Double, source: InsightSource,
        fingerprint: String, decidedAt: Date, modelChecked: Bool = false
    ) {
        self.category = category
        self.confidence = confidence
        self.source = source
        self.fingerprint = fingerprint
        self.decidedAt = decidedAt
        self.modelChecked = modelChecked
    }

    /// A rule's guess: shown as an estimate.
    public var isEstimate: Bool { source == .rule }
    public var isUncertain: Bool { InsightConfidence.isUncertain(confidence) }
}

/// Title and branch keywords, then the shape of the work.
public enum SessionWorkCategoryRules {
    static let keywords: [(SessionWorkCategory, [String])] = [
        (.bugFix, ["fix", "fixes", "fixed", "bug", "bugs", "crash", "crashes", "error", "errors", "broken", "regression",
                   "failing", "fails", "hotfix", "issue", "修复", "报错", "崩溃", "错误", "故障", "异常"]),
        (.refactor, ["refactor", "refactoring", "rename", "cleanup", "clean", "restructure", "simplify", "migrate",
                     "migration", "extract", "dedupe", "重构", "整理", "清理", "迁移", "拆分"]),
        (.ops, ["release", "deploy", "deployment", "ci", "build", "publish", "bump", "version", "server", "docker",
                "nginx", "install", "upgrade", "config", "pipeline", "workflow", "发布", "部署", "上线", "构建", "服务器", "配置", "升级"]),
        (.writing, ["doc", "docs", "readme", "documentation", "write", "writing", "blog", "post", "translate",
                    "translation", "spec", "changelog", "文档", "翻译", "文章", "说明"]),
        (.research, ["investigate", "explain", "research", "review", "why", "how", "understand", "analyze",
                     "analyse", "audit", "explore", "read", "compare", "调研", "研究", "分析", "解释", "为什么", "怎么", "看看", "审查", "排查"]),
        (.feature, ["add", "adds", "implement", "feature", "support", "create", "build", "new", "introduce",
                    "enable", "新增", "添加", "实现", "功能", "支持", "新建"]),
    ]

    public static func classify(_ metadata: SessionWorkMetadata, now: Date) -> SessionWorkCategoryVerdict {
        func verdict(_ category: SessionWorkCategory, _ confidence: Double) -> SessionWorkCategoryVerdict {
            SessionWorkCategoryVerdict(category: category, confidence: confidence, source: .rule, fingerprint: metadata.fingerprint, decidedAt: now)
        }
        // A branch prefix is the user's own label.
        if let branch = metadata.gitBranch?.lowercased(), let slash = branch.firstIndex(of: "/") {
            switch String(branch[..<slash]) {
            case "fix", "bugfix", "hotfix": return verdict(.bugFix, InsightConfidence.ruleLikely)
            case "feat", "feature": return verdict(.feature, InsightConfidence.ruleLikely)
            case "refactor": return verdict(.refactor, InsightConfidence.ruleLikely)
            case "docs", "doc": return verdict(.writing, InsightConfidence.ruleLikely)
            case "release", "ci", "build": return verdict(.ops, InsightConfidence.ruleLikely)
            default: break
            }
        }
        let title = (metadata.title ?? "").lowercased()
        let words = Set(InsightText.words(title, minimumLength: 2))
        var scores: [SessionWorkCategory: Int] = [:]
        for (category, list) in keywords {
            for keyword in list where keyword.unicodeScalars.contains(where: { $0.value > 0x2E7F }) ? title.contains(keyword) : words.contains(keyword) {
                scores[category, default: 0] += 1
            }
        }
        if let best = scores.max(by: { lhs, rhs in
            lhs.value == rhs.value ? order(lhs.key) > order(rhs.key) : lhs.value < rhs.value
        }) {
            let runnerUp = scores.filter { $0.key != best.key }.map(\.value).max() ?? 0
            return verdict(best.key, best.value > runnerUp ? InsightConfidence.ruleLikely - 0.05 : InsightConfidence.ruleWeak)
        }
        // No words to go on: the shape of the work.
        if metadata.actions == 0 { return verdict(.research, InsightConfidence.ruleWeak) }
        if metadata.commands * 10 >= metadata.actions * 7, metadata.prompts <= 3 {
            return verdict(.ops, InsightConfidence.ruleWeak)
        }
        return verdict(.other, InsightConfidence.ruleWeak - 0.1)
    }

    /// Ties go to the category listed first in `keywords`.
    private static func order(_ category: SessionWorkCategory) -> Int {
        keywords.firstIndex { $0.0 == category } ?? keywords.count
    }
}

/// The batched model question for categories.
public enum SessionWorkCategoryModel {
    public static let batchSize = 10

    public static func request(for items: [SessionWorkMetadata]) -> DecisionRequest {
        var state: [String: JSONValue] = [:]
        var questions: [DecisionQuestion] = []
        let options = SessionWorkCategory.allCases.map { DecisionOption($0.rawValue, description: $0.modelDescription) }
        for (offset, item) in items.enumerated() {
            let field = "s\(offset)"
            var fields: [String: JSONValue] = [
                "prompts": .number(Double(item.prompts)),
                "file_tool_calls": .number(Double(item.toolCalls)),
                "shell_commands": .number(Double(item.commands)),
                "mcp_calls": .number(Double(item.mcpCalls)),
                "subagents": .number(Double(item.subagents)),
                "failed_actions": .number(Double(item.failedActions)),
            ]
            if let title = InsightText.excerpt(item.title, limit: 160) { fields["title"] = .string(title) }
            if let project = InsightText.excerpt(item.project, limit: 60) { fields["project"] = .string(project) }
            if let branch = InsightText.excerpt(item.gitBranch, limit: 60) { fields["git_branch"] = .string(branch) }
            if let minutes = item.durationMinutes { fields["minutes"] = .number(Double(minutes)) }
            state[field] = .object(fields)
            questions.append(.choice(
                field,
                "`\(field)` describes one AI coding-agent session by its title, project, git branch and counts of the actions it took. What kind of work was the session mainly doing?",
                options: options
            ))
        }
        return DecisionRequest(state: .object(state), questions: questions)
    }

    public static func apply(
        _ response: DecisionResponse,
        index: Int,
        to verdict: SessionWorkCategoryVerdict
    ) -> SessionWorkCategoryVerdict {
        guard let answer = response.choice("s\(index)"),
              let category = SessionWorkCategory(rawValue: answer.option),
              answer.probability >= InsightConfidence.modelAnswer
        else { return verdict }
        var out = verdict
        out.category = category
        out.confidence = answer.probability
        out.source = .model
        return out
    }
}

/// Spend and tokens per category: the read-only query behind the card.
public struct SessionWorkCategoryReport: Equatable, Sendable {
    public struct Row: Equatable, Sendable, Identifiable {
        /// `nil` is the "uncertain" bucket.
        public var category: SessionWorkCategory?
        public var sessions: Int
        /// Sessions whose category is a rule's estimate.
        public var estimated: Int
        public var costUSD: Double
        public var tokens: Int
        /// Some sessions had usage that could not be priced.
        public var costIsLowerBound: Bool

        public var id: String { category?.rawValue ?? "uncertain" }
    }

    public struct Entry: Equatable, Sendable {
        public var verdict: SessionWorkCategoryVerdict?
        public var costUSD: Double?
        public var tokens: Int
        public var hasUnpricedUsage: Bool

        public init(verdict: SessionWorkCategoryVerdict?, costUSD: Double?, tokens: Int, hasUnpricedUsage: Bool = false) {
            self.verdict = verdict
            self.costUSD = costUSD
            self.tokens = tokens
            self.hasUnpricedUsage = hasUnpricedUsage
        }
    }

    public var rows: [Row]
    public var sessions: Int
    public var totalCostUSD: Double
    public var totalTokens: Int

    /// Rows sorted by cost, then tokens; an uncertain or unjudged session
    /// lands in the uncertain row rather than in a category it may not be.
    public static func build(_ entries: [Entry]) -> SessionWorkCategoryReport {
        var rows: [String: Row] = [:]
        var cost = 0.0
        var tokens = 0
        for entry in entries {
            let category = entry.verdict.flatMap { $0.isUncertain ? nil : $0.category }
            let id = category?.rawValue ?? "uncertain"
            var row = rows[id] ?? Row(category: category, sessions: 0, estimated: 0, costUSD: 0, tokens: 0, costIsLowerBound: false)
            row.sessions += 1
            if entry.verdict?.isEstimate ?? true { row.estimated += 1 }
            row.costUSD += max(0, entry.costUSD ?? 0)
            row.tokens += max(0, entry.tokens)
            if entry.hasUnpricedUsage || entry.costUSD == nil && entry.tokens > 0 { row.costIsLowerBound = true }
            rows[id] = row
            cost += max(0, entry.costUSD ?? 0)
            tokens += max(0, entry.tokens)
        }
        let sorted = rows.values.sorted {
            if ($0.category == nil) != ($1.category == nil) { return $1.category == nil }
            if $0.costUSD != $1.costUSD { return $0.costUSD > $1.costUSD }
            if $0.tokens != $1.tokens { return $0.tokens > $1.tokens }
            return $0.id < $1.id
        }
        return SessionWorkCategoryReport(rows: sorted, sessions: entries.count, totalCostUSD: cost, totalTokens: tokens)
    }
}
