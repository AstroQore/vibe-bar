import Foundation
import VibeBarCore

/// Copy for the Usage page that the pinned `vibe-bar-i18n` catalogue does not
/// have keys for yet.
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
enum UsagePageStrings {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    // MARK: Request log — workbench.usage.requests.*

    /// workbench.usage.requests.searchPlaceholder
    static var requestSearchPlaceholder: String { pick("Search model, project or session", "搜索模型、项目或会话") }
    /// workbench.usage.requests.searchHelp
    static var requestSearchHelp: String {
        pick(
            "Matches the model, the harness, the project and the session's title. Codex and ChatGPT Work requests carry no session id, so their session titles cannot be matched.",
            "匹配模型、harness、项目与会话标题。Codex 与 ChatGPT Work 的请求不带会话 ID，无法按会话标题匹配。"
        )
    }
    /// workbench.usage.requests.matches — "{count} matches loaded"
    static func requestMatches(count: String) -> String { pick("\(count) matches loaded", "已加载 \(count) 条匹配") }
    /// workbench.usage.requests.noMatches
    static var requestNoMatches: String { pick("No request in this range matches the search", "此范围内没有匹配搜索的请求") }
    /// workbench.usage.requests.searching
    static var requestSearching: String { pick("Searching…", "正在搜索…") }
    /// workbench.usage.requests.searchFurther
    static var requestSearchFurther: String { pick("Search further", "继续搜索") }
    /// workbench.usage.requests.searchedBackTo
    static func requestSearchedBackTo(date: String) -> String {
        pick("No match yet — searched back to \(date). Older requests are not searched yet.",
             "尚未找到匹配 — 已搜索到 \(date)，更早的请求还没有搜索。")
    }
    /// workbench.usage.requests.searchedRows
    static func requestSearchedRows(count: String) -> String {
        pick("No match yet in the \(count) requests searched. More remain to search.",
             "已搜索的 \(count) 条请求中尚未找到匹配，还有更多可继续搜索。")
    }
    /// workbench.usage.requests.failedOnly
    static var requestFailedOnly: String { pick("Failed only", "只看失败") }
    /// workbench.usage.requests.failedOnlyHelp
    static var requestFailedOnlyHelp: String {
        pick(
            "List only the requests the harness logged as failed. They carry no tokens or cost and are never in the totals above. The search and the export apply to this list.",
            "只列出 harness 记录为失败的请求。失败请求不含 token 与费用，也从不计入上方的合计。搜索与导出都作用于这份列表。"
        )
    }
    /// workbench.usage.requests.failedBadge
    static var requestFailedBadge: String { pick("Failed", "失败") }
    /// workbench.usage.requests.noFailed
    static var requestNoFailed: String { pick("No failed request in this range", "此范围内没有失败的请求") }
    /// workbench.usage.requests.failedUnlisted — "{count} older failed requests are counted but no longer listed …"
    static func requestFailedUnlisted(count: String) -> String {
        pick(
            "\(count) failed requests on older days are counted but cannot be listed: those days are kept as daily totals only.",
            "另有 \(count) 条失败请求在更早的日期：这些日期只保留每日合计，只有计数，无法逐条列出。"
        )
    }
    /// workbench.usage.hero.failed — "{count} failed"
    static func heroFailed(count: String) -> String { pick("\(count) failed", "\(count) 次失败") }
    /// workbench.usage.hero.failedHelp
    static var heroFailedHelp: String {
        pick(
            "Requests the harness logged as failed in this range. They are not in the request, token or cost figures.",
            "此范围内 harness 记录为失败的请求。它们不计入请求数、token 与费用。"
        )
    }
    /// workbench.usage.requests.sessionHelp — "Session: {title}"
    static func requestSession(title: String) -> String { pick("Session: \(title)", "会话：\(title)") }

    // MARK: Speed — workbench.usage.requests.speed.*

    /// workbench.usage.requests.speed.kindsHelp — appended to the column help.
    static var speedKindsHelp: String {
        pick(
            "A plain figure is measured: the reply was written over time. ≈ is estimated: the log has no separate first block, so the whole span is used. ≥ is a lower bound: the reply was written in one go, so the real speed is at least this.",
            "无标记为实测：回复是逐段写入的。≈ 为估算：日志里没有单独的首个内容块，只能用整段时长。≥ 为下限：回复一次性写入，真实速度不低于此值。"
        )
    }
    /// The speed column's help: the catalogue's sentence, then the marks.
    static func speedColumnHelp(base: String) -> String { base + "\n\n" + speedKindsHelp }
    /// workbench.usage.requests.speed.measured
    static var speedMeasured: String { pick("Measured from the session log's timestamps", "根据会话日志时间戳实测") }
    /// workbench.usage.requests.speed.estimated
    static var speedEstimated: String {
        pick("Estimated: no separate first block in the log, so waiting time is included", "估算：日志中没有单独的首个内容块，包含了等待时间")
    }
    /// workbench.usage.requests.speed.lowerBound
    static var speedLowerBound: String {
        pick("Lower bound: the reply was written in one go, so the real speed is at least this", "下限：回复一次性写入，真实速度不低于此值")
    }

    // MARK: Export — workbench.usage.export.*

