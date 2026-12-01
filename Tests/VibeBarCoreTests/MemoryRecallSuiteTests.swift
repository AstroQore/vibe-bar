import XCTest
@testable import VibeBarCore

/// Recall regression suite (`docs/memory-engine.md` § 6): a synthetic vault
/// of five projects plus shared service and harness hubs, Chinese and English
/// titles, a word (`codex`) in most notes, and the real-vault failures
/// reproduced with invented content. No model: the engine must rank well on
/// its own. `testRecallSuiteMetrics` prints precision and recall, then holds
/// the suite to its floor.
final class MemoryRecallSuiteTests: XCTestCase {
    private typealias V = MemoryTestVault

    /// A cwd outside any repository, under a parent folder named like a hub.
    static let scratchCwd = "/Users/example/Documents/Codex/2026-12-01/some-task"

    static func buildVault() throws -> MemoryTestVault {
        let vault = try V()
        var n = 0
        func next() -> String { n += 1; return V.ulid(n) }
        func note(
            _ path: String, _ title: String, kind: String = "fact", scope: String = "global",
            entities: [String] = [], tags: [String] = [], aliases: [String] = [], _ body: String
        ) throws {
            var extra: [String] = []
            if !tags.isEmpty { extra.append("tags: [" + tags.joined(separator: ", ") + "]") }
            if !aliases.isEmpty { extra.append("aliases: [" + aliases.map { "\"\($0)\"" }.joined(separator: ", ") + "]") }
            try vault.write(path, V.note(
                id: next(), title: title, kind: kind, scope: scope, entities: entities, extra: extra, body: body
            ))
        }

        // Hubs: five projects, shared service and harness hubs.
        try note("hubs/vibe-bar.md", "Vibe Bar", kind: "hub", scope: "project:vibe-bar", entities: ["vibe-bar"],
                 "# Vibe Bar\n\nMenu-bar app that shows Codex and Claude Code usage.\n\n<!-- vibebar:begin state -->\n"
                 + (1...30).map { "- Vibe Bar state line \($0) about releases and cards" }.joined(separator: "\n")
                 + "\n<!-- vibebar:end -->\n")
        try note("user/preferences.md", "User preferences", kind: "hub", scope: "global",
                 "# User preferences\n\n" + (1...20).map { "- Preference \($0): keep answers short and in Chinese." }.joined(separator: "\n") + "\n")
        try note("hubs/xiaoq.md", "Xiaoq", kind: "hub", scope: "project:xiaoq", entities: ["xiaoq"],
                 "# Xiaoq\n\n云端秘书 Hub，派工给本地 agent。codex 也在其中。\n")
        try note("hubs/xiaoq-session-visibility.md", "小Q：派工会话的承载与桌面端可见性", kind: "hub",
                 scope: "project:xiaoq-session-visibility", entities: ["xiaoq-session-visibility"],
                 "# 小Q：派工会话的承载与桌面端可见性\n\n派工会话由 Hub 创建，桌面端侧栏要能看到它们。\n")
        try note("hubs/dot-quote0-eink.md", "Dot. Quote/0 墨水屏（MindReset）", kind: "hub", scope: "service:dot-quote0-eink",
                 entities: ["dot-quote0-eink"], aliases: ["Quote/0", "e-ink panel"],
                 "# Dot. Quote/0 墨水屏\n\n296×152 一位色面板；排版参数与同步 loop 的前置条件。\n")
        try note("hubs/provider-web-session-contracts.md", "Claude / Gemini / Antigravity 额度读取的会话契约（2026-11）",
                 kind: "hub", scope: "service:provider-web-session-contracts", entities: ["provider-web-session-contracts"],
                 "# 额度读取的会话契约\n\ncookie 导入、OAuth 兜底，以及 Needs re-login 何时出现。"
                 + String(repeating: "每个提供商的会话读取顺序、失败时的提示与重试间隔都记在这里。", count: 40) + "\n")
        try note("hubs/xai-grok-cli-auth.md", "xAI Grok（Grok Build CLI）登录凭据与 Vibe Bar 续期", kind: "hub",
                 scope: "service:xai-grok-cli-auth", entities: ["xai-grok-cli-auth"],
                 "# Grok 登录凭据\n\nCLI 的凭据六小时后失效，刷新后写回原文件。\n")
        try note("hubs/memory-engine.md", "Memory engine", kind: "hub", scope: "project:memory-engine", entities: ["memory-engine"],
                 aliases: ["记忆引擎", "共享记忆"], "# Memory engine\n\nVault, index and retrieval for shared memory.\n")
        try note("hubs/homelab-ops.md", "Homelab Ops", kind: "hub", scope: "service:homelab-ops", entities: ["homelab-ops"],
                 "# Homelab Ops\n\nSwitches, sensors and the automation panel at home.\n")
        try note("hubs/harness-dispatch.md", "Harness dispatch", kind: "hub", scope: "harness:harness-dispatch",
                 entities: ["harness-dispatch"], "# Harness dispatch\n\nHow one agent hands work to another CLI.\n")
        try note("hubs/codex.md", "Codex", kind: "hub", scope: "harness:codex", entities: ["codex"],
                 "# Codex\n\nThe Codex CLI and app.\n")

        // The original failure's decoy: a home-automation runbook whose only
        // overlap with the task is 的实际 and a changelog line naming codex.
        try note("notes/2026/homelab-switches.md", "Homelab Ops · 2026-11-15 四个触发型虚拟开关的实际复位状态", kind: "runbook",
                 tags: ["runbook", "homelab", "ssh"],
                 "四个虚拟开关在触发后自动复位，面板上的状态以复位后的值为准。\n\n- 2026-11-15 codex: 更新复位脚本。\n")
        // What that task was about.
        try note("notes/2026/dispatch-headless.md", "Claude 派发 Codex 的 headless 启动方式", scope: "harness:harness-dispatch",
                 entities: ["harness-dispatch"],
                 "Claude 用 codex exec 以 headless 方式派发任务，等待完整结果，不接受后台占位。\n")
        try note("notes/2026/headless-sessions.md", "各 harness 的 headless session 存放位置", tags: ["harness", "session"],
                 "Claude Code、Codex 与 Grok 的 headless session 各自写在自己的目录里，按日期分文件夹。\n")
        // Memory engine notes.
        try note("notes/2026/recall-floor.md", "记忆召回的相关性下限", scope: "project:memory-engine", entities: ["memory-engine"],
                 "召回时只保留覆盖任务关键词的笔记；记忆系统不用模型也要判断相关性。\n")
        try note("notes/2026/trigram-short.md", "Trigram index cannot match two-character terms", scope: "project:memory-engine",
                 entities: ["memory-engine"], "The trigram index never matches 记忆、召回 or 派发; a bigram table does.\n")
        try note("notes/2026/recall-workstream.md", "记忆召回质量改进", kind: "workstream", tags: ["memory"],
                 "改进记忆召回的排序与下限，修掉无关内容。\n")
        try note("notes/2026/network-panel.md", "Network ops panel redesign", kind: "workstream", tags: ["network"],
                 "Redesign the network ops panel; codex drafts the layout.\n")
        // Weak "Dot" matches inside vibe-bar.
        try note("notes/2026/dot-product.md", "Chart cosine uses a dot product", scope: "project:vibe-bar", entities: ["vibe-bar"],
                 "The usage chart compares series with a dot product. codex wrote the helper.\n")
        try note("notes/2026/middle-dot.md", "Popover titles joined with a middle dot", scope: "project:vibe-bar",
                 entities: ["vibe-bar"], "Titles in the popover are joined with a dot separator.\n")
        try note("notes/2026/claude-card.md", "Claude usage card refresh", scope: "project:vibe-bar", entities: ["vibe-bar"],
                 "The Claude card refreshes every five minutes through the provider adapter.\n")
        try note("notes/2026/release-model.md", "Release 分支模型：单 main 加通道 tag", scope: "project:vibe-bar",
                 entities: ["vibe-bar"], "版本 bump 走独立 release 分支，tag 先到先得。\n")
        // Unrelated note holding the exact substring 登录过期.
        try note("notes/2026/bank-login.md", "某银行应用的会话处理", tags: ["bank"],
                 "银行应用登录过期后要重新扫码；codex 帮忙写了提醒。\n")
        // Xiaoq notes.
        try note("notes/2026/xiaoq-inbox.md", "Xiaoq inbox polling", scope: "project:xiaoq", entities: ["xiaoq"],
                 "inbox_pull runs every minute and lists new tickets.\n")
        try note("notes/2026/xiaoq-ticket.md", "Xiaoq ticket states", scope: "project:xiaoq", entities: ["xiaoq"],
                 "A ticket moves from open to claimed to closed; codex reviews the transitions.\n")
        // A two-letter term.
        try note("notes/2026/ci.md", "GitHub CI runs swift test", tags: ["ci"], "Every pull request runs swift test on macOS.\n")
        try note("notes/2026/decision.md", "Design decision log format", tags: ["decision"],
                 "Each decision records the options, the choice and the precision required.\n")
        // Fillers: `codex` in most notes, so it is common.
        let topics = [
            "tmux status line", "zsh prompt theme", "git alias list", "ssh key rotation", "brew bundle file",
            "font fallback", "keyboard remap", "screenshot folder", "calendar sync", "backup schedule",
            "printer driver", "dns resolver", "vpn split tunnel", "editor theme", "spell checker",
            "clipboard history", "window tiling", "battery report", "disk cleanup", "photo import"
        ]
        for (offset, topic) in topics.enumerated() {
            try note("notes/2026/misc-\(offset).md", "Notes on \(topic)", tags: ["misc"],
                     "A short note on the \(topic). codex keeps it tidy.\n")
        }
        // A strong own-project note for the quota task: its ×2 boost must not
        // push the shared service hub out of the brief.
        try note("notes/2026/claude-relogin-fix.md", "Claude 额度卡片 Needs re-login 的 cookie 读取修复", scope: "project:vibe-bar",
                 entities: ["vibe-bar"], "Claude 额度显示 Needs re-login 时先检查 cookie 读取，再看 OAuth 兜底。"
                 + String(repeating: "修复记录：卡片刷新、提示文案与重试按钮都改过。", count: 30) + "\n")
        // A long note matching one query word in two separate chunks.
        try note("notes/2026/long-quota.md", "Quota card layout", tags: ["quota"],
                 "## Header\n\nThe quota card header shows the plan name.\n\n## Footer\n\nThe quota card footer shows the reset time.\n")
        // A segregated domain's memory note: never in a brief outside it.
        try note("company/notes/2026/company-memory.md", "公司记忆规范", scope: "company",
                 "公司内部的记忆系统召回规范与无关内容的处理。\n")
        // A dotted file name inside a URL, and notes holding only its parts.
        try note("notes/2026/server-list.md", "Homelab 实时服务器清单经 Surge CLI 单次取回",
                 "清单从 https://filecdn.example.org/scripts/serverInfo.csv 取回，Surge CLI 只取一次，缓存十分钟。\n")
        for k in 0..<5 {
            try note("notes/2026/hk7-\(k).md", "hk7 · filecdn 分发的报表 \(k) 导出为 csv", tags: ["hk7"],
                     "hk7 的第 \(k) 份报表导出为 csv，脚本经 filecdn 分发，server 端定时运行。\n")
        }
        // Cold: an older copy of a warm hub, same title.
        try note("archive/grok-old.md", "xAI Grok（Grok Build CLI）登录凭据与 Vibe Bar 续期",
                 "旧版：Grok 登录过期后手动重新登录。\n")
        // Cold: knowledge only in the archive, and an old memory note.
        try note("archive/build-cache.md", "SwiftPM build cache gotcha",
                 "A stale build cache after a toolchain update causes link errors; delete the cache folder.\n")
        try note("archive/memory-v0.md", "Old memory recall design (v0)", tags: ["memory"],
                 "记忆召回 v0 只按空格切词。\n")
        // A segregated domain's own build-cache note.
        try note("company/notes/2026/acme-cache.md", "Acme build cache policy", scope: "company",
                 "Acme CI keeps its build cache for seven days.\n")
        return vault
    }

