import XCTest
@testable import VibeBarCore

/// `sessions.transcript`'s `find`, the `format: "text"` rendering of the three
/// session tools, and the cap on their descriptions.
///
/// Every id, path and message here is synthetic.
final class MCPSessionToolsTests: XCTestCase {
    private var source = FakeMCPDataSource()
    private var server = MCPServer(dataSource: FakeMCPDataSource())
    private var directory: URL!
    private var scratchURL: URL { directory.appendingPathComponent("scratch", isDirectory: true) }

    override func setUpWithError() throws {
        source = FakeMCPDataSource()
        server = MCPServer(dataSource: source, now: { FakeMCPDataSource.epoch })
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPSessionToolsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Helpers

    private func response(_ tool: String, _ arguments: [String: MCPJSON]) async throws -> MCPJSON {
        let response = try MCPTestSupport.decode(
            await server.handle(line: MCPTestSupport.call(id: 1, tool: tool, arguments: .object(arguments)))
        )
        if let error = response["error"] { throw MCPTestError("Unexpected JSON-RPC error: \(error)") }
        XCTAssertFalse(MCPTestSupport.isError(response), "\(MCPTestSupport.errorText(response) ?? "")")
        return response
    }

    private func json(_ tool: String, _ arguments: [String: MCPJSON]) async throws -> MCPJSON {
        try MCPTestSupport.structured(try await response(tool, arguments))
    }

    private func text(_ tool: String, _ arguments: [String: MCPJSON]) async throws -> String {
        var arguments = arguments
        arguments["format"] = .string("text")
        let response = try await response(tool, arguments)
        XCTAssertNil(response["result"]?["structuredContent"], "text mode carries the text only")
        return try XCTUnwrap(response["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    }

    private let sessionID = MCPJSON.string("claude:sess-42:/Users/example/.claude/projects/x/sess-42.jsonl")

    private func messages(_ count: Int, text: (Int) -> String = { "message \($0)" }) -> [SessionMessage] {
        (0..<count).map {
            SessionMessage(seq: $0, role: $0.isMultiple(of: 2) ? .user : .assistant, text: text($0), timestamp: nil)
        }
    }

    private func window(_ request: TranscriptWindowRequest, in messages: [SessionMessage],
                        reachedEndOfFile: Bool = true) -> TranscriptWindow {
        SessionIndexingBounds.window(
            for: request, in: messages, reachedEndOfFile: reachedEndOfFile, bytesRead: 1_024, fileBytes: 4_096
        )
    }

    // MARK: - find: the window

    func testFindCentresTheWindowOnTheFirstMatch() {
        let all = messages(100) { $0 == 37 || $0 == 70 ? "the socket server crashed (\($0))" : "message \($0)" }
        let result = window(TranscriptWindowRequest(radius: 2, find: "Socket Server"), in: all)
        XCTAssertEqual(result.find, TranscriptFindOutcome(query: "Socket Server", matchedSeq: 37, scanStoppedEarly: false))
        XCTAssertEqual(result.messages.map(\.seq), [35, 36, 37, 38, 39])
        XCTAssertNil(result.notice { "\($0) B" }, "a match needs no notice")
    }

    /// `find` resolves to exactly the window `around` would have produced.
    func testAResolvedFindIsTheSameWindowAsAround() {
        let all = messages(300) { $0 == 150 ? "needle" : "message \($0)" }
        let found = window(TranscriptWindowRequest(radius: 100, limit: 30, find: "needle"), in: all)
        let around = window(TranscriptWindowRequest(around: 150, radius: 100, limit: 30), in: all)
        XCTAssertEqual(found.messages, around.messages)
        XCTAssertEqual(found.nextFrom, around.nextFrom)
        XCTAssertEqual(found.reasons, around.reasons)
    }

    func testFindIsCaseInsensitiveAndWorksOnCJK() {
        let all = messages(10) { $0 == 6 ? "我们把套接字服务器重写了 SOCKET" : "message \($0)" }
        XCTAssertEqual(window(TranscriptWindowRequest(radius: 0, find: "套接字服务"), in: all).find?.matchedSeq, 6)
        XCTAssertEqual(window(TranscriptWindowRequest(radius: 0, find: "socket"), in: all).find?.matchedSeq, 6)
        XCTAssertEqual(window(TranscriptWindowRequest(radius: 0, find: "  socket \n"), in: all).find?.query, "socket")
    }

    func testAMissIsAnEmptyWindowWithANoticeAndNoCursor() {
        let result = window(TranscriptWindowRequest(find: "nowhere"), in: messages(20))
        XCTAssertTrue(result.messages.isEmpty)
        XCTAssertEqual(result.find?.matched, false)
        XCTAssertNil(result.nextFrom, "paging from a miss would only repeat the search")
        XCTAssertEqual(result.totalMessageCount, 20)
        XCTAssertFalse(result.isTruncated)
        XCTAssertEqual(result.notice { "\($0) B" }, "No message in this session contains 'nowhere'.")
    }

    func testAMissInAHeadOnlyReadSaysHowMuchWasSearched() {
        let result = window(TranscriptWindowRequest(find: "nowhere"), in: messages(20), reachedEndOfFile: false)
        XCTAssertEqual(result.find?.scanStoppedEarly, true)
        XCTAssertNil(result.totalMessageCount)
        let notice = result.notice { "\($0) B" } ?? ""
        XCTAssertTrue(notice.contains("first 1024 B of a 4096 B log"), notice)
        XCTAssertTrue(notice.contains("sessions.search indexes"), notice)
    }

    // MARK: - find: a miss names what was searched

    private func missNotice(_ request: TranscriptWindowRequest, in all: [SessionMessage],
                            reachedEndOfFile: Bool = true) -> String {
        let result = window(request, in: all, reachedEndOfFile: reachedEndOfFile)
        XCTAssertEqual(result.find?.matched, false)
        return result.notice { "\($0) B" } ?? ""
    }

    /// Only an unconstrained search that read the whole log may say the
    /// session has no such message.
    func testOnlyAnUnconstrainedCompleteMissSaysTheSessionHasNone() {
        let notice = missNotice(TranscriptWindowRequest(find: "nowhere"), in: messages(20))
        XCTAssertEqual(notice, "No message in this session contains 'nowhere'.")
    }

    /// Stepping through matches ends in a miss; earlier matches still stand.
    func testAMissAfterFindAfterSaysNoMoreMatchesAfterThatSeq() {
        let all = messages(30) { $0 == 10 ? "needle" : "message \($0)" }
        XCTAssertEqual(window(TranscriptWindowRequest(find: "needle"), in: all).find?.matchedSeq, 10)
        let notice = missNotice(TranscriptWindowRequest(find: "needle", findAfter: 10), in: all)
        XCTAssertEqual(
            notice,
            "No match for 'needle' after message #10. Matches at or before #10 still stand."
        )
        XCTAssertFalse(notice.contains("No message in this session"))
        let outcome = window(TranscriptWindowRequest(find: "needle", findAfter: 10), in: all).find
        XCTAssertEqual(outcome?.after, 10)
    }

    /// A roles filter can hide a match that exists in another role.
    func testAMissUnderARolesFilterNamesTheRoles() {
        // seq 3 is an assistant turn: the only one holding the word.
        let all = messages(10) { $0 == 3 ? "needle" : "message \($0)" }
        let notice = missNotice(TranscriptWindowRequest(roles: [.user, .tool], find: "needle"), in: all)
        XCTAssertEqual(
            notice,
            "No match for 'needle' among tool / user messages. Drop 'roles' to search every message."
        )
        XCTAssertFalse(notice.contains("No message in this session"))
    }

    func testAnEmptyRolesFilterSaysNothingWasSearched() {
        let notice = missNotice(TranscriptWindowRequest(roles: [], find: "needle"), in: messages(10))
        XCTAssertTrue(notice.contains("'roles' is empty"), notice)
    }

    /// All three constraints at once, each named.
    func testConstraintsCombineInOneNotice() {
        let all = messages(30) { $0 == 3 ? "needle" : "message \($0)" }
        let notice = missNotice(
            TranscriptWindowRequest(roles: [.user], find: "needle", findAfter: 5), in: all, reachedEndOfFile: false
        )
        XCTAssertEqual(
            notice,
            "No match for 'needle' among user messages after message #5 in the first 1024 B of a 4096 B log "
                + "— the part sessions.search indexes; later messages were not searched. "
                + "Matches at or before #5 still stand; drop 'roles' to search every message; "
                + "page on with 'from' to read past the searched part."
        )
    }

    func testFindAfterAloneWithAStoppedScanNamesBoth() {
        let notice = missNotice(
            TranscriptWindowRequest(find: "needle", findAfter: 2), in: messages(10), reachedEndOfFile: false
        )
        XCTAssertTrue(notice.hasPrefix("No match for 'needle' after message #2 in the first 1024 B"), notice)
        XCTAssertTrue(notice.contains("page on with 'from'"), notice)
    }

    /// The scoped sentence is what the agent sees, in both formats.
    func testTheScopedMissReachesBothFormats() async throws {
        let arguments: [String: MCPJSON] = [
            "id": sessionID, "find": .string("message 5"), "findAfter": .int(5)
        ]
        let structured = try await json("sessions.transcript", arguments)
        XCTAssertEqual(structured["findMatched"]?.boolValue, false)
        let expected = "No match for 'message 5' after message #5. Matches at or before #5 still stand."
        XCTAssertEqual(structured["notice"]?.stringValue, expected)
        let output = try await text("sessions.transcript", arguments)
        XCTAssertTrue(output.contains("-- note: " + expected), output)
        XCTAssertFalse(output.contains("No message in this session"), output)

        let roles = try await json("sessions.transcript", [
            "id": sessionID, "find": .string("message 5"), "roles": .array([.string("user")])
        ])
        // seq 5 is an assistant turn in the fixture.
        XCTAssertEqual(
            roles["notice"]?.stringValue,
            "No match for 'message 5' among user messages. Drop 'roles' to search every message."
        )
    }

    func testAroundOutranksFindAndFindOutranksFrom() {
        let all = messages(100) { $0 == 60 ? "needle" : "message \($0)" }
        let aroundWins = window(TranscriptWindowRequest(around: 10, radius: 1, from: 80, find: "needle"), in: all)
        XCTAssertEqual(aroundWins.messages.map(\.seq), [9, 10, 11])
        XCTAssertNil(aroundWins.find, "an ignored find reports nothing")

        let findWins = window(TranscriptWindowRequest(radius: 1, from: 80, find: "needle"), in: all)
        XCTAssertEqual(findWins.messages.map(\.seq), [59, 60, 61])

        let fromStillWorks = window(TranscriptWindowRequest(from: 80, limit: 2), in: all)
        XCTAssertEqual(fromStillWorks.messages.map(\.seq), [80, 81])
    }

    func testFindAfterReachesTheNextMatch() {
        let all = messages(50) { $0.isMultiple(of: 10) && $0 > 0 ? "needle \($0)" : "message \($0)" }
        XCTAssertEqual(window(TranscriptWindowRequest(radius: 0, find: "needle"), in: all).find?.matchedSeq, 10)
        XCTAssertEqual(
            window(TranscriptWindowRequest(radius: 0, find: "needle", findAfter: 10), in: all).find?.matchedSeq, 20
        )
        XCTAssertEqual(
            window(TranscriptWindowRequest(radius: 0, find: "needle", findAfter: 40), in: all).find?.matched, false
        )
    }

    func testFindOnlyMatchesMessagesTheRolesFilterKeeps() {
        // seq 3 is an assistant turn, seq 4 a user turn.
        let all = messages(10) { $0 == 3 || $0 == 4 ? "needle" : "message \($0)" }
        let result = window(TranscriptWindowRequest(radius: 0, roles: [.user], find: "needle"), in: all)
        XCTAssertEqual(result.find?.matchedSeq, 4)
        XCTAssertEqual(result.messages.map(\.seq), [4])
    }

    // MARK: - find: the bounded read

    private func codexLine(_ text: String, role: String = "user") -> String {
        let object: [String: Any] = [
            "type": "response_item",
            "payload": ["type": "message", "role": role, "content": [["type": "input_text", "text": text]]]
        ]
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }

    private func writeRollout(_ count: Int, needleAt: Int?) throws -> URL {
        let body = String(repeating: "context ", count: 250)
        let lines = (0..<count).map { codexLine($0 == needleAt ? "\(body) the needle is here" : "\(body) turn \($0)") }
        let url = directory.appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    /// A match past the first 1 MiB read is still found: the read grows,
    /// within the indexed-head limit, until the text turns up.
    func testFindGrowsTheReadToReachADeepMatch() throws {
        let url = try writeRollout(1_200, needleAt: 1_100)
        XCTAssertGreaterThan(SessionParsing.fileSize(url), 2 * SessionIndexingBounds.agentTranscriptInitialByteLimit)
        let result = try SessionIndexingBounds.readTranscriptWindow(
            adapter: CodexSessionAdapter(homeDirectory: directory.path),
            fileURL: url,
            request: TranscriptWindowRequest(radius: 1, find: "needle is here"),
            scratchDirectory: scratchURL
        )
        XCTAssertEqual(result.find?.matchedSeq, 1_100)
        XCTAssertEqual(result.messages.map(\.seq), [1_099, 1_100, 1_101])
        XCTAssertLessThanOrEqual(result.bytesRead, TranscriptWindowRequest.findScanByteLimit)
    }

    /// The scan stops at its bound and says so; it never parses the whole
    /// file to look for something.
    func testFindNeverReadsPastItsBoundToSearch() throws {
        let url = try writeRollout(600, needleAt: 590)
        let ceiling: Int64 = 256 * 1024
        let result = try SessionIndexingBounds.readTranscriptWindow(
            adapter: CodexSessionAdapter(homeDirectory: directory.path),
            fileURL: url,
            request: TranscriptWindowRequest(find: "needle is here"),
            byteCeiling: ceiling,
            scratchDirectory: scratchURL
        )
        XCTAssertEqual(result.find?.matched, false)
        XCTAssertEqual(result.find?.scanStoppedEarly, true)
        XCTAssertLessThanOrEqual(result.bytesRead, ceiling)
        XCTAssertLessThan(result.bytesRead, result.fileBytes)
        XCTAssertTrue(result.messages.isEmpty)
        XCTAssertNil(result.nextFrom)
        XCTAssertTrue(result.notice { MCPTranscriptDTO.megabytes($0) }?.contains("not searched") ?? false)
    }

    func testTheFindScanLimitIsTheIndexedHead() {
        XCTAssertEqual(TranscriptWindowRequest.findScanByteLimit, SessionIndexExcerptPolicy.standard.headParseByteLimit)
        XCTAssertLessThan(TranscriptWindowRequest.findScanByteLimit, SessionIndexingBounds.agentTranscriptByteCeiling)
    }

    // MARK: - find: through the tool

    func testTranscriptFindReportsTheMatchInJSON() async throws {
        let result = try await json("sessions.transcript", [
            "id": sessionID, "find": .string("MESSAGE 5"), "radius": .int(1)
        ])
        XCTAssertEqual(source.lastTranscriptWindow?.find, "MESSAGE 5")
        XCTAssertEqual(result["findMatched"]?.boolValue, true)
        XCTAssertEqual(result["matchedSeq"]?.intValue, 5)
        XCTAssertEqual(result["messages"]?.arrayValue?.compactMap { $0["seq"]?.intValue }, [4, 5, 6])
    }

    func testTranscriptFindMissIsNotAnError() async throws {
        let result = try await json("sessions.transcript", ["id": sessionID, "find": .string("absent words")])
        XCTAssertEqual(result["findMatched"]?.boolValue, false)
        XCTAssertNil(result["matchedSeq"])
        XCTAssertEqual(result["messages"]?.arrayValue?.count, 0)
        XCTAssertNotNil(result["notice"]?.stringValue)
    }

    /// The default answer gains nothing: the new fields only appear when
    /// `find` was used.
    func testAPlainTranscriptCarriesNoFindFields() async throws {
        let result = try await json("sessions.transcript", ["id": sessionID, "around": .int(2), "radius": .int(1)])
        XCTAssertNil(result["findMatched"])
        XCTAssertNil(result["matchedSeq"])
        XCTAssertNil(result["notice"])
    }

    func testBlankFindAndAStrayFindAfterAreRejected() async throws {
        for arguments: [String: MCPJSON] in [
            ["id": sessionID, "find": .string("   ")],
            ["id": sessionID, "findAfter": .int(3)],
            ["id": sessionID, "format": .string("yaml")]
        ] {
            let response = try MCPTestSupport.decode(
                await server.handle(line: MCPTestSupport.call(
                    id: 1, tool: "sessions.transcript", arguments: .object(arguments)
                ))
            )
            XCTAssertNotNil(response["error"], "\(arguments)")
        }
    }

    // MARK: - text: transcript

    private static let stamp = FakeMCPDataSource.epoch

    private func richTranscript() -> [SessionMessage] {
        let longOutput = (0..<200).map { "line \($0) of build output" }.joined(separator: "\n")
        return [
            SessionMessage(seq: 0, role: .user, text: "fix the socket server", timestamp: Self.stamp),
            SessionMessage(
                seq: 1, role: .assistant,
                text: "<thinking>I should look at the listener first, carefully.</thinking>Looking now.\n"
                    + "[Tool: Bash]\n{\"command\":\"swift build 2>&1 | tail -5\",\"description\":\"Build\",\"timeout\":600000}",
                timestamp: Self.stamp.addingTimeInterval(5)
            ),
            SessionMessage(seq: 2, role: .tool, text: longOutput, timestamp: nil),
            SessionMessage(seq: 3, role: .assistant, text: String(repeating: "x", count: 9_000), timestamp: nil),
            SessionMessage(seq: 4, role: .user, text: "thanks", timestamp: nil)
        ]
    }

    func testTextTranscriptNumbersShortensAndMarksEverything() async throws {
        source.transcriptMessagesOverride = richTranscript()
        let output = try await text("sessions.transcript", ["id": sessionID, "from": .int(0), "limit": .int(4)])

        XCTAssertTrue(output.hasPrefix("claude:abc-123 · Claude Code · Refactor the socket server · demo"), output)
        XCTAssertTrue(output.contains("\n#0 user · 2026-01-01T00:00:00Z\nfix the socket server\n"), output)
        XCTAssertTrue(output.contains("#1 assistant · 2026-01-01T00:00:05Z"), output)
        // Thinking is left out, with its size.
        XCTAssertFalse(output.contains("look at the listener"), output)
        XCTAssertTrue(output.contains("[thinking omitted; 47 chars]Looking now."), output)
        // The call is one line: name, the two most telling arguments, a marker.
        XCTAssertTrue(output.contains(
            "→ Bash(command: \"swift build 2>&1 | tail -5\", description: \"Build\") [args shortened;"
        ), output)
        XCTAssertFalse(output.contains("600000"), output)
        // Tool output keeps its head and names its full size.
        XCTAssertTrue(output.contains("line 0 of build output"), output)
        XCTAssertFalse(output.contains("line 199 of build output"), output)
        XCTAssertTrue(output.contains("[… tool output shortened to "), output)
        XCTAssertTrue(output.contains("of build output\n[… tool output"), "the preview ends on a whole line")
        // The window clipped message 3; the text says so.
        XCTAssertTrue(output.contains("[… message clipped; 9,000 bytes in full; full=true lifts the clip]"), output)
        // The closing line: span, count, cursor.
        XCTAssertTrue(output.hasSuffix("-- messages 0–3 of 5 · more: from=4"), output)
    }

    func testTextTrailerSaysEndWhenThereIsNoMore() async throws {
        let output = try await text("sessions.transcript", ["id": sessionID, "from": .int(6)])
        XCTAssertTrue(output.hasSuffix("-- messages 6–7 of 8 · end"), output)
    }

    func testTextTrailerGivesALowerBoundWhenTheReadStoppedShort() async throws {
        source.transcriptReachedEndOfFile = false
        let output = try await text("sessions.transcript", ["id": sessionID, "from": .int(0), "limit": .int(3)])
        XCTAssertTrue(output.hasSuffix("-- messages 0–2 of ≥8 · more: from=3"), output)
    }

    func testFullKeepsToolCallsOutputAndLongMessagesWhole() async throws {
        source.transcriptMessagesOverride = richTranscript()
        let output = try await text("sessions.transcript", [
            "id": sessionID, "from": .int(0), "limit": .int(5), "full": .bool(true)
        ])
        XCTAssertTrue(output.contains("[Tool: Bash]\n{\"command\""), output)
        XCTAssertTrue(output.contains("600000"), output)
        XCTAssertTrue(output.contains("line 199 of build output"), output)
        XCTAssertTrue(output.contains("I should look at the listener"), output)
        XCTAssertTrue(output.contains(String(repeating: "x", count: 9_000)), "full lifts the per-message clip")
        XCTAssertFalse(output.contains("[…"), output)
        XCTAssertTrue(output.hasSuffix("-- messages 0–4 of 5 · end"), output)
    }

    /// `full` lifts the per-message clip, never the response budget.
    func testFullStillHonoursTheResponseBudget() {
        let giant = String(repeating: "界", count: 200_000) // 600 000 UTF-8 bytes
        let result = window(
            TranscriptWindowRequest(from: 0, limit: 2, full: true),
            in: [SessionMessage(seq: 0, role: .tool, text: giant, timestamp: nil),
                 SessionMessage(seq: 1, role: .user, text: "next", timestamp: nil)]
        )
        XCTAssertEqual(result.messages.count, 1)
        XCTAssertLessThanOrEqual(result.messages[0].text.utf8.count, TranscriptWindowRequest.maximumTextBytes)
        XCTAssertTrue(result.textTruncated[0])
        XCTAssertTrue(result.reasons.contains(.byteBudget))
        XCTAssertEqual(result.nextFrom, 1)
    }

    /// Both formats are cut from one window: the same seqs, the same cursor.
    func testTextAndJSONCoverTheSameMessages() async throws {
        source.transcriptMessagesOverride = richTranscript()
        for arguments: [String: MCPJSON] in [
            ["id": sessionID, "from": .int(1), "limit": .int(2)],
            ["id": sessionID, "around": .int(2), "radius": .int(1)],
            ["id": sessionID, "find": .string("thanks"), "radius": .int(2)],
            ["id": sessionID, "roles": .array([.string("user")])]
        ] {
            let structured = try await json("sessions.transcript", arguments)
            let jsonSeqs = structured["messages"]?.arrayValue?.compactMap { $0["seq"]?.intValue } ?? []
            let output = try await text("sessions.transcript", arguments)
            let textSeqs = output.split(separator: "\n").compactMap { line -> Int? in
                guard line.hasPrefix("#") else { return nil }
                return Int(line.dropFirst().prefix { $0.isNumber })
            }
            XCTAssertEqual(textSeqs, jsonSeqs, "\(arguments)")
            if let next = structured["nextFrom"]?.intValue {
                XCTAssertTrue(output.hasSuffix("more: from=\(next)"), output)
            } else {
                XCTAssertTrue(output.hasSuffix("end"), output)
            }
        }
    }

    func testTextFindSaysWhereItLanded() async throws {
        let hit = try await text("sessions.transcript", ["id": sessionID, "find": .string("message 5"), "radius": .int(0)])
        XCTAssertTrue(hit.contains("-- find: matched #5 · next match: findAfter=5"), hit)
        let miss = try await text("sessions.transcript", ["id": sessionID, "find": .string("absent")])
        XCTAssertTrue(miss.contains("-- find: no match"), miss)
        XCTAssertTrue(miss.contains("-- note: No message in this session contains 'absent'."), miss)
        XCTAssertTrue(miss.hasSuffix("-- no messages in this window (session has 8) · end"), miss)
    }

    func testACallShownWholeCarriesNoMarker() {
        XCTAssertEqual(
            MCPSessionText.toolCallSummary(name: "Read", arguments: "{\"file_path\":\"/Users/example/a.swift\"}"),
            "→ Read(file_path: \"/Users/example/a.swift\")"
        )
        XCTAssertEqual(MCPSessionText.toolCallSummary(name: "Stop", arguments: nil), "→ Stop()")
    }

    func testThinkingRemovalLeavesAnUnclosedTagAlone() {
        XCTAssertEqual(MCPSessionText.withoutThinking("a <think>b</think> c <think>d"), "a [think omitted; 1 chars] c <think>d")
    }

    // MARK: - text: search and list

    func testTextSearchIsOneLinePerHitWithAPlainSnippet() async throws {
        let output = try await text("sessions.search", ["query": .string("socket")])
        let lines = output.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "claude:abc-123 · Claude Code · Refactor the socket server · demo · 2026-01-01T00:10:00Z")
        XCTAssertEqual(lines[1], "  #4: the socket server")
        XCTAssertFalse(output.contains("<b>"))
        XCTAssertTrue(lines.last?.contains("sessions.transcript {id, find: \"socket\"") ?? false, output)
        XCTAssertFalse(output.contains("/Users/example"), "the short id leaves the path out")
    }

    /// The short id the text form prints is a valid `id` for the transcript.
    func testTheShortIDOpensTheTranscript() async throws {
        _ = try await json("sessions.transcript", ["id": .string("claude:abc-123")])
        XCTAssertEqual(source.lastTranscriptLocator, SessionLocator(provider: .claude, sessionID: "abc-123"))
    }

    func testTextSearchExplainsAnEmptyResult() async throws {
        source.searchHits = []
        let output = try await text("sessions.search", ["query": .string("nothing")])
        XCTAssertTrue(output.hasPrefix("No hits."), output)
        XCTAssertTrue(output.contains("-- hint: The index is as fresh as Vibe Bar's last sweep"), output)
    }

    func testTextListPagesByOffset() async throws {
        source.listTotalCount = 120
        source.listHasMore = true
        let output = try await text("sessions.list", ["offset": .int(50), "limit": .int(1)])
        XCTAssertTrue(output.hasPrefix("claude:abc-123 · Claude Code · Refactor the socket server"), output)
        XCTAssertFalse(output.contains("\n  "), "a listing has no snippet line")
        XCTAssertTrue(output.hasSuffix("-- rows 50–50 of 120 · more: offset=51"), output)
    }

    // MARK: - hints (JSON)

    func testAReviewHitCarriesAHintAndAnOrdinaryOneDoesNot() async throws {
        let plain = try await json("sessions.search", ["query": .string("socket")])
        XCTAssertNil(plain["hint"])
        source.searchMatchedReviews = [FakeMCPDataSource.sessionSummary.id: FakeMCPDataSource.sessionSummary]
        let review = try await json("sessions.search", ["query": .string("socket")])
        XCTAssertTrue(review["hint"]?.stringValue?.contains("matchedReview.id") ?? false)
    }

    func testABodyIndexOffMissSaysOnlyTitlesWereSearched() async throws {
        source.searchHits = []
        source.searchBodyIndexed = false
        let result = try await json("sessions.search", ["query": .string("anything")])
        XCTAssertTrue(result["hint"]?.stringValue?.contains("only titles and project paths") ?? false)
    }

    func testAWithheldCountExplainsItself() async throws {
        source.listTotalCount = nil
        let result = try await json("sessions.list", ["models": .array([.string("claude-opus-4-7")])])
        XCTAssertNil(result["totalCount"])
        XCTAssertTrue(result["hint"]?.stringValue?.contains("hasMore") ?? false)
    }

    // MARK: - Descriptions stay short

    /// Every agent session pays for these strings. The edge cases moved to
    /// parameters, response hints and the skill; this keeps them from
    /// growing back.
    func testSessionToolDescriptionsStayShort() {
        let tools = [MCPToolCatalog.sessionsSearch, MCPToolCatalog.sessionsList, MCPToolCatalog.sessionsTranscript]
        for tool in tools {
            XCTAssertLessThanOrEqual(
                tool.description.count, MCPToolCatalog.sessionDescriptionCharacterLimit,
                "\(tool.name) is \(tool.description.count) characters"
            )
        }
        XCTAssertLessThanOrEqual(tools.reduce(0) { $0 + $1.description.count }, 1_500)
        // What each one must still say: how to hand off to the others.
        XCTAssertTrue(MCPToolCatalog.sessionsSearch.description.contains("sessions.transcript"))
        XCTAssertTrue(MCPToolCatalog.sessionsSearch.description.contains("find"))
        XCTAssertTrue(MCPToolCatalog.sessionsList.description.contains("sessions.search"))
        XCTAssertTrue(MCPToolCatalog.sessionsTranscript.description.contains("sourcePath"))
        XCTAssertTrue(MCPToolCatalog.sessionsTranscript.description.contains("nextFrom"))
    }

    /// The guidance cut from the descriptions still exists somewhere an agent
    /// reads: the tools resource.
    func testTheToolsGuideKeepsTheEdgeCases() {
        let guide = MCPResourceCatalog.toolsGuide
        for phrase in ["matchedReview", "body indexing", "last sweep", "totalCount", "totalMessageCount",
                       "find", "format: \"text\"", "autoReviewCount"] {
            XCTAssertTrue(guide.contains(phrase), "vibebar://tools lost '\(phrase)'")
        }
    }
}
