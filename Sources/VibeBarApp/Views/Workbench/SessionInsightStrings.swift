import Foundation
import VibeBarCore

/// Copy for the session intelligence features (session status, work
/// categories, project suggestions, skill diagnostics and their settings)
/// that the pinned `vibe-bar-i18n` catalogue does not have keys for yet.
///
/// The same stop-gap as `SessionPageStrings`: each member names the
/// catalogue key it is meant to become, carries the English and Simplified
/// Chinese text, and follows `AppLocalization`'s resolved language on every
/// read. When the keys land, replace the call sites with the `L10n` members
/// and delete this file. It is deliberately not in
/// `Scripts/lint_localization.py`'s manifest: every literal in it is already
/// paired, and the call sites in migrated files hold no literal.
enum SessionInsightStrings {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    // MARK: Status — workbench.sessions.insights.status.*

    /// workbench.sessions.insights.status.{state}
    static func status(_ state: SessionAttentionState) -> String {
        switch state {
        case .waitingReply: pick("Waiting for your reply", "等我回复")
        case .waitingApproval: pick("Waiting for approval", "等我批准")
        case .running: pick("Running", "进行中")
        case .ended: pick("Ended", "已结束")
        case .error: pick("Error", "出错")
        }
    }

    static func statusSymbol(_ state: SessionAttentionState) -> String {
        switch state {
        case .waitingReply: "bubble.left.and.exclamationmark.bubble.right"
        case .waitingApproval: "hand.raised"
        case .running: "circle.dotted"
        case .ended: "checkmark.circle"
        case .error: "exclamationmark.triangle"
        }
    }

    /// workbench.sessions.insights.status.uncertain
    static var uncertain: String { pick("Uncertain", "不确定") }
    /// workbench.sessions.insights.status.filter
    static var statusFilter: String { pick("Status", "状态") }
    /// workbench.sessions.insights.status.all
    static var statusAll: String { pick("All sessions", "全部会话") }
    /// workbench.sessions.insights.status.needsMe
    static var statusNeedsMe: String { pick("Waiting for me", "等我处理") }
    /// workbench.sessions.insights.status.groupTitle — "Waiting for me ({count})"
    static func waitingGroup(count: Int) -> String { pick("Waiting for me (\(count))", "等我处理（\(count)）") }
    /// workbench.sessions.insights.status.noneWaiting
    static var noneWaiting: String { pick("Nothing is waiting for you.", "没有会话在等你。") }
    /// workbench.sessions.insights.status.byModel
    static var byModel: String { pick("Judged by the decision model", "由决策模型判断") }
    /// workbench.sessions.insights.status.byRules
    static var byRules: String { pick("Judged from the session's structure", "根据会话结构判断") }

    // MARK: Categories — workbench.sessions.insights.category.*

    /// workbench.sessions.insights.category.{category}
    static func category(_ category: SessionWorkCategory?) -> String {
        switch category {
        case .feature: pick("New feature", "新功能")
        case .bugFix: pick("Bug fix", "修 bug")
        case .refactor: pick("Refactor", "重构")
        case .research: pick("Research & reading", "调研/阅读")
        case .ops: pick("Ops & release", "运维/发布")
        case .writing: pick("Writing & docs", "写作/文档")
        case .other: pick("Other", "其他")
        case nil: pick("Uncertain", "不确定")
        }
    }

    /// workbench.sessions.insights.category.title
    static var categoryTitle: String { pick("Spend by kind of work", "钱花在哪类工作上") }
    /// workbench.sessions.insights.category.button
    static var categoryButton: String { pick("Work mix", "工作类别") }
    /// workbench.sessions.insights.category.coverage — "{judged} of {total} listed sessions"
    static func categoryCoverage(judged: Int, total: Int) -> String {
        pick("Covers \(judged) of the \(total) sessions in the list (sessions whose stats are not read yet are left out).",
             "覆盖列表中 \(total) 个会话里的 \(judged) 个（尚未读取统计的会话不计入）。")
    }
    /// workbench.sessions.insights.category.estimated — "{count} estimated"
    static func estimated(_ count: Int) -> String { pick("\(count) estimated", "\(count) 个为估计") }
    /// workbench.sessions.insights.category.estimateNote
    static var estimateNote: String {
        pick("Estimated categories come from title keywords and tool counts; the decision model, when allowed, judges from metadata only.",
             "“估计”的类别来自标题关键词与工具调用计数；若允许，决策模型只依据元数据判断。")
    }
    /// workbench.sessions.insights.category.sessions — "{count} sessions"
    static func sessions(_ count: Int) -> String { pick("\(count) sessions", "\(count) 个会话") }
    /// workbench.sessions.insights.category.lowerBound
    static var lowerBound: String { pick("Some usage could not be priced; costs are a lower bound.", "部分用量无法定价，费用为下限。") }
    /// workbench.sessions.insights.category.empty
    static var categoryEmpty: String { pick("No session stats to group yet.", "暂无可分组的会话统计。") }

