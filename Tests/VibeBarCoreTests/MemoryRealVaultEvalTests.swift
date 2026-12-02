import XCTest
@testable import VibeBarCore

/// An opt-in retrieval evaluation against a vault on this Mac. Skipped unless
/// all three variables are set:
///
/// - `VIBEBAR_MEMORY_EVAL_VAULT`: the vault's root folder. It is only read:
///   the engine indexes it into a temporary sidecar with a random device id,
///   and no write tool is called.
/// - `VIBEBAR_MEMORY_EVAL_CASES`: a JSON file, a list of
///   `{"tool": "search" | "context", "query"?, "cwd"?, "task"?, "want"?, "forbid"?, "maxChars"?, "showText"?}`;
///   `want` and `forbid` are regular expressions matched against each
///   result's path and title; `maxChars` is the budget passed to the tool
///   (its default when absent); `showText` appends the tool's text answer.
/// - `VIBEBAR_MEMORY_EVAL_OUT`: where the report is written.
///
/// The report lists, per case, the rank of the first `want` match, the
/// `forbid` matches, the latency and the results; then a summary. Cases and
/// reports stay outside the repository.
final class MemoryRealVaultEvalTests: XCTestCase {
    private struct EvalCase: Decodable {
        var tool: String
        var query: String?
        var cwd: String?
        var task: String?
        var want: String?
        var forbid: String?
        var maxChars: Int?
        var showText: Bool?
    }

    func testRealVaultEvaluation() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let vaultPath = environment["VIBEBAR_MEMORY_EVAL_VAULT"],
              let casesPath = environment["VIBEBAR_MEMORY_EVAL_CASES"],
              let outputPath = environment["VIBEBAR_MEMORY_EVAL_OUT"]
        else { throw XCTSkip("Set VIBEBAR_MEMORY_EVAL_VAULT, VIBEBAR_MEMORY_EVAL_CASES and VIBEBAR_MEMORY_EVAL_OUT to run.") }
        let cases = try JSONDecoder().decode([EvalCase].self, from: Data(contentsOf: URL(fileURLWithPath: casesPath)))
        let sidecar = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibebar-memory-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sidecar) }
        let engine = try MemoryEngine(configuration: MemoryEngineConfiguration(
            vaultID: "eval" + String(UUID().uuidString.prefix(12)).lowercased(),
            vaultRoot: URL(fileURLWithPath: vaultPath),
            sidecarDirectory: sidecar,
            deviceID: UUID().uuidString,
            judge: MemoryRuleJudge(),
            now: { Date() },
            pressure: .never,
            batchSize: 256
        ))
        let indexStart = Date()
        let report = await engine.reconcile()
        var lines = [String(format: "indexed %d notes in %.1fs", report.parsed, Date().timeIntervalSince(indexStart))]
        var top3 = 0
        var wanted = 0
        var forbiddenTotal = 0
        var latencies: [Double] = []
        for (number, evalCase) in cases.enumerated() {
            let start = Date()
            var results: [(path: String, title: String, detail: String)] = []
            var label = ""
            var answer: String?
            if evalCase.tool == "context" {
                label = "context cwd=\(evalCase.cwd ?? "-") task=\(evalCase.task ?? "-")"
                    + (evalCase.maxChars.map { " maxChars=\($0)" } ?? "")
                let result = await engine.context(
                    cwd: evalCase.cwd, task: evalCase.task, maxChars: evalCase.maxChars ?? MemoryEngine.contextDefaultMaxChars
                )
                if evalCase.showText == true { answer = MemoryFormatting.text(result) }
                for section in result.sections where section.title != "Preferences" {
                    results += section.items.map { ($0.path, $0.title, "[\(section.title)] matched: \($0.matched.joined(separator: ", "))") }
                }
                label += " project=\(result.project ?? "-")" + (result.notice.map { " notice=\($0)" } ?? "")
            } else {
                label = "search \(evalCase.query ?? "")"
                let result = await engine.search(MemorySearchRequest(
                    query: evalCase.query ?? "", limit: 10, maxChars: evalCase.maxChars ?? MemorySearchRequest.defaultMaxChars
                ))
                if evalCase.showText == true { answer = MemoryFormatting.text(result) }
                results = result.items.map {
                    ($0.path, $0.title, "\($0.trust) matched: \($0.matched.joined(separator: ", "))"
                        + String(format: " score %.2f", $0.score))
                }
            }
            let milliseconds = Date().timeIntervalSince(start) * 1000
            latencies.append(milliseconds)
            func matches(_ pattern: String?, _ result: (path: String, title: String, detail: String)) -> Bool {
                guard let pattern, let regex = try? NSRegularExpression(pattern: pattern) else { return false }
                let text = result.path + "\n" + result.title
                return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            }
            let rank = results.firstIndex { matches(evalCase.want, $0) }.map { $0 + 1 }
            let forbidden = results.filter { matches(evalCase.forbid, $0) }
            if evalCase.want != nil {
                wanted += 1
                if let rank, rank <= 3 { top3 += 1 }
            }
            forbiddenTotal += forbidden.count
            lines.append(String(format: "#%d %@ | want rank: %@ | forbidden: %d | %.0f ms",
                                number + 1, label, rank.map(String.init) ?? "-", forbidden.count, milliseconds))
            lines += results.enumerated().map { "  \($0.offset + 1). \($0.element.title) — \($0.element.path) \($0.element.detail)" }
            if let answer {
                lines.append("  text (\(answer.count) chars):")
                lines += answer.components(separatedBy: "\n").map { "    | " + $0 }
            }
        }
        let sorted = latencies.sorted()
        lines.append(String(
            format: "summary: want in top 3 %d/%d, forbidden hits %d, latency median %.0f ms, worst %.0f ms",
            top3, wanted, forbiddenTotal, sorted.isEmpty ? 0 : sorted[sorted.count / 2], sorted.last ?? 0
        ))
        try lines.joined(separator: "\n").write(toFile: outputPath, atomically: true, encoding: .utf8)
    }
}
