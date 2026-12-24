import XCTest
@testable import VibeBarCore

/// Claude Code ⇄ Codex session conversion. Every session here is synthetic —
/// invented ids, invented text, `/Users/example` paths — written into a
/// temporary home; nothing reads or writes the real one.
final class SessionConversionTests: XCTestCase {
    private var home: URL!
    private let cwd = "/Users/example/projects/demo"
    private let claudeSourceID = "11111111-2222-4333-8444-555555555555"
    private let codexSourceID = "019a0000-0000-7000-8000-000000000001"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-conversion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private func writeLines(_ objects: [[String: Any]], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data()
        for object in objects { data.append(try ConversionJSON.line(object)) }
        try data.write(to: url)
    }

    private func claudeLine(_ type: String, _ uuid: String, parent: String?, content: Any,
                            extra: [String: Any] = [:]) -> [String: Any] {
        var message: [String: Any] = ["role": type, "content": content]
        if type == "assistant" { message["model"] = "claude-example-model"; message["id"] = "msg_example" }
        var line: [String: Any] = [
            "type": type, "uuid": uuid, "parentUuid": parent ?? NSNull(), "isSidechain": false,
            "sessionId": claudeSourceID, "cwd": cwd, "timestamp": "2026-01-02T03:04:05.000Z",
            "message": message
        ]
        for (key, value) in extra { line[key] = value }
        return line
    }