    // MARK: Project suggestions — workbench.sessions.insights.project.*

    /// workbench.sessions.insights.project.button — "Project suggestions ({count})"
    static func suggestionsButton(count: Int) -> String { pick("Projects (\(count))", "项目归属（\(count)）") }
    /// workbench.sessions.insights.project.title
    static var suggestionsTitle: String { pick("Sessions outside projects", "项目外会话的归属建议") }
    /// workbench.sessions.insights.project.intro
    static var suggestionsIntro: String {
        pick("Accepting files the session under that project in Vibe Bar only. The session's own files are not changed.",
             "接受后只在 Vibe Bar 内把会话归入该项目，不会改动会话文件本身。")
    }
    /// workbench.sessions.insights.project.suggestion — "Probably {project}"
    static func probably(_ project: String) -> String { pick("Probably \(project)", "可能属于 \(project)") }
    /// workbench.sessions.insights.project.reason.*
    static func reason(_ reason: ProjectAttributionSuggestion.Reason) -> String {
        switch reason {
        case .pathInside: pick("It used files inside this project.", "它使用了该项目内的文件。")
        case .nameMentioned: pick("Its title or first prompt names this project.", "标题或首条提示提到了该项目。")
        case .model: pick("Picked by the decision model from its title and paths.", "由决策模型依据标题与路径选出。")
        }
    }
    /// workbench.sessions.insights.project.accept
    static var accept: String { pick("Accept", "接受") }
    /// workbench.sessions.insights.project.ignore
    static var ignore: String { pick("Ignore", "忽略") }
    /// workbench.sessions.insights.project.none
    static var noSuggestions: String { pick("No suggestions for the sessions in the list.", "列表中的会话暂无建议。") }

    // MARK: Skills — workbench.skills.diagnostics.*

    /// workbench.skills.diagnostics.title
    static var skillsTitle: String { pick("Skill diagnostics", "Skill 诊断") }
    /// workbench.skills.diagnostics.intro
    static var skillsIntro: String {
        pick("Read-only findings from usage counts and descriptions. Nothing here changes a skill.",
             "根据使用计数与描述给出的只读发现，不会改动任何 skill。")
    }
    /// workbench.skills.diagnostics.run
    static var skillsRun: String { pick("Diagnose", "诊断") }
    /// workbench.skills.diagnostics.running
    static var skillsRunning: String { pick("Reading usage…", "正在读取使用记录…") }
    /// workbench.skills.diagnostics.none
    static var skillsNone: String { pick("No findings.", "没有发现问题。") }
    /// workbench.skills.diagnostics.scanned — "Usage from {count} sessions in the last {days} days"
    static func skillsScanned(count: Int, days: Int) -> String {
        pick("Usage from \(count) sessions in the last \(days) days.", "使用记录来自最近 \(days) 天的 \(count) 个会话。")
    }
    /// workbench.skills.diagnostics.scannedPartial — "Usage from {count} sessions since {date}; the window held more"
    static func skillsScannedPartial(count: Int, since: String) -> String {
        pick("Usage from \(count) sessions since \(since) only; the window held more than one scan reads.",
             "使用记录只来自 \(since) 以来的 \(count) 个会话；窗口内会话多于单次扫描上限。")
    }
    /// workbench.skills.diagnostics.windowTooShort — "Usage covers only {days} days; not enough to say a skill was never triggered"
    static func skillsWindowTooShort(days: Int) -> String {
        pick("Usage covers only \(days) days, too short to say a skill was never triggered.",
             "使用记录只覆盖 \(days) 天，不足以判断 skill 是否从未被触发。")
    }
    /// workbench.skills.diagnostics.noUsage
    static var skillsNoUsage: String {
        pick("Too few scanned sessions to judge usage; open Usage Stats once to fill the activity cache.",
             "已扫描的会话太少，无法判断使用情况；可先打开一次用量统计页以填充活动缓存。")
    }

    /// workbench.skills.diagnostics.finding.*
    static func finding(_ kind: SkillFinding.Kind) -> String {
        switch kind {
        case let .neverTriggered(days):
            pick("Never triggered in the last \(days) days.", "最近 \(days) 天从未被触发。")
        case let .overlaps(other):
            pick("Its description overlaps \(other); the agent may pick the wrong one.", "描述与 \(other) 重叠，agent 可能选错。")
        case let .descriptionTooLong(characters):
            pick("Description is \(characters) characters; agents may cut it at 1,024.", "描述长 \(characters) 字符，agent 可能在 1024 处截断。")
        case .missingTrigger:
            pick("Description does not say when to use it.", "描述没有写明何时使用。")
        case let .oftenAbandoned(abandoned, triggered):
            pick("Triggered in \(triggered) sessions; \(abandoned) ended right after it.", "在 \(triggered) 个会话中被触发，其中 \(abandoned) 个随后立即结束。")
        }
    }

