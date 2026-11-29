import Foundation
import VibeBarCore

/// Copy for the Memory page and its settings that the pinned `vibe-bar-i18n`
/// catalogue does not have keys for yet.
///
/// Strings belong in that catalogue (`AGENTS.md` § 7.2) and this file is the
/// stop-gap until its keys are tagged and the pin is bumped: each member
/// names the catalogue key it is meant to become, carries the English and
/// Simplified Chinese text, and follows `AppLocalization`'s resolved
/// language on every read. When the keys land, replace each member's call
/// sites with the `L10n` member it names and delete this file. It is
/// deliberately not in `Scripts/lint_localization.py`'s manifest: every
/// literal in it is already paired, and the call sites hold no literal.
enum MemoryStrings {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    // MARK: Page — workbench.memory.*

    /// workbench.memory.title
    static var title: String { pick("Memory", "记忆") }
    /// workbench.memory.subtitle
    static var subtitle: String { pick("One Obsidian vault as every agent's long-term memory", "用一个 Obsidian Vault 作为所有 agent 的长期记忆") }
    /// workbench.memory.status.notes — {count}
    static func noteCount(_ count: Int) -> String { pick("\(count) notes", "\(count) 条笔记") }
    /// workbench.memory.status.off
    static var statusOff: String { pick("Not bound", "未绑定") }

    // MARK: Binding — workbench.memory.binding.*

    /// workbench.memory.binding.title
    static var bindingTitle: String { pick("Vault", "Vault") }
    /// workbench.memory.binding.intro
    static var bindingIntro: String {
        pick(
            "Pick a vault Obsidian already knows. Vibe Bar indexes it, answers agents' memory tools from it, and writes only through those tools.",
            "从 Obsidian 已登记的 Vault 中选择一个。Vibe Bar 为它建立索引、用它回答 agent 的记忆工具，且只通过这些工具写入。"
        )
    }
    /// workbench.memory.binding.choose
    static var choose: String { pick("Choose a vault", "选择 Vault") }
    /// workbench.memory.binding.none
    static var noVaults: String { pick("Obsidian has no registered vaults on this Mac.", "这台 Mac 上的 Obsidian 没有已登记的 Vault。") }
    /// workbench.memory.binding.bind
    static var bind: String { pick("Bind", "绑定") }
    /// workbench.memory.binding.unbind
    static var unbind: String { pick("Unbind", "解除绑定") }
    /// workbench.memory.binding.initialise
    static var initialise: String { pick("Initialise vault", "初始化 Vault") }
    /// workbench.memory.binding.initialiseDetail
    static var initialiseDetail: String {
        pick(
            "This vault is empty. Initialise writes _system/memory.json, the folders and three Bases views. Nothing else is touched.",
            "这个 Vault 是空的。初始化会写入 _system/memory.json、目录结构和三个 Bases 视图，不会改动其他内容。"
        )
    }
    /// workbench.memory.binding.ready
    static var ready: String { pick("Ready", "可用") }
    /// workbench.memory.binding.migration — {reason}
    static func needsMigration(_ reason: String) -> String {
        pick(
            "This vault needs migrating to format 2 (\(reason)). Use the separate migration tool; Vibe Bar does not migrate notes.",
            "这个 Vault 需要迁移到格式 2（\(reason)）。请使用独立的迁移工具；Vibe Bar 不会迁移笔记。"
        )
    }
    /// workbench.memory.binding.missing.registry
    static var missingRegistry: String { pick("The bound vault is no longer in Obsidian's list. Memory is paused.", "已绑定的 Vault 不在 Obsidian 的列表中了，记忆已暂停。") }
    /// workbench.memory.binding.missing.path
    static var missingPath: String { pick("The bound vault's folder is missing. Memory is paused.", "已绑定 Vault 的文件夹不存在，记忆已暂停。") }
    /// workbench.memory.binding.missing.moved
    static var missingMoved: String { pick("The vault moved since it was bound. Bind it again to continue.", "绑定后 Vault 位置已变化，请重新绑定。") }
    /// workbench.memory.binding.missing.demo
    static var missingDemo: String { pick("Demo mode only binds vaults inside the demo home.", "演示模式只能绑定演示目录内的 Vault。") }
    /// workbench.memory.binding.generator.this
    static var generatorThis: String { pick("This Mac writes the daily brief and hub blocks.", "这台 Mac 负责生成每日简报和 hub 受管块。") }
    /// workbench.memory.binding.generator.other
    static var generatorOther: String { pick("Another Mac writes the daily brief and hub blocks.", "另一台 Mac 负责生成每日简报和 hub 受管块。") }
    /// workbench.memory.binding.generator.takeOver
    static var takeOver: String { pick("Make this Mac the generator", "改由这台 Mac 生成") }
    /// workbench.memory.binding.generator.confirm
    static var takeOverConfirm: String {
        pick(
            "Only one Mac should write BRIEF.md and hub blocks. Take over from the other Mac?",
            "同一时间只应有一台 Mac 写 BRIEF.md 和 hub 受管块。确定从另一台 Mac 接管吗？"
        )
    }
    /// workbench.memory.binding.rebuild
    static var rebuild: String { pick("Rebuild index", "重建索引") }
    /// workbench.memory.binding.indexing
    static var indexing: String { pick("Indexing…", "正在索引…") }

