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

    // MARK: Trash — workbench.sessions.trash.*

    /// workbench.sessions.trash.menu (replaces `deleteEllipsis`)
    static var trashMenu: String { pick("Move to Trash…", "移到废纸篓…") }
    /// workbench.sessions.trash.button
    static var trashButton: String { pick("Move to Trash", "移到废纸篓") }
    /// workbench.sessions.trash.countButton — "Move {count} to Trash"
    static func trashCountButton(count: Int) -> String {
        pick("Move \(count) to Trash", "将 \(count) 个移到废纸篓")
    }
    /// workbench.sessions.trash.confirm — "Move {count} session(s) to the Trash?"
    static func trashConfirm(count: Int) -> String {
        pick(count == 1 ? "Move 1 session to the Trash?" : "Move \(count) sessions to the Trash?",
             "将 \(count) 个会话移到废纸篓？")
    }
    /// workbench.sessions.trash.message
    static var trashMessage: String {
        pick(
            "The session logs and their companion files go to the Trash. Until the Trash is emptied you can put them back from there.",
            "会话日志及其附属文件将移到废纸篓。清倒废纸篓之前，都可以从废纸篓中放回原处。"
        )
    }
    /// workbench.sessions.toast.trashed — "Moved {count} session(s) to the Trash. Restore from the Trash if needed."
    static func trashedToast(count: Int) -> String {
        pick(
            (count == 1 ? "Moved 1 session to the Trash." : "Moved \(count) sessions to the Trash.")
                + " Put them back from the Trash if you need them.",
            "已将 \(count) 个会话移到废纸篓，需要时可从废纸篓放回。"
        )
    }
    /// workbench.sessions.toast.trashedPartial — "Moved {trashed} to the Trash, kept {kept}: {reason}"
    static func trashedPartialToast(trashed: Int, kept: Int, reason: String) -> String {
        pick("Moved \(trashed) to the Trash, kept \(kept): \(reason)",
             "已将 \(trashed) 个移到废纸篓，保留 \(kept) 个：\(reason)")
    }
    /// workbench.sessions.trash.unavailableTitle — "{count} session(s) could not go to the Trash"
    static func trashUnavailableTitle(count: Int) -> String {
        pick(count == 1 ? "1 session could not go to the Trash" : "\(count) sessions could not go to the Trash",
             "\(count) 个会话无法移到废纸篓")
    }
    /// workbench.sessions.trash.unavailableMessage
    static var trashUnavailableMessage: String {
        pick(
            "Their disk has no Trash, so nothing was deleted. Delete them permanently instead? This cannot be undone.",
            "它们所在的磁盘没有废纸篓，因此没有删除任何内容。要改为永久删除吗？此操作无法撤销。"
        )
    }
    /// workbench.sessions.trash.deletePermanently
    static var deletePermanently: String { pick("Delete Permanently", "永久删除") }
    /// workbench.sessions.trash.keep
    static var keepSessions: String { pick("Keep Them", "保留") }

    // MARK: Convert — workbench.sessions.convert.*

    private static func name(_ target: SessionConversionTarget) -> String {
        switch target {
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        }
    }

    /// workbench.sessions.convert.menu — "Convert to {harness} Session…"
    static func convertMenu(_ target: SessionConversionTarget) -> String {
        pick("Convert to \(name(target)) Session…", "转为 \(name(target)) 会话…")
    }
    /// workbench.sessions.convert.confirm — "Convert to a {harness} session?"
    static func convertConfirm(_ target: SessionConversionTarget) -> String {
        pick("Convert to a \(name(target)) session?", "转为 \(name(target)) 会话？")
    }
    /// workbench.sessions.convert.message
    static func convertMessage(_ target: SessionConversionTarget) -> String {
        let harness = name(target)
        return pick(
            "Vibe Bar writes a new \(harness) session into \(harness)'s own session folder, with this conversation's messages, working directory and times, so \(harness) can resume it. The original session is left as it is. Tool calls \(harness) has no tool for are carried as text; thinking and encrypted content are not carried.",
            "Vibe Bar 会依据这段对话的消息、工作目录和时间，在 \(harness) 自己的会话目录中新建一个 \(harness) 可续接的会话，原会话保持不变。\(harness) 没有对应工具的工具调用会以文本摘要保留；思考过程与加密内容不会迁移。"
        )
    }
    /// workbench.sessions.convert.button
    static var convertButton: String { pick("Convert", "转换") }
    /// workbench.sessions.convert.progress
    static var convertProgress: String { pick("Converting…", "正在转换…") }
    /// workbench.sessions.convert.doneTitle — "Converted to a {harness} session"
    static func convertDoneTitle(_ target: SessionConversionTarget) -> String {
        pick("Converted to a \(name(target)) session", "已转为 \(name(target)) 会话")
    }
    /// workbench.sessions.convert.doneMessage
    static func convertDoneMessage(_ stats: SessionConversionStats) -> String {
        pick(
            "Kept \(stats.messages) messages and \(stats.toolCallsKept) tool calls with their output. "
                + "Summarized \(stats.toolCallsSummarized) tool calls as text. "
                + "Left out \(stats.omitted) items (thinking, encrypted content, harness context). "
                + "The original session is unchanged.",
            "保留 \(stats.messages) 条消息和 \(stats.toolCallsKept) 个工具调用（含输出）；"
                + "\(stats.toolCallsSummarized) 个工具调用降级为文本摘要；"
                + "未迁移 \(stats.omitted) 项（思考过程、加密内容、harness 上下文）。原会话未改动。"
        )
    }
    /// workbench.sessions.convert.failed — "The session could not be converted: {reason}"
    static func convertFailed(reason: String) -> String {
        pick("The session could not be converted: \(reason)", "无法转换该会话：\(reason)")
    }
    /// workbench.sessions.convert.error.* — the converter's refusals.
    static func convertError(_ error: SessionConversionError) -> String {
        switch error {
        case .unsupportedSource:
            pick("Only Claude Code and Codex sessions can be converted.", "只有 Claude Code 与 Codex 会话可以转换。")
        case .sourceNotVerified:
            pick("The session's log could not be verified; refresh the list and try again.", "无法核验该会话日志，请刷新列表后重试。")
        case .sourceUnreadable:
            pick("The session's log could not be read.", "无法读取该会话日志。")
        case .noWorkingDirectory:
            pick("The session recorded no working directory to resume it in.", "该会话没有记录可续接的工作目录。")
        case .workingDirectoryUnsupported:
            pick("Claude Code cannot resume sessions for a folder path this long.", "该目录路径过长，Claude Code 无法续接。")
        case .nothingToConvert:
            pick("The session has no user message to carry over.", "该会话没有可迁移的用户消息。")
        case let .targetDirectoryMissing(folder):
            pick("The target harness's \(folder) folder does not exist yet; run it once first.",
                 "目标 harness 的 \(folder) 目录尚不存在，请先运行一次。")
        case .targetPathRejected:
            pick("The target session folder is not a plain folder inside the harness's own directory.",
                 "目标会话目录不是 harness 自身目录下的普通文件夹。")
        case .targetExists:
            pick("A session file with the new name already exists; nothing was written.", "同名会话文件已存在，未写入任何内容。")
        case let .writeFailed(reason):
            pick("The new session could not be written: \(reason)", "无法写入新会话：\(reason)")
        case .verificationFailed:
            pick("The new session did not read back correctly and was removed.", "新会话回读校验失败，已移除。")
        }
    }
}