    @discardableResult
    private func writeClaudeSource() throws -> SessionSummary {
        let url = home.appendingPathComponent(".claude/projects/-Users-example-projects-demo/\(claudeSourceID).jsonl")
        try writeLines([
            ["type": "summary", "summary": "ignored"],
            claudeLine("user", "u1", parent: nil, content: "<command-name>/clear</command-name>"),
            claudeLine("user", "u2", parent: "u1", content: "Please list the files.", extra: [:]),
            claudeLine("user", "u2m", parent: "u2", content: "meta reminder", extra: ["isMeta": true]),
            claudeLine("assistant", "a1", parent: "u2", content: [["type": "thinking", "thinking": "hidden", "signature": "sig"]]),
            claudeLine("assistant", "a2", parent: "a1", content: [["type": "text", "text": "Listing them now."]]),
            claudeLine("assistant", "a3", parent: "a2", content: [[
                "type": "tool_use", "id": "toolu_1", "name": "Bash", "input": ["command": "ls -la"]
            ]]),
            claudeLine("user", "r1", parent: "a3", content: [[
                "type": "tool_result", "tool_use_id": "toolu_1", "content": "file-a\nfile-b", "is_error": false
            ]]),
            claudeLine("assistant", "a4", parent: "r1", content: [[
                "type": "tool_use", "id": "toolu_2", "name": "Read", "input": ["file_path": "/Users/example/projects/demo/a.txt"]
            ]]),
            claudeLine("user", "r2", parent: "a4", content: [[
                "type": "tool_result", "tool_use_id": "toolu_2", "content": [["type": "text", "text": "contents of a"]]
            ]]),
            claudeLine("assistant", "s1", parent: "r2", content: [["type": "text", "text": "sidechain"]],
                       extra: ["isSidechain": true]),
            claudeLine("assistant", "a5", parent: "r2", content: [["type": "text", "text": "Two files, one read."]]),
            claudeLine("user", "u3", parent: "a5", content: [
                ["type": "text", "text": "Thanks, and this picture?"],
                ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "aGVsbG8="]]
            ]),
            claudeLine("assistant", "a6", parent: "u3", content: [["type": "text", "text": "A tiny image."]])
        ], to: url)
        return try ClaudeSessionAdapter().extractMetadata(fileURL: url)
    }

    private func codexItem(_ type: String, _ payload: [String: Any]) -> [String: Any] {
        ["timestamp": "2026-01-02T03:04:05.000Z", "type": type, "payload": payload]
    }

    @discardableResult
    private func writeCodexSource() throws -> SessionSummary {
        let url = home.appendingPathComponent(
            ".codex/sessions/2026/01/02/rollout-2026-01-02T03-04-05-\(codexSourceID).jsonl"
        )
        try writeLines([
            codexItem("session_meta", ["id": codexSourceID, "timestamp": "2026-01-02T03:04:05.000Z",
                                       "cwd": cwd, "originator": "codex_cli_rs", "cli_version": "0.1.0"]),
            codexItem("response_item", ["type": "message", "role": "developer",
                                        "content": [["type": "input_text", "text": "harness rules"]]]),
            codexItem("response_item", ["type": "message", "role": "user", "content": [[
                "type": "input_text", "text": "<environment_context>\n  <cwd>/Users/example</cwd>\n</environment_context>"
            ]]]),
            codexItem("response_item", ["type": "message", "role": "user",
                                        "content": [["type": "input_text", "text": "Run the tests please."]]]),
            codexItem("event_msg", ["type": "user_message", "message": "Run the tests please."]),
            codexItem("response_item", ["type": "reasoning", "summary": [], "encrypted_content": "opaque"]),
            codexItem("response_item", ["type": "message", "role": "assistant",
                                        "content": [["type": "output_text", "text": "Running them."]]]),
            codexItem("response_item", ["type": "function_call", "name": "exec_command",
                                        "arguments": "{\"cmd\":\"swift test\",\"workdir\":\"/Users/example/projects/demo/pkg\"}",
                                        "call_id": "call_1"]),
            codexItem("response_item", ["type": "function_call_output", "call_id": "call_1",
                                        "output": "All tests passed."]),
            codexItem("response_item", ["type": "custom_tool_call", "name": "apply_patch",
                                        "input": "*** Begin Patch\n*** End Patch", "call_id": "call_2"]),
            codexItem("response_item", ["type": "custom_tool_call_output", "call_id": "call_2",
                                        "output": [["type": "input_text", "text": "Done!"]]]),
            codexItem("response_item", ["type": "message", "role": "assistant",
                                        "content": [["type": "output_text", "text": "Tests pass and the patch is in."]]])
        ], to: url)
        return try CodexSessionAdapter(homeDirectory: home.path).extractMetadata(fileURL: url)
    }

    private func makeRoots(claude: Bool = true, codex: Bool = true) throws {
        if claude {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/projects"),
                                                    withIntermediateDirectories: true)
        }
        if codex {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex/sessions"),
                                                    withIntermediateDirectories: true)
        }
    }

    /// What was said, as the kit's adapter lists it: user and assistant text,
    /// without tool calls (`[Tool: …]`) or converted tool summaries.
    private func conversation(_ document: TranscriptDocument) -> [String] {
        document.messages
            .filter { $0.role == .user || $0.role == .assistant }
            .map(\.text)
            .filter { !$0.hasPrefix("[Tool:") && !$0.hasPrefix(SessionConversionLimits.summaryMarker) }
    }

    private var converter: SessionConverter { SessionConverter(homeDirectory: home.path) }

    // MARK: - Claude Code → Codex

    func testClaudeToCodexRoundTripsTheConversation() throws {
        try makeRoots()
        let source = try writeClaudeSource()
        let sourceBytes = try Data(contentsOf: URL(fileURLWithPath: source.sourcePath))

        let result = try converter.convert(source, now: Date(timeIntervalSince1970: 1_767_000_000))

        XCTAssertEqual(result.target, .codex)
        XCTAssertEqual(result.summary.provider, .codex)
        XCTAssertNotEqual(result.summary.sessionID, source.sessionID)
        XCTAssertEqual(result.summary.projectDir, cwd)
        let output = URL(fileURLWithPath: result.summary.sourcePath)
        XCTAssertTrue(output.path.hasPrefix(home.appendingPathComponent(".codex/sessions").resolvingSymlinksInPath().path))
        XCTAssertTrue(output.lastPathComponent.hasSuffix("-\(result.summary.sessionID).jsonl"))

        let before = try ClaudeSessionAdapter().parseTranscript(fileURL: URL(fileURLWithPath: source.sourcePath))
        let after = try CodexSessionAdapter(homeDirectory: home.path).parseTranscript(fileURL: output)
        XCTAssertEqual(conversation(after), conversation(before).filter {
            // What the converter leaves out on purpose: subagent turns,
            // harness metadata and local-command envelopes.
            $0 != "sidechain" && $0 != "meta reminder" && !ClaudeConversationReader.isEnvelope($0)
        })
        XCTAssertEqual(conversation(after), [
            "Please list the files.", "Listing them now.", "Two files, one read.",
            "Thanks, and this picture?", "A tiny image."
        ])

        // The Bash call is Codex's own shell call, with its output.
        let tools = after.messages.filter { $0.role == .tool }.map(\.text)
        XCTAssertTrue(tools.contains { $0.hasPrefix("[Tool: exec_command]") && $0.contains("ls -la") })
        XCTAssertTrue(tools.contains("file-a\nfile-b"))
        // The Read call has no Codex counterpart: summarized, output included.
        let summary = try XCTUnwrap(after.messages.first { $0.text.hasPrefix(SessionConversionLimits.summaryMarker + "Read]") })
        XCTAssertTrue(summary.text.contains("contents of a"))

        XCTAssertEqual(result.stats.messages, 5)
        XCTAssertEqual(result.stats.toolCallsKept, 1)
        XCTAssertEqual(result.stats.toolCallsSummarized, 1)
        XCTAssertGreaterThanOrEqual(result.stats.omitted, 3, "thinking, the meta line and the envelope line")

        let text = try String(contentsOf: output, encoding: .utf8)
        XCTAssertFalse(text.contains("hidden"), "thinking is not migrated")
        XCTAssertFalse(text.contains("\"sig\""), "signatures are not migrated")
        XCTAssertTrue(text.contains("data:image/png;base64,aGVsbG8="), "the pasted image goes over")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: source.sourcePath)), sourceBytes, "the source is not touched")
    }

    func testCodexRolloutCarriesTheConfiguredProvider() throws {
        try makeRoots()
        try "# comment\nmodel = \"x\"\nmodel_provider = \"example-proxy\" # note\n[model_providers.example-proxy]\nname = \"y\"\n"
            .write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(converter.codexModelProvider(), "example-proxy")
        let result = try converter.convert(try writeClaudeSource())
        let first = try XCTUnwrap(String(contentsOfFile: result.summary.sourcePath, encoding: .utf8)
            .split(separator: "\n").first)
        let meta = try XCTUnwrap(ConversionJSON.object(Data(first.utf8))?["payload"] as? [String: Any])
        XCTAssertEqual(meta["model_provider"] as? String, "example-proxy")
        XCTAssertEqual(meta["id"] as? String, result.summary.sessionID)
        XCTAssertEqual(meta["cwd"] as? String, cwd)
    }

    func testCodexProviderDefaultsToOpenAI() {
        XCTAssertEqual(converter.codexModelProvider(), "openai")
    }

    // MARK: - Codex → Claude Code

    func testCodexToClaudeRoundTripsTheConversation() throws {
        try makeRoots()
        let source = try writeCodexSource()
        let sourceBytes = try Data(contentsOf: URL(fileURLWithPath: source.sourcePath))

        let result = try converter.convert(source)

        XCTAssertEqual(result.target, .claudeCode)
        XCTAssertEqual(result.summary.provider, .claude)
        let output = URL(fileURLWithPath: result.summary.sourcePath)
        XCTAssertEqual(output.deletingLastPathComponent().lastPathComponent, "-Users-example-projects-demo")
        XCTAssertEqual(output.lastPathComponent, result.summary.sessionID + ".jsonl")
        XCTAssertEqual(result.summary.projectDir, cwd)

        let before = try CodexSessionAdapter(homeDirectory: home.path).parseTranscript(fileURL: URL(fileURLWithPath: source.sourcePath))
        let after = try ClaudeSessionAdapter().parseTranscript(fileURL: output)
        let expected = ["Run the tests please.", "Running them.", "Tests pass and the patch is in."]
        XCTAssertEqual(conversation(after), expected)
        XCTAssertEqual(conversation(before).filter { !$0.hasPrefix("<environment_context>") && $0 != "harness rules" }, expected)

        XCTAssertEqual(result.stats.messages, 3)
        XCTAssertEqual(result.stats.toolCallsKept, 1)
        XCTAssertEqual(result.stats.toolCallsSummarized, 1)
        XCTAssertGreaterThanOrEqual(result.stats.omitted, 3, "developer, environment context and reasoning")

        // Every tool_use is answered by a tool_result on the very next line.
        let lines = try String(contentsOf: output, encoding: .utf8).split(separator: "\n")
            .compactMap { ConversionJSON.object(Data($0.utf8)) }
        var parent: String?
        for (index, line) in lines.enumerated() {
            XCTAssertEqual(line["parentUuid"] as? String, parent, "a single linear chain")
            parent = line["uuid"] as? String
            XCTAssertEqual(line["sessionId"] as? String, result.summary.sessionID)
            let content = (line["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            guard let use = content.first(where: { $0["type"] as? String == "tool_use" }) else { continue }
            XCTAssertEqual(use["name"] as? String, "Bash")
            XCTAssertEqual((use["input"] as? [String: Any])?["command"] as? String,
                           "cd '/Users/example/projects/demo/pkg' && swift test")
            let next = ((lines[index + 1]["message"] as? [String: Any])?["content"] as? [[String: Any]])?.first
            XCTAssertEqual(next?["type"] as? String, "tool_result")
            XCTAssertEqual(next?["tool_use_id"] as? String, use["id"] as? String)
            XCTAssertEqual(next?["content"] as? String, "All tests passed.")
        }
        let text = try String(contentsOf: output, encoding: .utf8)
        XCTAssertFalse(text.contains("opaque"), "encrypted reasoning is not migrated")
        XCTAssertFalse(text.contains("harness rules"), "developer instructions are not migrated")
        XCTAssertTrue(text.contains(SessionConversionLimits.summaryMarker + "apply_patch]"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: source.sourcePath)), sourceBytes)
    }

    // MARK: - Safety

    func testConversionReadsResolvedTranscriptInsteadOfLocator() throws {
        try makeRoots()
        let body = try writeClaudeSource()
        let location = URL(fileURLWithPath: body.sourcePath).deletingLastPathComponent()
            .appendingPathComponent("metadata.jsonl")
        try Data("fixture metadata".utf8).write(to: location)
        let summary = SessionSummary(provider: .claude, sessionID: body.sessionID, projectDir: body.projectDir,
                                     sourcePath: location.path)
        let adapter = SeparateClaudeTranscript(summary: summary, body: URL(fileURLWithPath: body.sourcePath))
        let registry = SessionProviderRegistry(adapters: [adapter, CodexSessionAdapter()])
        let result = try SessionConverter(homeDirectory: home.path, registry: registry).convert(summary)
        let read = try CodexSessionAdapter().parseTranscript(fileURL: URL(fileURLWithPath: result.summary.sourcePath))
        XCTAssertTrue(conversation(read).contains { $0.contains("Please list the files.") })
    }

    private struct SeparateClaudeTranscript: SessionProviderAdapter {
        let provider = SessionProvider.claude
        let summary: SessionSummary
        let body: URL
        let adapter = ClaudeSessionAdapter()

        func roots(homeDirectory: String) -> [URL] { adapter.roots(homeDirectory: homeDirectory) }
        func discoverSessionFiles(homeDirectory: String) -> [URL] { [] }
        func extractMetadata(fileURL: URL) throws -> SessionSummary { summary }
        func transcriptFileURL(for fileURL: URL) -> URL? { body }
        func parseTranscript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
            try adapter.parseTranscript(fileURL: body, range: range)
        }
        func deletionPlan(for summary: SessionSummary, homeDirectory: String) throws -> SessionDeletionPlan {
            try adapter.deletionPlan(for: summary, homeDirectory: homeDirectory)
        }
    }

    func testAMissingTargetRootIsRefusedAndNothingIsCreated() throws {
        try makeRoots(claude: true, codex: false)
        let source = try writeClaudeSource()
        XCTAssertThrowsError(try converter.convert(source)) { error in
            XCTAssertEqual(error as? SessionConversionError, .targetDirectoryMissing(".codex/sessions"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/sessions").path))
    }

    func testASymlinkedProjectFolderIsRefused() throws {
        try makeRoots()
        let outside = home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(".claude/projects/-Users-example-projects-demo"),
            withDestinationURL: outside
        )
        let source = try writeCodexSource()
        XCTAssertThrowsError(try converter.convert(source)) { error in
            XCTAssertEqual(error as? SessionConversionError, .targetPathRejected)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    func testAnExistingFileIsNeverOverwritten() throws {
        try makeRoots()
        let root = home.appendingPathComponent(".claude/projects")
        let existing = root.appendingPathComponent("folder/taken.jsonl")
        try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original\n".utf8).write(to: existing)
        XCTAssertThrowsError(try SessionConversionFileWriter.writeNew(
            Data("new\n".utf8), home: home, rootComponents: [".claude", "projects"],
            components: ["folder"], fileName: "taken.jsonl"
        )) { error in
            XCTAssertEqual(error as? SessionConversionError, .targetExists)
        }
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "original\n")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: existing.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["taken.jsonl"], "no temporary file is left behind")
    }

    func testPathComponentsCannotClimbOutOfTheRoot() throws {
        try makeRoots()
        XCTAssertThrowsError(try SessionConversionFileWriter.writeNew(
            Data(), home: home, rootComponents: [".claude", "projects"], components: [".."], fileName: "x.jsonl"
        )) { XCTAssertEqual($0 as? SessionConversionError, .targetPathRejected) }
        XCTAssertThrowsError(try SessionConversionFileWriter.writeNew(
            Data(), home: home, rootComponents: [".claude", "projects"], components: ["a"], fileName: "../x.jsonl"
        )) { XCTAssertEqual($0 as? SessionConversionError, .targetPathRejected) }
    }

    func testAStaleSummaryIsRefused() throws {
        try makeRoots()
        let source = try writeClaudeSource()
        let stale = SessionSummary(provider: .claude, sessionID: "99999999-2222-4333-8444-555555555555",
                                   harness: .claudeCode, projectDir: cwd, sourcePath: source.sourcePath)
        XCTAssertThrowsError(try converter.convert(stale)) {
            XCTAssertEqual($0 as? SessionConversionError, .sourceNotVerified)
        }
    }

    func testASourceOutsideItsProviderRootIsRefused() throws {
        try makeRoots()
        let source = try writeClaudeSource()
        let elsewhere = home.appendingPathComponent("elsewhere/\(claudeSourceID).jsonl")
        try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: source.sourcePath, toPath: elsewhere.path)
        let moved = try ClaudeSessionAdapter().extractMetadata(fileURL: elsewhere)
        XCTAssertThrowsError(try converter.convert(moved)) {
            XCTAssertEqual($0 as? SessionConversionError, .sourceNotVerified)
        }
    }

    func testOnlyPlainClaudeAndCodexSessionsConvert() {
        let plain = SessionSummary(provider: .codex, sessionID: codexSourceID, sourcePath: "/Users/example/.codex/x.jsonl")
        let review = SessionSummary(provider: .codex, sessionID: codexSourceID,
                                    providerVariant: CodexSessionAdapter.autoReviewVariantPrefix + "parent",
                                    sourcePath: "/Users/example/.codex/x.jsonl")
        let subagent = SessionSummary(provider: .claude, sessionID: "agent-1",
                                      sourcePath: "/Users/example/.claude/projects/p/agent-1.jsonl")
        let grok = SessionSummary(provider: .grok, sessionID: "g", sourcePath: "/Users/example/.grok/g.json")
        XCTAssertTrue(SessionConverter.canConvert(plain))
        XCTAssertFalse(SessionConverter.canConvert(review))
        XCTAssertFalse(SessionConverter.canConvert(subagent))
        XCTAssertFalse(SessionConverter.canConvert(grok))
    }

    // MARK: - Pieces

    func testInjectedCodexContextIsRecognised() {
        XCTAssertTrue(CodexConversionReader.isInjectedContext("<environment_context>\n<cwd>/x</cwd>\n</environment_context>"))
        XCTAssertTrue(CodexConversionReader.isInjectedContext("# AGENTS.md instructions for /Users/example\n…"))
        XCTAssertFalse(CodexConversionReader.isInjectedContext("<div> is an HTML tag, right?"))
        XCTAssertFalse(CodexConversionReader.isInjectedContext("Fix the bug"))
    }

    func testClaudeProjectFolderName() {
        XCTAssertEqual(ClaudeTranscriptWriter.projectFolderName(for: "/Users/example/my.app_x"), "-Users-example-my-app-x")
        XCTAssertNil(ClaudeTranscriptWriter.projectFolderName(for: "/" + String(repeating: "a", count: 240)))
    }

    func testUUIDv7Shape() {
        let id = ConversionIDs.uuidV7(now: Date(timeIntervalSince1970: 1_767_000_000))
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(Array(id)[14], "7")
    }
}