    /// workbench.usage.export.button
    static var exportButton: String { pick("Export CSV…", "导出 CSV…") }
    /// workbench.usage.export.help
    static var exportHelp: String {
        pick("Save every request the current filters and search select as a CSV file", "将当前筛选与搜索选中的全部请求保存为 CSV 文件")
    }
    /// workbench.usage.export.running
    static var exportRunning: String { pick("Exporting…", "正在导出…") }
    /// workbench.usage.export.saved — "Saved {count} requests to {file}."
    static func exportSaved(count: String, file: String) -> String {
        pick("Saved \(count) requests to \(file).", "已将 \(count) 条请求保存到 \(file)。")
    }
    /// workbench.usage.export.truncated — "Saved the first {count} requests to {file}."
    static func exportTruncated(count: String, file: String) -> String {
        pick("Saved the first \(count) requests to \(file).", "已将前 \(count) 条请求保存到 \(file)。")
    }
    /// workbench.usage.export.cancel
    static var exportCancel: String { pick("Cancel export", "取消导出") }
    /// workbench.usage.export.cancelled
    static var exportCancelled: String { pick("Export cancelled; no file was written.", "已取消导出，未写入文件。") }
    /// workbench.usage.export.failed — "The CSV could not be saved: {reason}"
    static func exportFailed(reason: String) -> String {
        pick("The CSV could not be saved: \(reason)", "无法保存 CSV：\(reason)")
    }

    // MARK: Trend — workbench.usage.trend.*

    /// workbench.usage.trend.splitLabel
    static var trendSplitLabel: String { pick("Split bars by", "柱形拆分方式") }
    /// workbench.usage.trend.splitNone
    static var trendSplitNone: String { pick("Total", "合计") }
    /// workbench.usage.trend.splitLoading
    static var trendSplitLoading: String { pick("Reading the split…", "正在读取拆分数据…") }
    /// workbench.usage.trend.otherProjects — the project split's remainder.
    static var trendOtherProjects: String { pick("Other or no project", "其他或无项目") }

    // MARK: Rankings — workbench.usage.ranking.*

    /// workbench.usage.ranking.metricLabel
    static var rankingMetricLabel: String { pick("Rank by", "排序依据") }

    // MARK: Range — workbench.usage.range.*

    /// workbench.usage.range.apply
    static var rangeApply: String { pick("Apply", "应用") }
    /// workbench.usage.range.customHelp — "{days} days, local calendar"
    static func rangeCustomDays(count: Int) -> String {
        pick(count == 1 ? "1 day, local calendar" : "\(count) days, local calendar", "\(count) 天，按本地日历")
    }

    // MARK: Heatmap — workbench.usage.heatmap.*

    /// workbench.usage.heatmap.modeWeek
    static var heatmapModeWeek: String { pick("Week × hour", "星期 × 小时") }
    /// workbench.usage.heatmap.modeYear
    static var heatmapModeYear: String { pick("Past year", "过去一年") }
    /// workbench.usage.heatmap.yearSubtitle
    static var heatmapYearSubtitle: String {
        pick("One cell per local day; blank cells have no record on this Mac", "每格为一个本地日；空白格表示本机没有记录")
    }
    /// workbench.usage.heatmap.yearNoRecord — "{date} · no record"
    static func heatmapYearNoRecord(date: String) -> String { pick("\(date) · no record", "\(date) · 无记录") }
    /// workbench.usage.heatmap.yearCoverage — "Recorded from {date}"
    static func heatmapYearCoverage(date: String) -> String { pick("Recorded from \(date)", "记录始于 \(date)") }
    /// workbench.usage.heatmap.yearLoading
    static var heatmapYearLoading: String { pick("Reading the year…", "正在读取全年数据…") }
    /// workbench.usage.heatmap.yearEmpty
    static var heatmapYearEmpty: String { pick("No usage recorded in the past year", "过去一年没有用量记录") }
    /// workbench.usage.heatmap.modeLabel
    static var heatmapModeLabel: String { pick("Heatmap view", "热力图视图") }

    // MARK: Quotas — workbench.usage.quota.*

    /// workbench.usage.quota.title
    static var quotaTitle: String { pick("Quotas", "额度") }
    /// workbench.usage.quota.cards
    static var quotaCards: String { pick("Cards", "卡片") }
    /// workbench.usage.quota.table
    static var quotaTable: String { pick("Table", "表格") }
    /// workbench.usage.quota.layoutLabel
    static var quotaLayoutLabel: String { pick("Quota layout", "额度布局") }
    /// workbench.usage.quota.modeLabel
    static var quotaModeLabel: String { pick("Show used or remaining", "显示已用或剩余") }
    /// workbench.usage.quota.mask
    static var quotaMask: String { pick("Mask accounts", "隐藏账户名") }
    /// workbench.usage.quota.maskHelp
    static var quotaMaskHelp: String {
        pick("Draw account e-mails and names masked on this page, e.g. for a screenshot", "在本页以遮蔽形式显示账户邮箱与名称，便于截图")
    }
    /// workbench.usage.quota.empty
    static var quotaEmpty: String { pick("No quota has been read on this Mac yet", "本机尚未读取到任何额度") }
    /// workbench.usage.quota.column.account
    static var quotaColumnAccount: String { pick("Account", "账户") }
    /// workbench.usage.quota.column.window
    static var quotaColumnWindow: String { pick("Window", "窗口") }
    /// workbench.usage.quota.column.resets
    static var quotaColumnResets: String { pick("Resets", "重置") }
    /// workbench.usage.quota.countUsed
    static func quotaCountUsed(count: String) -> String { pick("\(count) used", "已用 \(count)") }
    /// workbench.usage.quota.countLeft
    static func quotaCountLeft(count: String) -> String { pick("\(count) left", "剩余 \(count)") }
    /// workbench.usage.quota.countPartial
    static var quotaCountPartial: String { pick("partial", "不完整") }
    /// workbench.usage.quota.unknown
    static var quotaUnknown: String { pick("Unknown", "未知") }
    /// workbench.usage.quota.countHelp
    static var quotaCountHelp: String {
        pick("This allowance reports a count, not a percent: its limit is not known, or its history was not fully read.",
             "此额度只报告次数，没有百分比：上限未知，或历史没有读全。")
    }
}
