import Foundation
import VibeBarCore

/// Copy for the Skills upstream-update surfaces that the pinned
/// `vibe-bar-i18n` catalogue does not have keys for yet.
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
enum SkillUpdateStrings {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    // MARK: Badges — workbench.skills.badge.*

    /// workbench.skills.badge.upToDate
    static var badgeUpToDate: String { pick("UP TO DATE", "最新") }
    /// workbench.skills.badge.upstreamRemoved
    static var badgeUpstreamRemoved: String { pick("REMOVED UPSTREAM", "上游已移除") }
    /// workbench.skills.badge.differsFromUpstream
    static var badgeDiffersFromUpstream: String { pick("DIFFERS FROM UPSTREAM", "与上游不同") }
    /// workbench.skills.badge.checkFailed
    static var badgeCheckFailed: String { pick("CAN'T CHECK", "无法检查") }
    /// workbench.skills.badge.tryLater
    static var badgeTryLater: String { pick("TRY LATER", "稍后再试") }

    // MARK: Badge help — workbench.skills.badge.*Help

    /// workbench.skills.badge.upToDateHelp
    static var upToDateHelp: String {
        pick("Matches the repository as of the last check.", "上次检查时与仓库内容一致。")
    }
    /// workbench.skills.badge.updateAvailableHelp
    static var updateAvailableHelp: String {
        pick(
            "The repository has newer content and this copy has no local edits. Updating backs it up first.",
            "仓库有更新的内容，本地副本没有改动。更新前会先备份。"
        )
    }
    /// workbench.skills.badge.updateWithLocalChangesHelp
    static var updateWithLocalChangesHelp: String {
        pick(
            "The repository has newer content, and this copy was edited here. Vibe Bar will not replace the edits unless you choose Update Anyway.",
            "仓库有更新的内容，而本地副本也被改动过。除非你选择「仍然更新」，Vibe Bar 不会覆盖这些改动。"
        )
    }
    /// workbench.skills.badge.locallyModifiedUpstreamHelp
    static var locallyModifiedHelp: String {
        pick(
            "Edited here since it was installed; the repository has not changed.",
            "安装后在本机被改动过；仓库没有变化。"
        )
    }
    /// workbench.skills.badge.upstreamRemovedHelp
    static var upstreamRemovedHelp: String {
        pick(
            "The repository no longer has this skill. Your copy stays as it is.",
            "仓库里已没有这个技能。本地副本保持不变。"
        )
    }
    /// workbench.skills.badge.differsFromUpstreamHelp
    static var differsFromUpstreamHelp: String {
        pick(
            "This copy differs from the repository, and it was installed before Vibe Bar recorded what it installed, so it cannot tell whether the repository changed or the copy was edited. Updating asks first and backs the copy up.",
            "本地副本与仓库不同。它安装于 Vibe Bar 记录安装内容之前，因此无法判断是仓库更新了还是本地被改动了。更新前会先确认并备份。"
        )
    }

    /// workbench.skills.badge.unavailableHelp.*
    static func unavailableHelp(_ reason: SkillUpdateUnavailableReason) -> String {
        switch reason {
        case .sourceUnknown:
            return pick("Its source repository is unknown, so it cannot be checked.", "来源仓库未知，无法检查。")
        case .localCopyUnreadable:
            return pick("The shared copy could not be read, so it was not compared.", "无法读取共享副本，因此没有比较。")
        case .network:
            return pick(
                "The check did not reach GitHub. Nothing is known about updates until it does.",
                "检查没有连上 GitHub。在连上之前，无法得知是否有更新。"
            )
        case .repositoryUnreachable:
            return pick(
                "The repository or branch could not be reached — it may be deleted, renamed, or private.",
                "无法访问该仓库或分支——它可能已被删除、改名或设为私有。"
            )
        case let .rateLimited(retryAfter):
            guard let retryAfter else {
                return pick(
                    "GitHub's limit for unauthenticated requests is used up. Try again later.",
                    "GitHub 未认证请求的额度已用完，请稍后再试。"
                )
            }
            let when = AppLocale.string(retryAfter, dateStyle: .none, timeStyle: .short)
            return pick(
                "GitHub's limit for unauthenticated requests is used up. Try again after \(when).",
                "GitHub 未认证请求的额度已用完，请在 \(when) 之后再试。"
            )
        }
    }

    /// workbench.skills.update.notApplicableLinked / notApplicableLocal
    static func notApplicableHelp(_ eligibility: SkillUpstreamEligibility) -> String {
        switch eligibility {
        case .linked:
            return pick(
                "Linked skills are not updated from a repository: their files belong to the folder they link to.",
                "链接技能不从仓库更新：它的文件属于所链接的文件夹。"
            )
        case .noSource, .tracked:
            return pick(
                "Installed without a repository source, so there is nothing to check for updates.",
                "安装时没有仓库来源，因此无可检查的更新。"
            )
        }
    }

    // MARK: Toolbar — workbench.skills.update.*

