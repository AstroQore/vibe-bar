import Foundation
import VibeBarCore

/// Copy for the Sessions page that the pinned `vibe-bar-i18n` catalogue
/// does not have keys for yet.
///
/// Strings belong in that catalogue (`AGENTS.md` § 7.2) and this file is the
/// stop-gap until its keys are tagged and the pin is bumped: each member
/// names the catalogue key it is meant to become, carries the English and
/// Simplified Chinese text, and follows `AppLocalization`'s resolved
/// language on every read — nothing here is stored, so a language change
/// applies at once. When the keys land, replace each member's call sites
/// with the `L10n` member it names and delete this file. It is deliberately
/// not in `Scripts/lint_localization.py`'s manifest: every literal in it is
/// already paired, and the call sites in migrated files hold no literal.
enum SessionPageStrings {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    // MARK: Project buckets — workbench.sessions.project.*

    /// workbench.sessions.project.outside — a session its harness started
    /// outside any project (replaces `project.projectless`).
    static var projectOutside: String { pick("Outside projects", "项目外") }
    /// workbench.sessions.project.noFolder — a session that recorded no
    /// working directory (replaces `project.none`).
    static var projectNone: String { pick("No folder recorded", "未记录工作目录") }

    // MARK: Export — workbench.sessions.export.*

    /// workbench.sessions.export.menu
    static var exportMenu: String { pick("Export Markdown…", "导出 Markdown…") }
    /// workbench.sessions.export.copy
    static var exportCopy: String { pick("Copy as Markdown", "复制为 Markdown") }
    /// workbench.sessions.export.scopeLabel
    static var exportScopeLabel: String { pick("Include", "导出内容") }
    /// workbench.sessions.export.scopeConversation
    static var exportScopeConversation: String { pick("Whole conversation, with tool calls", "完整对话（含工具调用）") }
    /// workbench.sessions.export.scopeMessages
    static var exportScopeMessages: String { pick("Messages only", "仅消息") }
    /// workbench.sessions.export.includeThinking
    static var exportIncludeThinking: String { pick("Include thinking summaries", "包含思考摘要") }
    /// workbench.sessions.export.progress
    static var exportProgress: String { pick("Exporting Markdown…", "正在导出 Markdown…") }
    /// workbench.sessions.export.saved — "Saved {file}."
    static func exportSaved(file: String) -> String { pick("Saved \(file).", "已保存 \(file)。") }
    /// workbench.sessions.export.copied
    static var exportCopied: String { pick("Markdown copied to the clipboard.", "Markdown 已复制到剪贴板。") }
    /// workbench.sessions.export.failed — "The Markdown could not be saved: {reason}"
    static func exportFailed(reason: String) -> String {
        pick("The Markdown could not be saved: \(reason)", "无法保存 Markdown：\(reason)")
    }
    /// workbench.sessions.export.unreadable
    static var exportUnreadable: String {
        pick("This session's log could not be read for export.", "无法读取该会话日志，导出失败。")
    }
    /// workbench.sessions.export.partial — "Only the first {count} messages
    /// of a larger log are included; load the entire transcript to export all of it."
    static func exportPartial(count: String) -> String {
        pick(
            "Only the first \(count) messages of a larger log are included; load the entire transcript to export all of it.",
            "仅包含这份大型日志的前 \(count) 条消息；加载完整对话记录后可导出全部内容。"
        )
    }
    /// workbench.sessions.export.field.harness
    static var exportFieldHarness: String { pick("Harness", "Harness") }
    /// workbench.sessions.export.field.project
    static var exportFieldProject: String { pick("Project folder", "项目目录") }
    /// workbench.sessions.export.field.time
    static var exportFieldTime: String { pick("Time", "时间") }
    /// workbench.sessions.export.field.models
    static var exportFieldModels: String { pick("Models", "模型") }
    /// workbench.sessions.export.field.sessionID
    static var exportFieldSessionID: String { pick("Session ID", "会话 ID") }

    // MARK: List notices — workbench.sessions.empty.* / list.*

    /// workbench.sessions.empty.filtersNoMatchDetail
    static var filtersNoMatchDetail: String {
        pick(
            "No indexed session matches the current harness, date and folder filters. Widen them to see more.",
            "已索引的会话中没有符合当前 harness、时间与目录筛选的会话。放宽筛选即可看到更多。"
        )
    }
    /// workbench.sessions.list.searchCapNotice — "Showing the first {count}
    /// matches. Add words to the search to narrow them."
    static func searchCapNotice(count: String) -> String {
        pick(
            "Showing the first \(count) matches. Add words to the search to narrow them.",
            "仅显示前 \(count) 条匹配。补充搜索词可缩小范围。"
        )
    }
}