extension SessionConversionTests {
    func testLongToolOutputIsCutOnceAndMarked() {
        let long = String(repeating: "x", count: SessionConversionLimits.resultCharacters + 10)
        let once = SessionConversionLimits.cut(long, to: SessionConversionLimits.resultCharacters)
        XCTAssertTrue(once.hasSuffix(SessionConversionLimits.cutSuffix))
        XCTAssertEqual(SessionConversionLimits.cut(once, to: SessionConversionLimits.resultCharacters), once)
        var transcript = ConversationTranscript()
        transcript.items.append(.init(kind: .shell(command: "yes", workdir: nil), timestamp: nil, callID: "c1"))
        transcript.attachResult(callID: "c1", output: long, isError: false)
        XCTAssertEqual(transcript.items[0].result, once)
        transcript.attachResult(callID: "missing", output: "x", isError: false)
        XCTAssertEqual(transcript.omitted, 1, "a result without its call is dropped and counted")
    }
}

extension SessionConversionTests {
    /// A user message that merely looks like XML is the user's own words.
    func testXMLShapedUserTextIsKept() {
        XCTAssertFalse(CodexConversionReader.isInjectedContext("<task>Fix the failing tests</task>"))
        XCTAssertFalse(CodexConversionReader.isInjectedContext("<send_user_message_question_reply>yes</send_user_message_question_reply>"))
        XCTAssertTrue(CodexConversionReader.isInjectedContext("<turn_aborted>\ninterrupted\n</turn_aborted>"))
        let transcript = CodexConversionReader.read([
            Data(#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<task>Fix the failing tests</task>"}]}}"#.utf8)
        ])
        XCTAssertEqual(transcript.items.map(\.kind), [.user(text: "<task>Fix the failing tests</task>", images: [])])
        XCTAssertEqual(transcript.omitted, 0)
    }

    /// A target root that is itself a symlink — or a link anywhere between
    /// home and it — is refused before it is resolved.
    func testASymlinkedTargetRootIsRefused() throws {
        let outside = home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude/projects"),
                                                   withDestinationURL: outside.appendingPathComponent("projects"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex/sessions"), withIntermediateDirectories: true)
        let source = try writeCodexSource()
        XCTAssertThrowsError(try converter.convert(source)) {
            XCTAssertEqual($0 as? SessionConversionError, .targetPathRejected)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.appendingPathComponent("projects").path), [])
    }

    func testASymlinkedHarnessFolderIsRefused() throws {
        let outside = home.appendingPathComponent("outside-codex", isDirectory: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".codex"), withDestinationURL: outside)
        XCTAssertThrowsError(try SessionConversionFileWriter.writeNew(
            Data("x\n".utf8), home: home, rootComponents: [".codex", "sessions"], components: ["2026"], fileName: "r.jsonl"
        )) { XCTAssertEqual($0 as? SessionConversionError, .targetPathRejected) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.appendingPathComponent("sessions").path), [])
    }
}