    /// workbench.skills.update.all
    static func updateAll(count: Int) -> String {
        pick("Update All · \(AppLocale.number(count))", "全部更新 · \(AppLocale.number(count))")
    }
    /// workbench.skills.update.allHelp
    static var updateAllHelp: String {
        pick(
            "Updates every skill with newer upstream content and no local edits. Each one is backed up first; edited skills are left for you to review.",
            "更新所有上游有新内容且本地未改动的技能。每个都会先备份；有本地改动的技能留给你逐个确认。"
        )
    }
    /// workbench.skills.update.periodic
    static var periodicToggle: String { pick("Check Daily", "每日检查") }
    /// workbench.skills.update.periodicHelp
    static var periodicHelp: String {
        pick(
            "Off by default. When on, Vibe Bar asks GitHub about the repositories your skills came from at most once a day, while the app is idle. It only checks — updating always waits for your click.",
            "默认关闭。开启后，Vibe Bar 每天最多一次、在应用空闲时向 GitHub 查询你的技能来源仓库。它只检查，不会自动更新——更新总是等你点击。"
        )
    }
    /// workbench.skills.update.lastChecked
    static func lastChecked(_ date: Date?) -> String {
        guard let date else { return pick("Never checked", "从未检查") }
        let relative = AppLocale.relativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
        return pick("Checked \(relative)", "检查于\(relative)")
    }
    /// workbench.skills.update.checkHelp
    static var checkHelp: String {
        pick(
            "Asks GitHub whether the repositories your skills came from have changed. Nothing is updated without your confirmation.",
            "向 GitHub 查询技能来源仓库是否有变化。未经你确认，不会更新任何技能。"
        )
    }

    // MARK: Confirmation — workbench.skills.update.confirm*

    /// workbench.skills.update.confirmTitle
    static func confirmTitle(skill: String) -> String {
        pick("\(skill) has local changes", "\(skill) 有本地改动")
    }
    /// workbench.skills.update.confirmTitleUnknown
    static func confirmTitleUnknown(skill: String) -> String {
        pick("\(skill) differs from its repository", "\(skill) 与其仓库不同")
    }
    /// workbench.skills.update.confirmMessage
    static var confirmMessage: String {
        pick(
            "Updating replaces this copy with the repository's version. Your current copy is backed up first and can be restored from Backups.",
            "更新会用仓库版本替换本地副本。当前副本会先备份，可在「备份」中恢复。"
        )
    }
    /// workbench.skills.update.updateAnyway
    static var updateAnyway: String { pick("Update Anyway (Back Up Local Copy)", "仍然更新（备份本地版本）") }

    // MARK: Toasts — workbench.skills.toast.*

    /// workbench.skills.toast.checkIncomplete
    static func checkIncomplete(count: Int) -> String {
        pick(
            "\(AppLocale.number(count)) skill(s) could not be checked — that is unknown, not up to date.",
            "\(AppLocale.number(count)) 个技能无法检查——这表示未知，而非已是最新。"
        )
    }
    /// workbench.skills.toast.checkInconclusive
    static func checkInconclusive(unavailable: Int, baselineUnknown: Int) -> String {
        if unavailable == 0 {
            return pick(
                "\(AppLocale.number(baselineUnknown)) skill(s) differ from their source and Vibe Bar cannot tell which side changed — that is unknown, not up to date.",
                "\(AppLocale.number(baselineUnknown)) 个技能与来源不一致，且无法判断是哪一方改动——这表示未知，而非已是最新。"
            )
        }
        return pick(
            "\(AppLocale.number(unavailable)) skill(s) could not be checked and \(AppLocale.number(baselineUnknown)) differ from their source with no known baseline — that is unknown, not up to date.",
            "\(AppLocale.number(unavailable)) 个技能无法检查，另有 \(AppLocale.number(baselineUnknown)) 个与来源不一致且基线未知——这表示未知，而非已是最新。"
        )
    }
    /// workbench.skills.toast.rateLimited
    static var rateLimited: String {
        pick(
            "GitHub's rate limit was reached. Try again later.",
            "已达到 GitHub 的请求限额，请稍后再试。"
        )
    }
    /// workbench.skills.toast.bulkUpdated
    static func bulkUpdated(updated: Int, skipped: Int, failed: Int) -> String {
        var parts = [pick("Updated \(AppLocale.number(updated))", "已更新 \(AppLocale.number(updated)) 个")]
        if skipped > 0 {
            parts.append(pick(
                "\(AppLocale.number(skipped)) left alone for local changes",
                "\(AppLocale.number(skipped)) 个因有本地改动而保留"
            ))
        }
        if failed > 0 {
            parts.append(pick("\(AppLocale.number(failed)) failed", "\(AppLocale.number(failed)) 个失败"))
        }
        return parts.joined(separator: " · ")
    }
    /// workbench.skills.toast.updateNeedsConfirmation
    static func updateNeedsConfirmation(skill: String) -> String {
        pick(
            "\(skill) has local changes, so it was not updated.",
            "\(skill) 有本地改动，因此没有更新。"
        )
    }
}
