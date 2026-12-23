import XCTest
@testable import VibeBarCore

final class DeviceSyncTranscriptHeadTests: XCTestCase {
    /// A current Codex rollout opens with a `session_meta` that carries the
    /// base instructions, so its ten-line header is far past 64 KiB. The
    /// body a phone asks for must still be read from such a log.
    func testPlainCodexLogWithLargeHeaderYieldsABody() async throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("vibebar-transcript-head-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let id = "019c0000-0000-7000-8000-00000000beef"
        let folder = home.appendingPathComponent(".codex/sessions/2026/12/01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("rollout-2026-12-01T10-00-00-\(id).jsonl")
        let stamp = "2026-12-01T10:00:00.000Z"
        func json(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        var lines = [try json(["type": "session_meta", "timestamp": stamp, "payload": [
            "id": id, "timestamp": stamp, "cwd": "/Users/example/Code/demo", "originator": "codex_cli_rs",
            "base_instructions": ["text": String(repeating: "i", count: 600 * 1024)],
        ]])]
        for _ in 0..<9 {
            lines.append(try json(["type": "turn_context", "timestamp": stamp, "payload": ["model": "gpt-5"]]))
        }
        lines.append(try json(["type": "response_item", "timestamp": stamp, "payload": [
            "type": "message", "role": "user",
            "content": [["type": "input_text", "text": "Untangle the quokka build graph"]],
        ]]))
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        let summary = SessionSummary(provider: .codex, sessionID: id, lastActiveAt: Date(timeIntervalSince1970: 1_796_119_200),
                                     sourcePath: url.path)
        let window = try await DeviceSyncTranscriptService.localBody(summary, homeDirectory: home.path)
        XCTAssertEqual(window?.messages.first?.text, "Untangle the quokka build graph")
    }
}