// MARK: - Second review round

extension SessionConversionTests {
    private func claudeUser(_ content: Any, meta: Bool = false) -> Data {
        var line: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        if meta { line["isMeta"] = true }
        return (try? ConversionJSON.line(line)) ?? Data()
    }

    private func userTexts(_ transcript: ConversationTranscript) -> [String] {
        transcript.items.compactMap {
            if case let .user(text, _) = $0.kind { return text }
            return nil
        }
    }

    /// A tag name the user mentions is their words; only a message that *is*
    /// an envelope is harness output, and a slash command keeps what was typed.
    func testEnvelopeMentionsAndSlashCommandArgumentsAreKept() {
        let transcript = ClaudeConversationReader.read([
            claudeUser("Please fix the parser for <command-name> elements"),
            claudeUser("<command-name>/review</command-name>\n<command-message>review</command-message>\n<command-args>the parser change</command-args>"),
            claudeUser("<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args></command-args>"),
            claudeUser("<local-command-stdout>Set model</local-command-stdout>"),
            claudeUser("Caveat: The messages below were generated by the user while running local commands. DO NOT respond."),
            claudeUser([["type": "text", "text": "Why does <local-command-stdout> show up in my log?"]])
        ])
        XCTAssertEqual(userTexts(transcript), [
            "Please fix the parser for <command-name> elements",
            "/review the parser change",
            "Why does <local-command-stdout> show up in my log?"
        ])
        XCTAssertEqual(transcript.omitted, 3, "bare /model, its output and the caveat")
    }