    // MARK: Settings — settings.modelEndpoints.insights.*

    /// settings.modelEndpoints.insights.title
    static var settingsTitle: String { pick("Session intelligence", "会话智能") }
    /// settings.modelEndpoints.insights.intro
    static var settingsIntro: String {
        pick("Each feature works from rules on this Mac. When the model layer is on, routed for decisions and allowed the feature's data class, it also asks the decision model for the few cases its rules cannot settle.",
             "每项功能都先在本机用规则判断。只有模型层已开启、已为决策路由并允许该功能的数据类别时，才会就规则无法判断的少数情况询问决策模型。")
    }
    /// settings.modelEndpoints.insights.{feature}
    static func feature(_ purpose: InsightPurpose) -> String {
        switch purpose {
        case .sessionStatus: pick("Session status (“waiting for me”)", "会话状态（“等我处理”）")
        case .workCategory: pick("Work categories and spend by category", "工作类别与按类别的花费")
        case .skillOverlap: pick("Skill diagnostics", "Skill 诊断")
        case .projectAttribution: pick("Project suggestions for sessions outside projects", "项目外会话的归属建议")
        case .memoryJudge, .memoryEmbed: pick("Memory engine uses the decision model", "记忆引擎使用决策模型")
        }
    }
    /// settings.modelEndpoints.insights.sends.{purpose}
    static func sends(_ purpose: InsightPurpose) -> String {
        switch purpose {
        case .sessionStatus:
            pick("May send the end of an agent's last message (at most 600 characters, secrets and emails masked) — Session excerpts. Turn-end notifications use the same judgement, so this is also used when only notifications are on.",
                 "可能发送 agent 最后一条消息的结尾（最多 600 字符，密钥与邮箱已遮蔽）——会话摘录。轮次结束通知使用同一判断，因此只开通知时也会用到。")
        case .workCategory:
            pick("May send titles, project folder names, branch names and action counts — Metadata only.",
                 "可能发送标题、项目文件夹名、分支名与操作计数——仅元数据。")
        case .skillOverlap:
            pick("May send skill names and descriptions — Metadata only.", "可能发送 skill 名称与描述——仅元数据。")
        case .projectAttribution:
            pick("May send a session's title, the paths it used and project folder paths (home shown as ~) — Metadata only.",
                 "可能发送会话标题、使用过的路径与项目文件夹路径（主目录显示为 ~）——仅元数据。")
        case .memoryJudge, .memoryEmbed:
            pick("May send memory note text — Memory notes — including when agents use memory through MCP (memory.search, memory.context, memory.save), within the same daily cap. Embeddings stay off: no configured protocol offers them.",
                 "可能发送记忆笔记文本——记忆笔记——包括 agent 通过 MCP 使用记忆时（memory.search、memory.context、memory.save），同样受每日上限约束。向量检索保持关闭：当前协议均无向量接口。")
        }
    }
    /// settings.modelEndpoints.insights.notifications
    static var notifications: String { pick("Notify when a session starts waiting for me", "会话开始等我处理时发送通知") }
    /// settings.modelEndpoints.insights.notificationsNote
    static var notificationsNote: String {
        pick("Once per turn, and not while you are looking at that session. Uses the same macOS permission as quota alerts.",
             "每一轮只通知一次；正在查看该会话时不通知。与额度提醒共用 macOS 通知权限。")
    }
    /// settings.modelEndpoints.insights.dailyCap
    static var dailyCap: String { pick("Requests per feature per day", "每项功能每日请求上限") }
    /// settings.modelEndpoints.insights.today — "Today: {count}"
    static func today(_ count: Int) -> String { pick("Today: \(count)", "今日：\(count)") }
    /// settings.modelEndpoints.insights.modelReady
    static var modelReady: String { pick("Decision model available", "决策模型可用") }
    /// settings.modelEndpoints.insights.rulesOnly
    static var rulesOnly: String { pick("Rules only", "仅规则") }

    // MARK: Notification — notifications.sessionWaiting.*

    /// notifications.sessionWaiting.title — "{harness} is waiting for you"
    static func notificationTitle(harness: String, state: SessionAttentionState) -> String {
        state == .waitingApproval
            ? pick("\(harness) needs your approval", "\(harness) 等你批准")
            : pick("\(harness) is waiting for your reply", "\(harness) 等你回复")
    }
}