    /// One query of the suite: what must be found (`expected`, any of them in
    /// the top 3 counts as a hit) and what must not appear (`forbidden`).
    struct Case {
        enum Call { case search(String), context(cwd: String, task: String) }
        let name: String
        let call: Call
        let expected: Set<String>
        let forbidden: Set<String>
    }

    static let cases: [Case] = [
        Case(name: "original failure (CJK sentence, no hub)",
             call: .context(cwd: scratchCwd, task: "盘点本地所有 harness 的 headless session，检查 Claude 派发 Codex 的实际启动方式"),
             expected: ["notes/2026/dispatch-headless.md", "notes/2026/headless-sessions.md", "hubs/harness-dispatch.md"],
             forbidden: ["notes/2026/homelab-switches.md", "notes/2026/network-panel.md"]),
        Case(name: "service hub under another project's cwd",
             call: .context(cwd: "/Users/example/Code/vibe-bar", task: "Claude 额度显示 Needs re-login，检查 cookie 读取"),
             expected: ["hubs/provider-web-session-contracts.md", "notes/2026/claude-relogin-fix.md"],
             forbidden: ["notes/2026/homelab-switches.md"]),
        Case(name: "service hub by search", call: .search("Claude 额度 OAuth 还是 cookie"),
             expected: ["hubs/provider-web-session-contracts.md", "notes/2026/claude-relogin-fix.md"], forbidden: []),
        Case(name: "dotted file name beats its parts", call: .search("serverInfo.csv filecdn"),
             expected: ["notes/2026/server-list.md"], forbidden: []),
        Case(name: "archive copy of a warm hub", call: .search("Grok 登录过期"),
             expected: ["hubs/xai-grok-cli-auth.md"], forbidden: ["archive/grok-old.md"]),
        Case(name: "sub-project hub by a CJK title",
             call: .context(cwd: "/Users/example/Code/xiaoq", task: "派工会话在桌面端不可见"),
             expected: ["hubs/xiaoq-session-visibility.md"], forbidden: ["notes/2026/bank-login.md"]),
        Case(name: "title term beats a project boost",
             call: .context(cwd: "/Users/example/Code/vibe-bar", task: "改 Dot 墨水屏同步的排版"),
             expected: ["hubs/dot-quote0-eink.md"], forbidden: ["notes/2026/homelab-switches.md"]),
        Case(name: "memory question with no hub",
             call: .context(cwd: "/tmp/example-scratch", task: "看看为什么记忆系统召回了无关的内容"),
             expected: ["notes/2026/recall-floor.md", "notes/2026/trigram-short.md", "hubs/memory-engine.md",
                        "notes/2026/recall-workstream.md"],
             forbidden: ["notes/2026/network-panel.md", "notes/2026/homelab-switches.md",
                         "company/notes/2026/company-memory.md"]),
        Case(name: "only a common word overlaps",
             call: .context(cwd: scratchCwd, task: "codex 的周报模板"),
             expected: [], forbidden: ["notes/2026/network-panel.md", "notes/2026/homelab-switches.md", "notes/2026/bank-login.md"]),
        Case(name: "two-character CJK terms", call: .search("记忆 召回"),
             expected: ["notes/2026/recall-floor.md", "notes/2026/trigram-short.md", "hubs/memory-engine.md",
                        "notes/2026/recall-workstream.md"],
             forbidden: ["notes/2026/homelab-switches.md"]),
        Case(name: "mixed CJK and English", call: .search("Grok 登录过期"),
             expected: ["hubs/xai-grok-cli-auth.md"], forbidden: []),
        Case(name: "single two-character CJK term", call: .search("派发"),
             expected: ["notes/2026/dispatch-headless.md"], forbidden: ["notes/2026/homelab-switches.md"]),
        Case(name: "English keyword", call: .search("trigram"),
             expected: ["notes/2026/trigram-short.md"], forbidden: []),
        Case(name: "two-letter English term", call: .search("CI"),
             expected: ["notes/2026/ci.md"], forbidden: ["notes/2026/decision.md"]),
        Case(name: "English pair", call: .search("headless session"),
             expected: ["notes/2026/headless-sessions.md", "notes/2026/dispatch-headless.md"], forbidden: []),
        Case(name: "CJK title word", call: .search("墨水屏"),
             expected: ["hubs/dot-quote0-eink.md"], forbidden: []),
        Case(name: "own project, mixed", call: .context(cwd: "/Users/example/Code/vibe-bar", task: "Release 分支模型"),
             expected: ["notes/2026/release-model.md"], forbidden: ["notes/2026/homelab-switches.md"]),
        Case(name: "alias in another language", call: .search("记忆引擎"),
             expected: ["hubs/memory-engine.md"], forbidden: []),
        Case(name: "workstreams without a hub", call: .context(cwd: scratchCwd, task: "记忆召回质量"),
             expected: ["notes/2026/recall-workstream.md", "notes/2026/recall-floor.md"],
             forbidden: ["notes/2026/network-panel.md"]),
    ]

