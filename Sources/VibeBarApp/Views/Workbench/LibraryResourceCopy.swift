import VibeBarCore

/// Copy for the Library's subagent, command, hook, managed-block and
/// agent-provided sections, held here until the shared catalogue
/// (`AstroQore/vibe-bar-i18n`) ships these keys and `Package.swift` pins
/// that tag. Each member names the key it becomes and carries the English
/// and Simplified Chinese text, following `AppLocalization`'s resolved
/// language on every read; replace the member with the `L10n` call then and
/// delete this file. Kept out of `Scripts/lint_localization.py`'s manifest on
/// purpose: every other Library file stays linted and reaches this copy by
/// name.
enum LibraryResourceCopy {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }
    private static func pick(_ english: String, _ chinese: String) -> String { isChinese ? chinese : english }

    // MARK: Subagents and commands

    /// workbench.library.resources
    static var page: String { pick("Agents & commands", "子代理与命令") }
    /// workbench.library.subagents
    static var subagents: String { pick("Subagents", "子代理") }
    /// workbench.library.commands
    static var commands: String { pick("Slash commands", "斜杠命令") }
    /// workbench.library.hooks
    static var hooks: String { pick("Hooks", "Hooks") }
    /// workbench.library.newSubagent
    static var newSubagent: String { pick("New subagent", "新建子代理") }
    /// workbench.library.newCommand
    static var newCommand: String { pick("New command", "新建命令") }
    /// workbench.library.description
    static var description: String { pick("Description", "描述") }
    /// workbench.library.prompt
    static var prompt: String { pick("Prompt", "提示词") }
    /// workbench.library.adopt
    static var adopt: String { pick("Adopt", "采纳") }
    /// workbench.library.adoptHelp
    static var adoptHelp: String {
        pick("Record this file as a Library definition so it can be shared with other agents. The file is not moved or rewritten.",
             "把这个文件登记为资源库定义，以便共享给其他 agent。文件不会被移动或改写。")
    }
    /// workbench.library.emptyResources
    static var empty: String {
        pick("Nothing in the Library yet. Create one, or adopt a file an agent already has.",
             "资源库里还没有内容。新建一个，或采纳某个 agent 已有的文件。")
    }
    /// workbench.library.foundInAgents
    static var foundInAgents: String { pick("Found in agents", "在 agent 中发现") }
    /// workbench.library.willNotInclude — "Sharing to {agent} will not include: {fields}"
    static func willNotInclude(agent: String, fields: String) -> String {
        pick("Sharing to " + agent + " will not include: " + fields, "共享到 " + agent + " 时不包含：" + fields)
    }
    /// workbench.library.keptFor — "Kept only for {agent}: {fields}"
    static func keptFor(agent: String, fields: String) -> String {
        pick("Kept only for " + agent + ": " + fields, "仅为 " + agent + " 保留：" + fields)
    }
    /// workbench.library.confirmDeleteResource — "Delete {name}? …"
    static func confirmDelete(name: String) -> String {
        pick("Delete " + name + "? Copies Vibe Bar manages are removed (backed up first); copies you changed stay.",
             "删除 " + name + "？Vibe Bar 管理的副本会被移除（先备份）；你改过的副本保留。")
    }
    /// workbench.library.hooksFound
    static var hooksReadOnly: String {
        pick("Hooks already in each agent's file. Nothing here is run; credential-like text is hidden.",
             "各 agent 文件里已有的 hooks。这里不会运行任何命令；疑似凭据的文本已隐藏。")
    }
    /// workbench.library.emptyHooks
    static var emptyHooks: String { pick("No hooks found", "未发现 hooks") }
    /// workbench.library.unsupportedFolder — "{agent} no longer reads this folder"
    static func unsupportedFolder(agent: String) -> String {
        pick(agent + " no longer reads this folder", agent + " 已不再读取这个文件夹")
    }
    /// workbench.library.notAvailableFor — "Not available for {agents}"
    static func notAvailableFor(agents: String) -> String { pick("Not available for " + agents, "不适用于 " + agents) }

    // MARK: Hooks — workbench.library.hook.*

    /// workbench.library.hook.section
    static var libraryHooks: String { pick("Library hooks", "资源库 hooks") }
    /// workbench.library.hook.intro
    static var hooksIntro: String {
        pick("A hook makes an agent run a shell command on its own. Each share and each removal shows exactly what will be written and needs your confirmation; nothing is ever shared ahead of time.",
             "Hook 会让 agent 自行执行 shell 命令。每一次共享和撤回都会先展示将写入的全部内容，并需要你确认；不会有“以后都允许”。")
    }
    /// workbench.library.hook.new
    static var newHook: String { pick("New hook", "新建 hook") }
    /// workbench.library.hook.event
    static var hookEvent: String { pick("Event", "事件") }
    /// workbench.library.hook.ownEvent — "{agent}'s own event"
    static func ownEvent(agent: String) -> String { pick(agent + "'s own event", agent + " 的原生事件") }
    /// workbench.library.hook.nativeName
    static var nativeEventName: String { pick("Event name", "事件名") }
    /// workbench.library.hook.matcher
    static var hookMatcher: String { pick("Matcher (optional)", "Matcher（可选）") }
    /// workbench.library.hook.matcherHelp
    static var hookMatcherHelp: String {
        pick("Only for an agent's own event, written as you type it. Portable events run for every tool.",
             "仅用于某个 agent 的原生事件，按原样写入。可移植事件对所有工具生效。")
    }
    /// workbench.library.hook.command
    static var hookCommand: String { pick("Command", "命令") }
    /// workbench.library.hook.timeout
    static var hookTimeout: String { pick("Timeout (seconds, optional)", "超时（秒，可选）") }
    /// workbench.library.hook.event.turnEnd … sessionStart
    static func portableEvent(_ event: AgentHookPortableEvent) -> String {
        switch event {
        case .turnEnd: pick("When a turn ends", "回合结束时")
        case .beforeTool: pick("Before a tool runs", "工具运行前")
        case .afterTool: pick("After a tool runs", "工具运行后")
        case .prompt: pick("When a prompt is sent", "提交提示词时")
        case .sessionStart: pick("When a session starts", "会话开始时")
        }
    }
    /// workbench.library.hook.shareAll
    static var shareAll: String { pick("Share…", "共享…") }
    /// workbench.library.hook.confirmShare
    static var confirmShareTitle: String { pick("Write this hook into these agents?", "将这个 hook 写入以下 agent？") }
    /// workbench.library.hook.confirmWithdraw
    static var confirmWithdrawTitle: String { pick("Remove this hook from the agent?", "从该 agent 移除这个 hook？") }
    /// workbench.library.hook.confirmBody
    static var confirmBody: String {
        pick("The command below is written exactly as shown, and the agent will run it on its own from then on. Only this confirmation allows it.",
             "下面的命令会按原文写入，此后由该 agent 自行执行。仅本次确认有效。")
    }
    /// workbench.library.hook.confirmWrite
    static var confirmWrite: String { pick("Write", "写入") }
    /// workbench.library.hook.confirmRemove
    static var confirmRemove: String { pick("Remove", "移除") }
    /// workbench.library.hook.action.add / update / remove / unchanged / reuse
    static func planAction(_ action: AgentHookPlanItem.Action) -> String {
        switch action {
        case .add: pick("Add", "新增")
        case .update: pick("Update the entry Vibe Bar wrote", "更新 Vibe Bar 写入的条目")
        case .remove: pick("Remove", "移除")
        case .unchanged: pick("Already up to date", "已是最新")
        case .reuse: pick("Already there (yours); nothing written", "已存在（属于你），不写入")
        case .release: pick("Stop managing it", "不再管理")
        case .reuseRemovingOwn:
            pick("Yours already matches; remove the entry Vibe Bar wrote", "你已有相同条目；移除 Vibe Bar 写入的条目")
        }
    }
    /// workbench.library.hook.file
    static var planFile: String { pick("File", "文件") }
    /// workbench.library.hook.allTools
    static var allTools: String { pick("every tool", "所有工具") }
    /// workbench.library.hook.codexReview
    static var codexReviewNote: String {
        pick("Codex runs it only after you trust it: the next time Codex starts it asks you to review new or changed hooks. Vibe Bar never approves hooks for you.",
             "Codex 只会在你信任后运行它：Codex 下次启动时会请你审阅新增或改动的 hooks。Vibe Bar 不会替你批准。")
    }
    /// workbench.library.hook.codexAwaiting
    static var codexAwaiting: String {
        pick("Written — waiting for your approval in Codex (start Codex and choose Review hooks)",
             "已写入，等待你在 Codex 里批准（启动 Codex 并选择 Review hooks）")
    }
    /// workbench.library.hook.codexRecorded
    static var codexRecorded: String {
        pick("Codex has a review record here; it asks again if the command changed",
             "Codex 在此位置有审阅记录；命令变化时会再次询问")
    }
    /// workbench.library.hook.alsoRunBy — "{agents} also run hooks from this file"
    static func alsoRunBy(agents: String) -> String {
        pick(agents + " also run hooks from this file (skipping a command it already has from its own file)",
             agents + " 也会运行此文件里的 hooks（自身文件已有同一命令时跳过）")
    }
    /// workbench.library.hook.modified
    static var hookModified: String {
        pick("You changed or removed this entry, so it is yours; click its circle to stop managing it — the file is left as it is.",
             "这个条目已被你改动或删除，归你所有；点它的圆圈即可放弃管理，文件内容保持原样。")
    }
    /// workbench.library.hook.releaseNote
    static var releaseNote: String {
        pick("The entry Vibe Bar wrote is gone or you changed it. Vibe Bar only forgets it; the file stays exactly as it is.",
             "Vibe Bar 写入的条目已不存在或被你改过。Vibe Bar 只放弃对它的管理，文件内容保持原样。")
    }
    /// workbench.library.hook.outdated
    static var hookOutdated: String {
        pick("Written from an older version; share again to update.", "写入的是旧版本；再次共享以更新。")
    }
    /// workbench.library.hook.savedReshare
    static var hookSavedReshare: String {
        pick("Saved. Agents keep the previous command until you share again.", "已保存。在你再次共享前，各 agent 仍使用之前的命令。")
    }
    /// workbench.library.hook.confirmDelete — "Delete {name}?"
    static func confirmDeleteHook(name: String) -> String {
        pick("Delete " + name + "? Remove it from every agent first.", "删除 " + name + "？请先从所有 agent 撤回。")
    }
    /// workbench.library.hook.empty
    static var emptyLibraryHooks: String { pick("No Library hooks yet.", "资源库还没有 hook。") }

    // MARK: Managed blocks — workbench.library.block.*

    /// workbench.library.block.section
    static var blocks: String { pick("Managed blocks", "受管内容块") }
    /// workbench.library.block.intro
    static var blocksIntro: String {
        pick("A managed block is a marked section Vibe Bar keeps inside an instruction file; the rest of the file stays yours.",
             "受管内容块是 Vibe Bar 在指令文件中维护的一段带标记的内容；文件其余部分归你所有。")
    }
    /// workbench.library.block.new
    static var newBlock: String { pick("New block", "新建内容块") }
    /// workbench.library.block.id
    static var blockID: String { pick("Block id", "块 id") }
    /// workbench.library.block.idHelp
    static var blockIDHelp: String {
        pick("Lowercase letters, digits and -, up to 64 characters.", "小写字母、数字和 -，最多 64 个字符。")
    }
    /// workbench.library.block.content
    static var blockContent: String { pick("Content", "内容") }
    /// workbench.library.block.targets
    static var blockTargets: String { pick("Write into", "写入") }
    /// workbench.library.block.affects — "Read by: {agents}"
    static func blockAffects(agents: String) -> String { pick("Read by: " + agents, "读取者：" + agents) }
    /// workbench.library.block.linked
    static var blockLinked: String {
        pick("This file links to a shared file: the block goes into that file, for every agent reading it. The link stays a link.",
             "该文件链接到共享文件：内容块会写入那个文件，影响所有读取它的 agent。链接保持不变。")
    }
    /// workbench.library.block.modified
    static var blockModified: String { pick("Changed outside Vibe Bar; yours now", "已在 Vibe Bar 之外被改动，现归你所有") }
    /// workbench.library.block.foreign
    static var blockForeign: String { pick("Not written by Vibe Bar", "非 Vibe Bar 写入") }
    /// workbench.library.block.corrupt
    static var blockCorrupt: String {
        pick("Block markers in this file are broken, repeated or nested; nothing is written until they are fixed.",
             "该文件中的块标记损坏、重复或嵌套；修复前不会写入。")
    }
    /// workbench.library.block.removeFrom — "Remove from {file}"
    static func removeBlock(from file: String) -> String { pick("Remove from " + file, "从 " + file + " 移除") }
    /// workbench.library.block.empty
    static var emptyBlocks: String { pick("No managed blocks yet.", "还没有受管内容块。") }
    /// workbench.library.instructions.compatReaders — "{agents} also read this file through a compatibility setting…"
    static func compatReaders(agents: String) -> String {
        pick(agents + " also reads this file while its compatibility setting is on; if both files lead to the shared instructions, it reads them twice. Vibe Bar does not change that setting.",
             agents + " 在兼容开关开启时也会读取此文件；若两处都链到共享指令，内容会被读取两次。Vibe Bar 不会修改该开关。")
    }

    // MARK: Agent-provided content — workbench.library.provided.*

    /// workbench.library.provided.section
    static var provided: String { pick("Loaded by the agent", "由 agent 自己加载") }
    /// workbench.library.provided.intro
    static var providedIntro: String {
        pick("Agents load these from their own built-in folders and plugins. Vibe Bar only lists them: they are not shared, edited or adopted.",
             "这些内容由各 agent 通过自带目录和插件加载。Vibe Bar 只做展示：不共享、不编辑、不采纳。")
    }
    /// workbench.library.provided.builtIn
    static var providedBuiltIn: String { pick("Built in", "内置") }
    /// workbench.library.provided.plugin — "Plugin: {name}"
    static func providedPlugin(_ name: String) -> String { pick("Plugin: " + name, "插件：" + name) }
    /// workbench.library.provided.off
    static var providedOff: String { pick("Off in the agent", "在 agent 中已关闭") }
    /// workbench.library.provided.empty
    static var providedEmpty: String { pick("Nothing found", "未发现") }

    // MARK: Errors — workbench.library.error.*

    /// workbench.library.error.targetBusy
    static var errorTargetBusy: String {
        pick("The agent is saving this file right now; nothing was written. Try again.", "该 agent 正在保存这个文件，未写入任何内容。请重试。")
    }
    /// workbench.library.error.stillShared
    static var errorStillShared: String {
        pick("Still written into an agent; remove it there first.", "仍写在某个 agent 中；请先从那里撤回。")
    }
    /// workbench.library.error.confirmationMismatch
    static var errorConfirmationMismatch: String {
        pick("Something changed since you confirmed; nothing was written. Review it again.", "确认后内容有变化，未写入任何内容。请重新查看。")
    }
    /// workbench.library.error.corruptMarkers
    static var errorCorruptMarkers: String {
        pick("Block markers are broken, repeated or nested; nothing was written.", "块标记损坏、重复或嵌套，未写入任何内容。")
    }
    static var errorRenderedTooLarge: String {
        pick(
            "Written out for this agent, the file would be larger than the Library can read back (512 KB), so nothing was written. Shorten the prompt.",
            "按该智能体的格式写出后，文件会超过资源库能读回的上限（512 KB），因此未写入任何内容。请缩短提示词。"
        )
    }
}