    // MARK: Lists — workbench.memory.*

    /// workbench.memory.search.placeholder
    static var searchPlaceholder: String { pick("Search memory", "搜索记忆") }
    /// workbench.memory.recent
    static var recent: String { pick("Recent", "最近") }
    /// workbench.memory.pinned
    static var pinned: String { pick("Pinned", "置顶") }
    /// workbench.memory.review
    static var review: String { pick("Review queue", "待审队列") }
    /// workbench.memory.results
    static var results: String { pick("Results", "搜索结果") }
    /// workbench.memory.empty
    static var empty: String { pick("Nothing here yet.", "暂无内容。") }
    /// workbench.memory.reviewEmpty
    static var reviewEmpty: String { pick("The review queue is empty.", "待审队列为空。") }
    /// workbench.memory.openInObsidian
    static var openInObsidian: String { pick("Open in Obsidian", "在 Obsidian 中打开") }
    /// workbench.memory.preview.loading
    static var loading: String { pick("Loading…", "正在加载…") }
    /// workbench.memory.preview.missing
    static var previewMissing: String { pick("This note is no longer in the index.", "索引中已没有这条笔记。") }

    /// workbench.memory.review.category.* — {category}
    static func category(_ category: MemoryReviewEntry.Category) -> String {
        switch category {
        case .candidate: pick("Candidate", "候选")
        case .conflict: pick("Conflict", "冲突")
        case .stale: pick("Stale", "过期")
        case .oversized: pick("Oversized", "过大")
        case .nonconforming: pick("Non-conforming", "不合规")
        case .duplicate: pick("Duplicate name", "重名")
        case .proposal: pick("Proposal", "建议")
        case .pending: pick("Interrupted write", "写入中断")
        }
    }

    // MARK: Settings — settings.memory.*

    /// settings.memory.title
    static var settingsTitle: String { pick("Shared memory", "共享记忆") }
    /// settings.memory.allowWrite
    static var allowWrite: String { pick("Allow agents to write memory", "允许 agent 写入记忆") }
    /// settings.memory.allowWriteDetail
    static var allowWriteDetail: String {
        pick(
            "memory.save, verify, supersede and forget. They write only into the bound vault: new notes under notes/, named front-matter fields, hub blocks and the brief.",
            "memory.save、verify、supersede 与 forget。它们只写入已绑定的 Vault：notes/ 下的新笔记、被点名的 front matter 字段、hub 受管块和简报。"
        )
    }
    /// settings.memory.dailyBrief
    static var dailyBrief: String { pick("Write the daily brief", "生成每日简报") }
    /// settings.memory.dailyBriefDetail
    static var dailyBriefDetail: String {
        pick(
            "_system/BRIEF.md and hub blocks, once a day, on the generator Mac only. Segregated domains get their own brief inside their folder.",
            "每天一次生成 _system/BRIEF.md 与 hub 受管块，仅在负责生成的 Mac 上执行。隔离域在自己的目录内单独生成简报。"
        )
    }
    /// settings.memory.openPage
    static var openPage: String { pick("Bind a vault on the Workbench Memory page.", "请在 Workbench 的「记忆」页面绑定 Vault。") }
}