    /// Top-k paths a case returns: search items in rank order, or a context's
    /// items in the order the sections show them (preferences and the project
    /// hub are the brief's fixed parts, not answers, and are left out).
    static func run(_ testCase: Case, engine: MemoryEngine) async -> [String] {
        switch testCase.call {
        case let .search(query):
            let result = await engine.search(MemorySearchRequest(query: query, limit: 10))
            var seen = Set<String>()
            return result.items.map(\.path).filter { seen.insert($0).inserted }
        case let .context(cwd, task):
            let result = await engine.context(cwd: cwd, task: task)
            return result.sections.filter { $0.title != "Preferences" && $0.title != "Project" }.flatMap(\.items).map(\.path)
        }
    }

    func testRecallSuiteMetrics() async throws {
        let vault = try Self.buildVault()
        let engine = try vault.engine()
        await engine.reconcile()
        var hits = 0
        var precisionSum = 0.0
        var recallSum = 0.0
        var forbiddenSeen = 0
        var lines: [String] = []
        for testCase in Self.cases {
            let paths = await Self.run(testCase, engine: engine)
            let top5 = Array(paths.prefix(5))
            let top3 = Set(paths.prefix(3))
            let hit = testCase.expected.isEmpty ? paths.isEmpty : !top3.isDisjoint(with: testCase.expected)
            let found = Set(top5).intersection(testCase.expected).count
            let precision = top5.isEmpty ? (testCase.expected.isEmpty ? 1 : 0) : Double(found) / Double(top5.count)
            let recall = testCase.expected.isEmpty ? (paths.isEmpty ? 1 : 0)
                : Double(found) / Double(min(5, testCase.expected.count))
            let bad = Set(paths).intersection(testCase.forbidden)
            if hit { hits += 1 }
            precisionSum += testCase.expected.isEmpty ? (paths.isEmpty ? 1 : 0) : precision
            recallSum += recall
            forbiddenSeen += bad.count
            lines.append("\(hit ? "HIT " : "MISS") \(testCase.name): \(top5) forbidden=\(bad.sorted())")
        }
        let count = Double(Self.cases.count)
        let summary = String(
            format: "RECALL-SUITE top3=%d/%d precision@5=%.2f recall@5=%.2f forbidden=%d",
            hits, Self.cases.count, precisionSum / count, recallSum / count, forbiddenSeen
        )
        print(([summary] + lines).joined(separator: "\n"))
        XCTAssertEqual(hits, Self.cases.count, lines.joined(separator: "\n"))
        XCTAssertEqual(forbiddenSeen, 0, lines.joined(separator: "\n"))
    }
}