    /// Known injected blocks are cut out block by block; what is left is the
    /// user's text, and unknown XML-like text stays.
    func testInjectedBlocksAreStrippedFromUserText() {
        let transcript = ClaudeConversationReader.read([
            claudeUser("<system-reminder>Be brief.</system-reminder>\nWhat changed?"),
            claudeUser("<task-notification><task-id>x</task-id><status>completed</status></task-notification>"),
            claudeUser([["type": "text", "text": "Explain this\n<system-reminder>\nHarness note\n</system-reminder>"]]),
            claudeUser("Keep <system-reminder> tags out of the prompt template"),
            claudeUser("<task>Fix the failing tests</task>")
        ])
        XCTAssertEqual(userTexts(transcript), [
            "What changed?",
            "Explain this",
            "Keep <system-reminder> tags out of the prompt template",
            "<task>Fix the failing tests</task>"
        ])
        XCTAssertEqual(transcript.omitted, 3)
    }

    /// A `!` command in Claude Code is the user's action: kept, with its
    /// output, as a summary — not dropped and not turned into a question.
    func testClaudeShellEscapeIsCarriedAsTheUsersAction() throws {
        var transcript = ClaudeConversationReader.read([
            claudeUser("<bash-input>git status</bash-input>"),
            claudeUser("<bash-stdout>clean</bash-stdout><bash-stderr></bash-stderr>")
        ])
        XCTAssertEqual(transcript.items.count, 1)
        XCTAssertEqual(transcript.items[0].kind, .otherTool(name: SessionConversionLimits.userShellName, input: "git status"))
        XCTAssertEqual(transcript.items[0].result, "clean")
        transcript.items.insert(.init(kind: .user(text: "hi", images: []), timestamp: nil), at: 0)
        var stats = SessionConversionStats()
        let data = try CodexRolloutWriter.render(transcript, sessionID: "s", cwd: "/Users/example", modelProvider: "openai",
                                                 now: Date(), stats: &stats)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("user shell command (!)"))
        XCTAssertEqual(stats.toolCallsSummarized, 1)
    }

    /// The shape `testRewindMarksSkippedTurnsAbandoned` reads: rewound to
    /// after the first answer and asked again. Only the branch in effect is
    /// carried over; the turns the rewind skipped are left out.
    func testARewoundClaudeSessionCarriesOnlyTheBranchInEffect() throws {
        func line(_ type: String, _ uuid: String, parent: String?, _ content: Any) -> Data {
            (try? ConversionJSON.line(claudeLine(type, uuid, parent: parent, content: content))) ?? Data()
        }
        let transcript = ClaudeConversationReader.read([
            line("user", "u1", parent: nil, "First"),
            line("assistant", "a1", parent: "u1", [["type": "text", "text": "A1"]]),
            line("user", "u2", parent: "a1", "Second"),
            line("assistant", "a2", parent: "u2", [["type": "tool_use", "id": "toolu_x", "name": "Bash", "input": ["command": "false"]]]),
            line("user", "r2", parent: "a2", [["type": "tool_result", "tool_use_id": "toolu_x", "content": "exit 1", "is_error": true]]),
            line("user", "u3", parent: "r2", "Third"),
            line("assistant", "a3", parent: "u3", [["type": "text", "text": "A3"]]),
            line("user", "u4", parent: "a1", "Second, rephrased"),
            line("assistant", "a4", parent: "u4", [["type": "text", "text": "A2'"]]),
            line("user", "u5", parent: "a4", "And then?"),
            line("assistant", "a5", parent: "u5", [["type": "text", "text": "Done."]])
        ])
        XCTAssertEqual(userTexts(transcript), ["First", "Second, rephrased", "And then?"])
        let assistant = transcript.items.compactMap { item -> String? in
            if case let .assistant(text) = item.kind { return text }
            return nil
        }
        XCTAssertEqual(assistant, ["A1", "A2'", "Done."])
        XCTAssertFalse(transcript.items.contains { if case .shell = $0.kind { true } else { false } },
                       "the abandoned turn's tool call is not migrated")
        XCTAssertEqual(transcript.omitted, 4, "Second, its call (with its result), Third and A3")
    }

    /// A session of nothing but the user's own `!` commands still converts.
    func testASessionOfOnlyShellEscapesConverts() throws {
        try makeRoots()
        let url = home.appendingPathComponent(".claude/projects/-Users-example-projects-demo/\(claudeSourceID).jsonl")
        try writeLines([
            claudeLine("user", "u1", parent: nil, content: "<bash-input>git status</bash-input>"),
            claudeLine("user", "u2", parent: "u1", content: "<bash-stdout>clean</bash-stdout><bash-stderr></bash-stderr>"),
            claudeLine("user", "u3", parent: "u2", content: "<bash-input>ls</bash-input>"),
            claudeLine("user", "u4", parent: "u3", content: "<bash-stdout>README.md</bash-stdout><bash-stderr></bash-stderr>")
        ], to: url)
        let source = try ClaudeSessionAdapter().extractMetadata(fileURL: url)
        let result = try converter.convert(source, now: Date(timeIntervalSince1970: 1_767_000_000))
        XCTAssertEqual(result.target, .codex)
        XCTAssertEqual(result.stats.toolCallsSummarized, 2)
        let text = try String(contentsOf: URL(fileURLWithPath: result.summary.sourcePath), encoding: .utf8)
        XCTAssertTrue(text.contains("git status") && text.contains("README.md"))
    }

    private func codexUser(_ text: String) -> Data {
        (try? ConversionJSON.line(["type": "response_item", "payload": [
            "type": "message", "role": "user", "content": [["type": "input_text", "text": text]]
        ] as [String: Any]])) ?? Data()
    }

    func testCodexHarnessWrappersAreDroppedAndUserShellIsKept() {
        let transcript = CodexConversionReader.read([
            codexUser("<heartbeat>\ntick\n</heartbeat>"),
            codexUser("<subagent_notification>{\"agent\":\"x\"}</subagent_notification>"),
            codexUser("<external_codex_apps_selected_page_part_1_of_1>page</external_codex_apps_selected_page_part_1_of_1>"),
            codexUser("<permissions instructions>sandboxed</permissions instructions>"),
            codexUser("<user_shell_command>\n<command>ls</command>\n<result>a b</result>\n</user_shell_command>"),
            codexUser("<send_user_message_question_reply>Yes, go ahead</send_user_message_question_reply>"),
            codexUser("<task>Fix the failing tests</task>")
        ])
        XCTAssertEqual(transcript.omitted, 4)
        XCTAssertEqual(userTexts(transcript), [
            "<send_user_message_question_reply>Yes, go ahead</send_user_message_question_reply>",
            "<task>Fix the failing tests</task>"
        ])
        guard case let .otherTool(name, input) = transcript.items.first?.kind else {
            return XCTFail("the user's shell command is kept")
        }
        XCTAssertEqual(name, SessionConversionLimits.userShellName)
        XCTAssertTrue(input.contains("<command>ls</command>"))
    }

    /// A failed tool call stays failed in both directions.
    func testToolFailureSurvivesBothDirections() throws {
        func output(_ value: String) -> Data {
            (try? ConversionJSON.line(["type": "response_item", "payload": [
                "type": "function_call_output", "call_id": "c1", "output": value
            ] as [String: Any]])) ?? Data()
        }
        let call = (try? ConversionJSON.line(["type": "response_item", "payload": [
            "type": "function_call", "name": "exec_command", "arguments": "{\"cmd\":\"false\"}", "call_id": "c1"
        ] as [String: Any]])) ?? Data()

        let wrapped = CodexConversionReader.read([call, output("{\"output\":\"\",\"metadata\":{\"exit_code\":1}}")])
        XCTAssertTrue(wrapped.items[0].resultIsError)
        XCTAssertEqual(wrapped.items[0].result, "Exit code: 1\n")
        let header = CodexConversionReader.read([call, output("Exit code: 2\nWall time: 0.1 seconds\nOutput:\nboom")])
        XCTAssertTrue(header.items[0].resultIsError)
        let fine = CodexConversionReader.read([call, output("{\"output\":\"ok\",\"metadata\":{\"exit_code\":0}}")])
        XCTAssertFalse(fine.items[0].resultIsError)
        XCTAssertEqual(fine.items[0].result, "ok")

        // Codex → Claude: is_error on the tool_result.
        var stats = SessionConversionStats()
        var toClaude = wrapped
        toClaude.items.insert(.init(kind: .user(text: "run it", images: []), timestamp: nil), at: 0)
        let claude = String(decoding: try ClaudeTranscriptWriter.render(
            toClaude, sessionID: "s", cwd: "/Users/example", now: Date(), stats: &stats
        ), as: UTF8.self)
        XCTAssertTrue(claude.contains("\"is_error\":true"))

        // Claude → Codex: an output Codex classifies as failed.
        func codexOutput(for result: String) throws -> String {
            let source = ClaudeConversationReader.read([
                claudeUser("run it"),
                try ConversionJSON.line(["type": "assistant", "message": ["role": "assistant", "content": [[
                    "type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "false"]
                ]]]]),
                claudeUser([["type": "tool_result", "tool_use_id": "t1", "content": result, "is_error": true]])
            ])
            var stats = SessionConversionStats()
            let rollout = try CodexRolloutWriter.render(source, sessionID: "s", cwd: "/Users/example",
                                                        modelProvider: "openai", now: Date(), stats: &stats)
            let lines = String(decoding: rollout, as: UTF8.self).split(separator: "\n")
                .compactMap { ConversionJSON.object(Data($0.utf8))?["payload"] as? [String: Any] }
            return try XCTUnwrap(lines.first { $0["type"] as? String == "function_call_output" }?["output"] as? String)
        }
        let withCode = try codexOutput(for: "Exit code 2\nboom")
        XCTAssertEqual(withCode, "Exit code: 2\nOutput:\nboom")
        XCTAssertEqual(CodexToolOutput.classify(withCode).exitCode, 2)
        XCTAssertTrue(CodexToolOutput.classify(withCode).isError)
        let withoutCode = try codexOutput(for: "permission denied")
        XCTAssertTrue(CodexToolOutput.classify(withoutCode).isError)
        XCTAssertTrue(withoutCode.hasSuffix("permission denied"))
    }

    /// Claude Code encodes the folder with a non-`u` JS regex: per UTF-16
    /// code unit, so an emoji is two dashes, and the limit counts units.
    func testProjectFolderNameCountsUTF16Units() {
        XCTAssertEqual(ClaudeTranscriptWriter.projectFolderName(for: "/Users/example/😀x"), "-Users-example---x")
        XCTAssertEqual(ClaudeTranscriptWriter.projectFolderName(for: "/Users/example/é"), "-Users-example--")
        let fits = "/" + String(repeating: "😀", count: 99)
        XCTAssertEqual(ClaudeTranscriptWriter.projectFolderName(for: fits)?.count, 199)
        XCTAssertNil(ClaudeTranscriptWriter.projectFolderName(for: "/" + String(repeating: "😀", count: 100)),
                     "101 characters but 201 UTF-16 units")
    }
}
