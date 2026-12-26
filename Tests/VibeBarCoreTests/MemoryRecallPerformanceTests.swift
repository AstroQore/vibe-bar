import XCTest
@testable import VibeBarCore

/// Query cost on a synthetic vault shaped like a large real one: 3,500
/// notes, 30 % of them in a cold folder, ~600 whose title starts with one
/// project name ("Vibe Bar · …"), bodies up to 12,000 characters, and a few
/// English words in nearly every note. Everything is invented and temporary.
final class MemoryRecallPerformanceTests: XCTestCase {
    private typealias V = MemoryTestVault

    static func realShapedVault() throws -> MemoryTestVault {
        let vault = try V()
        let cjk = ["召回", "记忆", "派发", "会话", "排版", "额度", "同步", "桌面端", "缓存", "链接", "配置", "发布", "流程", "登录",
                   "过期", "显示", "失败", "根因", "规则", "临时", "代理", "面板", "开关", "脚本", "日志", "权限", "模型", "价格"]
        let latin = ["cookie", "codex", "claude", "harness", "headless", "release", "session", "panel", "deploy", "runbook",
                     "ssh", "grok", "oauth", "quota", "worktree", "sidecar", "index", "token", "proxy", "surge", "gemini"]
        let common = "The agent ran the build and the test, then checked the app and the config for the user. "
        var generator = SeededGenerator(state: 0xBA2)
        func pick<T>(_ list: [T]) -> T { list[Int(generator.next() % UInt64(list.count))] }
        for n in 0..<3_500 {
            let cold = n % 10 < 3
            let vibe = !cold && n % 4 == 0
            let a = pick(cjk), b = pick(cjk), c = pick(latin), d = pick(latin)
            let title = (vibe ? "Vibe Bar · " : "") + "\(a)\(b) \(c) 笔记 \(n)"
            let length = n % 9 == 0 ? 12_000 : (n % 3 == 0 ? 4_000 : 800)
            var body = "# \(title)\n\n"
            var paragraph = 0
            while body.count < length {
                paragraph += 1
                if paragraph % 6 == 0 { body += "## 小节 \(paragraph) \(pick(latin))\n\n" }
                body += "\(pick(cjk))的\(pick(cjk))和\(pick(cjk))。\(common)\(c) \(d) \(pick(latin)) vibe bar 的 \(pick(cjk))。\n\n"
            }
            let scope = vibe ? "project:vibe-bar" : (n % 7 == 0 ? "service:s\(n % 11)" : "global")
            try vault.write(cold ? "archive/n\(n).md" : "notes/2026/n\(n).md", V.note(
                id: V.ulid(10_000 + n), title: title, scope: scope, entities: vibe ? ["vibe-bar"] : [],
                extra: n % 2 == 0 ? ["tags: [\(c), \(a)]"] : [], body: body
            ))
        }
        try vault.write("hubs/vibe-bar.md", V.note(id: V.ulid(1), title: "Vibe Bar", kind: "hub", scope: "project:vibe-bar",
                                                   entities: ["vibe-bar"], body: "# Vibe Bar\n\nMenu-bar app.\n"))
        try vault.write("company/notes/c.md", V.note(id: V.ulid(2), title: "公司记忆规范", scope: "company",
                                                     body: "记忆系统召回的公司规范。\n"))
        return vault
    }

    static let contextTasks = [
        "修复 Vibe Bar 配额显示的 bug", "Claude 额度显示 Needs re-login，检查 cookie 读取",
        "盘点本地所有 harness 的 headless session，检查 Claude 派发 Codex 的实际启动方式",
        "看看为什么记忆系统召回了无关的内容", "改 Dot 墨水屏同步的排版", "release runbook deploy ssh"
    ]
    static let searches = [
        "Grok 登录过期", "Vibe Bar 发布流程", "记忆 召回", "cookie oauth", "surge 临时规则",
        "worktree sidecar", "sidecarton unindexedrotor"
    ]

    func testLatencyOnARealShapedVault() async throws {
        let vault = try Self.realShapedVault()
        let engine = try vault.engine(batchSize: 512)
        await engine.reconcile()
        _ = await engine.context(cwd: "/Users/example/Code/vibe-bar", task: Self.contextTasks[0])
        let clock = ContinuousClock()
        func ms(since start: ContinuousClock.Instant) -> Double {
            let duration = start.duration(to: clock.now).components
            return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
        }
        var contextTimes: [Double] = []
        for task in Self.contextTasks {
            let start = clock.now
            _ = await engine.context(
                cwd: "/Users/example/Code/vibe-bar", task: task,
                maxChars: MemoryEngine.contextDefaultMaxChars, queryClient: "performance-test"
            )
            contextTimes.append(ms(since: start))
        }
        var searchTimes: [Double] = []
        let longQuery = String(repeating: "Read the quota dashboard, OAuth notes and relay workstream for today's release. ", count: 5)
        for query in Self.searches + [String(longQuery.prefix(400))] {
            let start = clock.now
            _ = await engine.searchForTool(
                MemorySearchRequest(query: query, onlyNamedDomains: true), client: "performance-test"
            )
            searchTimes.append(ms(since: start))
        }
        // Stage costs of one heavy query, for profiling.
        let request = MemorySearchRequest(query: Self.contextTasks[2], limit: 12)
        let analysis = MemoryQueryAnalyzer.analyze(request.query)
        var start = clock.now
        let stats = await engine.termStatistics(analysis, classes: [.normal, .segregated], statuses: [.active, .candidate])
        let statsTime = ms(since: start)
        start = clock.now
        _ = await engine.rankedRetrieval(request, appendSecondChunk: false, measuredNotes: 40)
        let rankTime = ms(since: start)
        start = clock.now
        _ = await engine.rankedRetrieval(request, classes: [.cold], appendSecondChunk: false, measuredNotes: 40)
        let coldTime = ms(since: start)
        func describe(_ values: [Double]) -> String {
            String(format: "mean=%.0fms worst=%.0fms", values.reduce(0, +) / Double(values.count), values.max() ?? 0)
        }
        print("RECALL-PERF-REAL context \(describe(contextTimes)) \(contextTimes.map { Int($0) })")
        print("RECALL-PERF-REAL search \(describe(searchTimes)) \(searchTimes.map { Int($0) })")
        print(String(format: "RECALL-PERF-REAL stages: termStatistics=%.0fms (%d terms) rankedRetrieval=%.0fms cold rankedRetrieval=%.0fms",
                     statsTime, stats.terms.count, rankTime, coldTime))
        XCTAssertLessThan(searchTimes.max() ?? 0, 1_000, "ceiling for slow CI machines; includes hint and log paths")
        XCTAssertLessThan(contextTimes.max() ?? 0, 1_000, "ceiling for slow CI machines; RECALL-PERF-REAL has the figure")
    }
}
