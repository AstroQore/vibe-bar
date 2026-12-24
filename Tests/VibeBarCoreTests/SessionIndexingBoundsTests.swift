import XCTest
import SQLite3
@testable import VibeBarCore

final class SessionIndexingBoundsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarSessionIndexingBounds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var scratchURL: URL { directory.appendingPathComponent("scratch", isDirectory: true) }

    // MARK: - Document trimming

    func testTrimmedCapsMessagesByRoleAndStopsAtBudget() {
        let policy = SessionIndexExcerptPolicy(
            toolExcerptCharacters: 10,
            proseExcerptCharacters: 20,
            sessionExcerptBytes: 60
        )
        let document = TranscriptDocument(
            messages: [
                SessionMessage(seq: 0, role: .user, text: String(repeating: "u", count: 40), timestamp: nil),
                SessionMessage(seq: 1, role: .tool, text: String(repeating: "t", count: 40), timestamp: nil),
                SessionMessage(seq: 2, role: .assistant, text: "short", timestamp: nil),
                SessionMessage(seq: 3, role: .user, text: String(repeating: "z", count: 40), timestamp: nil)
            ],
            totalMessageCount: 4,
            truncated: false
        )

        let trimmed = SessionIndexingBounds.trimmed(document, policy: policy, headTruncated: false, provider: .claude)
        // user 40→21 ("…" included), tool 40→11, assistant 5; the fourth
        // message (21 bytes… the ellipsis is 3 UTF-8 bytes, so 20+3=23)
        // would push past the 60-byte budget and everything stops there.
        XCTAssertEqual(trimmed.messages.count, 3)
        XCTAssertEqual(trimmed.messages[0].text.count, 21)
        XCTAssertTrue(trimmed.messages[0].text.hasSuffix("…"))
        XCTAssertEqual(trimmed.messages[1].text.count, 11)
        XCTAssertEqual(trimmed.messages[2].text, "short")
        XCTAssertTrue(trimmed.truncated)
        XCTAssertEqual(trimmed.totalMessageCount, 4)
    }

    func testTrimmedLeavesCompliantDocumentAlone() {
        let document = TranscriptDocument(
            messages: [
                SessionMessage(seq: 0, role: .user, text: "hello", timestamp: nil),
                SessionMessage(seq: 1, role: .tool, text: "[Tool: ls]", timestamp: nil)
            ],
            totalMessageCount: 2,
            truncated: false
        )
        let trimmed = SessionIndexingBounds.trimmed(document, policy: .standard, headTruncated: false, provider: .claude)
        XCTAssertEqual(trimmed, document)
    }

    // MARK: - Codex fallback title past 256 KiB

    /// A current rollout: a ~200 KiB `session_meta` (base instructions),
    /// settings records, ~100 KiB of reasoning before the first user prompt
    /// (which so lands between 256 and 512 KiB), then a long session. No
    /// `thread_name` anywhere. A budgeted pass — what the app runs — must
    /// still title it from that prompt, and stay inside the per-file cap.
    @discardableResult
    private func writeRolloutWithLatePrompt(id: String = "019c0000-0000-7000-8000-00000000abcd") throws -> URL {
        let stamp = "2026-12-01T10:00:00.000Z"
        func json(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        var lines = [try json(["type": "session_meta", "timestamp": stamp, "payload": [
            "id": id, "timestamp": stamp, "cwd": "/Users/example/Code/demo", "originator": "codex_cli_rs",
            "base_instructions": ["text": String(repeating: "i", count: 200 * 1024)]
        ]])]
        for _ in 0..<9 {
            lines.append(try json(["type": "turn_context", "timestamp": stamp, "payload": ["model": "gpt-5"]]))
        }
        for _ in 0..<2 {
            lines.append(try json(["type": "event_msg", "timestamp": stamp,
                                   "payload": ["type": "agent_reasoning", "text": String(repeating: "r", count: 50 * 1024)]]))
        }
        let promptOffset = lines.joined(separator: "\n").utf8.count
        lines.append(try json(["type": "response_item", "timestamp": stamp, "payload": [
            "type": "message", "role": "user",
            "content": [["type": "input_text", "text": "Untangle the quokka build graph"]]
        ]]))
        for index in 0..<40 {
            lines.append(try json(["type": "response_item", "timestamp": stamp, "payload": [
                "type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": "step \(index) " + String(repeating: "a", count: 32 * 1024)]]
            ]]))
        }
        XCTAssertGreaterThan(promptOffset, 256 * 1024)
        XCTAssertLessThan(promptOffset, 480 * 1024)
        let folder = directory.appendingPathComponent(".codex/sessions/2026/12/01", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("rollout-2026-12-01T10-00-00-\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testBudgetedIndexTitlesACodexRolloutWhosePromptIsPast256KiB() async throws {
        let url = try writeRolloutWithLatePrompt()
        let store = try SessionIndexStore(url: directory.appendingPathComponent("index.sqlite3"))
        let registry = SessionIndexingBounds.boundedRegistry(
            SessionProviderRegistry(adapters: [CodexSessionAdapter(homeDirectory: directory.path)]),
            scratchDirectory: scratchURL
        )
        let index = SessionIndexService(homeDirectory: directory.path, store: store, registry: registry,
                                        bodyIndexing: { true })
        let result = await index.refreshIndexBatch(budget: SessionIndexRefreshBudget(
            maxFiles: 32, maxBytes: 16 * 1024 * 1024, maxFileBytes: 9 * 1024 * 1024
        ))
        XCTAssertEqual(result.written, 1)
        XCTAssertEqual(result.deferred, 0)
        let rows = try await store.allSummaries()
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.title, "Untangle the quokka build graph")

        // The plan for the largest rollout a body-indexing pass reads still
        // fits the 9 MiB per-file cap.
        let bounded = BoundedSessionAdapter(inner: CodexSessionAdapter(homeDirectory: directory.path),
                                            policy: .standard, scratchDirectory: scratchURL)
        let plan = try XCTUnwrap(bounded.boundedIndexReadPlan(fileURL: url, sourceBytes: 1 << 30, indexBodies: true))
        XCTAssertLessThanOrEqual(plan.estimatedBytes, 9 * 1024 * 1024)
    }

    /// Reparse v3: an untitled Codex row — what a 256 KiB head left — has
    /// its cursor dropped and is titled by the next pass; a titled row is
    /// left alone.
    func testReparseV3RereadsOnlyUntitledCodexRows() async throws {
        try writeRolloutWithLatePrompt()
        try writeRolloutWithLatePrompt(id: "019c0000-0000-7000-8000-00000000beef")
        let databaseURL = directory.appendingPathComponent("index.sqlite3")
        let stampURL = directory.appendingPathComponent("reparse.json")
        let store = try SessionIndexStore(url: databaseURL)
        let registry = SessionIndexingBounds.boundedRegistry(
            SessionProviderRegistry(adapters: [CodexSessionAdapter(homeDirectory: directory.path)]),
            scratchDirectory: scratchURL
        )
        let index = SessionIndexService(homeDirectory: directory.path, store: store, registry: registry,
                                        bodyIndexing: { true })
        await index.refreshIndex()
        // As an earlier build stored it.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let database = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(database,
            "UPDATE sessions SET title = NULL WHERE session_id = '019c0000-0000-7000-8000-00000000abcd'",
            nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(database)
        await index.refreshIndex()
        var titles = Dictionary(uniqueKeysWithValues: try await store.allSummaries().map { ($0.sessionID, $0.title) })
        XCTAssertEqual(titles["019c0000-0000-7000-8000-00000000abcd"], .some(nil), "an unchanged file is not read again")

        try Data(#"{"version":2}"#.utf8).write(to: stampURL)
        let outcome = SessionIndexReparse.runIfNeeded(databaseURL: databaseURL, stampURL: stampURL)
        XCTAssertEqual(outcome, SessionIndexReparse.Outcome(version: 3, cursorsDropped: 1))
        await index.refreshIndex()
        titles = Dictionary(uniqueKeysWithValues: try await store.allSummaries().map { ($0.sessionID, $0.title) })
        XCTAssertEqual(titles["019c0000-0000-7000-8000-00000000abcd"], "Untangle the quokka build graph")
        XCTAssertEqual(titles["019c0000-0000-7000-8000-00000000beef"], "Untangle the quokka build graph")
    }

    // MARK: - Head-bounded parsing

    private func codexLine(role: String, text: String) -> String {
        let payload: [String: Any] = [
            "type": "message",
            "role": role,
            "content": [["type": "input_text", "text": text]]
        ]
        let object: [String: Any] = ["type": "response_item", "payload": payload]
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8)!
    }

    func testOversizedCodexRolloutParsesHeadOnly() throws {
        // Two real messages; a head limit that ends inside the second line,
        // so only the first survives (the partial trailing line is skipped).
        let first = codexLine(role: "user", text: "alpha bravo charlie")
        let second = codexLine(role: "assistant", text: "delta echo foxtrot")
        let fileURL = directory.appendingPathComponent("rollout-big.jsonl")
        try Data((first + "\n" + second + "\n").utf8).write(to: fileURL)

        var policy = SessionIndexExcerptPolicy.standard
        policy.headParseByteLimit = Int64(first.utf8.count + 10)
        let adapter = BoundedSessionAdapter(
            inner: CodexSessionAdapter(homeDirectory: directory.path),
            policy: policy,
            scratchDirectory: scratchURL
        )

        let document = try adapter.parseTranscript(fileURL: fileURL, range: nil)
        XCTAssertEqual(document.messages.map(\.text), ["alpha bravo charlie"])
        XCTAssertTrue(document.truncated)

        // The head copy is scratch, and it must not outlive the parse.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: scratchURL.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testSmallRolloutParsesWholeFile() throws {
        let first = codexLine(role: "user", text: "alpha bravo charlie")
        let second = codexLine(role: "assistant", text: "delta echo foxtrot")
        let fileURL = directory.appendingPathComponent("rollout-small.jsonl")
        try Data((first + "\n" + second + "\n").utf8).write(to: fileURL)

        let adapter = BoundedSessionAdapter(
            inner: CodexSessionAdapter(homeDirectory: directory.path),
            policy: .standard,
            scratchDirectory: scratchURL
        )
        let document = try adapter.parseTranscript(fileURL: fileURL, range: nil)
        XCTAssertEqual(
            document.messages.map(\.text),
            ["alpha bravo charlie", "delta echo foxtrot"]
        )
        XCTAssertFalse(document.truncated)
    }

    func testExplicitRangeBypassesTheBounds() throws {
        // A viewer-shaped read (range != nil) must see the full text even
        // when it exceeds every indexing cap.
        let long = String(repeating: "verbose tool output ", count: 500)
        let line = codexLine(role: "assistant", text: long)
        let fileURL = directory.appendingPathComponent("rollout-view.jsonl")
        try Data((line + "\n").utf8).write(to: fileURL)

        var policy = SessionIndexExcerptPolicy.standard
        policy.proseExcerptCharacters = 10
        let adapter = BoundedSessionAdapter(
            inner: CodexSessionAdapter(homeDirectory: directory.path),
            policy: policy,
            scratchDirectory: scratchURL
        )
        let document = try adapter.parseTranscript(fileURL: fileURL, range: 0..<1)
        XCTAssertEqual(document.messages.first?.text, long)
    }

    // MARK: - The viewer's own bound

    func testStandardHeadLimitStaysWellAboveTheExcerptBudget() {
        // The head copy exists to bound *memory*, and the excerpt budget is
        // what it feeds; 64 MiB was two orders of magnitude past saturation.
        let policy = SessionIndexExcerptPolicy.standard
        XCTAssertEqual(policy.headParseByteLimit, 8 * 1024 * 1024)
        XCTAssertGreaterThan(policy.headParseByteLimit, Int64(policy.sessionExcerptBytes) * 16)
        // The viewer reads more than the indexer, and still not the file.
        XCTAssertGreaterThan(
            SessionIndexingBounds.viewerHeadParseByteLimit,
            policy.headParseByteLimit
        )
    }

    func testReadTranscriptBoundsALargeLogAndReportsIt() throws {
        let first = codexLine(role: "user", text: "alpha bravo charlie")
        let second = codexLine(role: "assistant", text: "delta echo foxtrot")
        let fileURL = directory.appendingPathComponent("rollout-viewer.jsonl")
        let contents = first + "\n" + second + "\n"
        try Data(contents.utf8).write(to: fileURL)

        let read = try SessionIndexingBounds.readTranscript(
            adapter: CodexSessionAdapter(homeDirectory: directory.path),
            fileURL: fileURL,
            headByteLimit: Int64(first.utf8.count + 10),
            scratchDirectory: scratchURL
        )
        XCTAssertTrue(read.isHeadTruncated)
        XCTAssertTrue(read.document.truncated)
        XCTAssertEqual(read.document.messages.map(\.text), ["alpha bravo charlie"])
        XCTAssertEqual(read.fileByteSize, Int64(contents.utf8.count))
        // Full text, unlike the indexing path: the viewer applies no excerpt
        // trim at all, only the byte bound.
        XCTAssertTrue((try? FileManager.default.contentsOfDirectory(atPath: scratchURL.path))?.isEmpty ?? true)
    }

    func testCompressedIndexingBoundsDecodedBytesAndDetectsEndOfFile() throws {
        let first = Data((codexLine(role: "user", text: "First indexed message") + "\n").utf8)
        let last = Data(("\n" + codexLine(role: "assistant", text: "Far beyond the decoded budget") + "\n").utf8)
        let compressed = ZstdRawFrame.wrap(first) + ZstdRawFrame.repeatedByte(32, count: 32 * 1024) + ZstdRawFrame.wrap(last)
        let fileURL = directory.appendingPathComponent("rollout-decoded.jsonl.zst")
        try compressed.write(to: fileURL)
        let inner = CodexSessionAdapter(homeDirectory: directory.path)
        let adapter = BoundedSessionAdapter(
            inner: inner,
            policy: SessionIndexExcerptPolicy(headParseByteLimit: 1024),
            scratchDirectory: scratchURL
        )

        XCTAssertLessThan(compressed.count, 1024)
        let truncated = try adapter.parseTranscript(fileURL: fileURL, range: nil)
        XCTAssertTrue(truncated.truncated)
        XCTAssertEqual(truncated.messages.map(\.text), ["First indexed message"])

        try ZstdRawFrame.wrap(first).write(to: fileURL)
        let exactLimit = try SessionIndexingBounds.readHead(
            adapter: inner, fileURL: fileURL, limit: Int64(first.count), scratchDirectory: scratchURL
        )
        XCTAssertFalse(exactLimit.isHeadTruncated)
        XCTAssertEqual(exactLimit.document.messages.count, 1)

        try Data(ZstdRawFrame.wrap(first).dropLast()).write(to: fileURL)
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: fileURL, range: nil))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratchURL.path).isEmpty)
    }

    func testReadTranscriptWithNoLimitReadsTheWholeFile() throws {
        let first = codexLine(role: "user", text: "alpha bravo charlie")
        let second = codexLine(role: "assistant", text: "delta echo foxtrot")
        let fileURL = directory.appendingPathComponent("rollout-whole.jsonl")
        try Data((first + "\n" + second + "\n").utf8).write(to: fileURL)

        let read = try SessionIndexingBounds.readTranscript(
            adapter: CodexSessionAdapter(homeDirectory: directory.path),
            fileURL: fileURL,
            headByteLimit: nil,
            scratchDirectory: scratchURL
        )
        XCTAssertFalse(read.isHeadTruncated)
        XCTAssertFalse(read.document.truncated)
        XCTAssertEqual(
            read.document.messages.map(\.text),
            ["alpha bravo charlie", "delta echo foxtrot"]
        )
    }

    // MARK: - Cancellation

    /// The bound is what keeps the uninterruptible window small; this is the
    /// other half — a read that is cancelled before the adapter is handed
    /// anything must not produce a document at all.
    func testCancelledReadThrowsBeforeParsing() throws {
        let line = codexLine(role: "user", text: "alpha bravo charlie")
        let fileURL = directory.appendingPathComponent("rollout-cancel.jsonl")
        try Data((line + "\n").utf8).write(to: fileURL)

        let adapter = CountingAdapter(inner: CodexSessionAdapter(homeDirectory: directory.path))
        XCTAssertThrowsError(
            try SessionIndexingBounds.readTranscript(
                adapter: adapter,
                fileURL: fileURL,
                headByteLimit: nil,
                scratchDirectory: scratchURL,
                isCancelled: { true }
            )
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(adapter.parseCount.value, 0, "a cancelled read must not reach the parser")
    }

    /// Cancellation that arrives during the head copy has to abort the copy
    /// itself — the chunk loop is the only place this code is in control of a
    /// gigabyte-scale read.
    func testCancellationDuringTheHeadCopyAbortsAndLeavesNoScratch() throws {
        // Comfortably more than one 4 MiB chunk, so the loop runs more than
        // once and the check between chunks is the thing under test.
        let filler = codexLine(role: "assistant", text: String(repeating: "x", count: 4 * 1024 * 1024))
        let fileURL = directory.appendingPathComponent("rollout-chunked.jsonl")
        try Data((filler + "\n" + filler + "\n" + filler + "\n").utf8).write(to: fileURL)

        let adapter = CountingAdapter(inner: CodexSessionAdapter(homeDirectory: directory.path))
        // False first (so the copy starts), then true from the second chunk.
        let calls = Counter()
        XCTAssertThrowsError(
            try SessionIndexingBounds.readTranscript(
                adapter: adapter,
                fileURL: fileURL,
                headByteLimit: 8 * 1024 * 1024,
                scratchDirectory: scratchURL,
                isCancelled: { calls.increment() > 2 }
            )
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(adapter.parseCount.value, 0, "the parse must never start")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: scratchURL.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "an aborted head copy must not leave its partial file behind")
    }

    /// A parse that finished while the caller was cancelled is a whole
    /// transcript in memory; it gets dropped here rather than travelling to
    /// the caller's own check.
    func testAFinishedParseIsDiscardedWhenCancellationArrivedDuringIt() throws {
        let line = codexLine(role: "user", text: "alpha bravo charlie")
        let fileURL = directory.appendingPathComponent("rollout-late-cancel.jsonl")
        try Data((line + "\n").utf8).write(to: fileURL)

        // False on the way in, true on the way out — cancellation landing
        // while the adapter was busy.
        let calls = Counter()
        let adapter = CountingAdapter(inner: CodexSessionAdapter(homeDirectory: directory.path))
        XCTAssertThrowsError(
            try SessionIndexingBounds.readTranscript(
                adapter: adapter,
                fileURL: fileURL,
                headByteLimit: nil,
                scratchDirectory: scratchURL,
                isCancelled: { calls.increment() > 1 }
            )
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(adapter.parseCount.value, 1)
    }

    func testCancelledIndexingDoesNotStartATranscriptParse() async throws {
        let line = codexLine(role: "user", text: "alpha bravo charlie")
        let fileURL = directory.appendingPathComponent("rollout-indexing.jsonl")
        try Data((line + "\n").utf8).write(to: fileURL)

        let parser = CountingAdapter(inner: CodexSessionAdapter(homeDirectory: directory.path))
        let adapter = BoundedSessionAdapter(inner: parser, policy: .standard, scratchDirectory: scratchURL)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try adapter.parseTranscript(fileURL: fileURL, range: nil)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("An index task cancelled before the read must not parse a transcript")
        } catch is CancellationError {
            XCTAssertEqual(parser.parseCount.value, 0)
        }
    }

    /// A thread-safe call counter — the cancellation predicate is
    /// `@escaping`-adjacent and read from the same thread, but the adapter's
    /// counter is shared with the reader.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        @discardableResult
        func increment() -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    /// Forwards everything, and counts the one call the tests care about.
    private struct CountingAdapter: SessionProviderAdapter {
        let inner: any SessionProviderAdapter
        let parseCount = Counter()

        var provider: SessionProvider { inner.provider }

        func roots(homeDirectory: String) -> [URL] { inner.roots(homeDirectory: homeDirectory) }

        func discoverSessionFiles(homeDirectory: String) -> [URL] {
            inner.discoverSessionFiles(homeDirectory: homeDirectory)
        }

        func extractMetadata(fileURL: URL) throws -> SessionSummary {
            try inner.extractMetadata(fileURL: fileURL)
        }

        func deletionPlan(for summary: SessionSummary, homeDirectory: String) throws -> SessionDeletionPlan {
            try inner.deletionPlan(for: summary, homeDirectory: homeDirectory)
        }

        func parseTranscript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
            parseCount.increment()
            return try inner.parseTranscript(fileURL: fileURL, range: range)
        }
    }

    func testHeadBoundNeverAppliesToAStoreThatCannotBeCutAtAnOffset() {
        // A SQLite or protobuf store truncated at a byte offset is not a
        // shorter session, it is a corrupt one.
        for provider in SessionProvider.allCases
        where !SessionIndexingBounds.headTruncatableProviders.contains(provider) {
            XCTAssertFalse(
                SessionIndexingBounds.headTruncatableProviders.contains(provider),
                "\(provider.rawValue) must not be head-truncated"
            )
        }
        XCTAssertEqual(
            SessionIndexingBounds.headTruncatableProviders,
            [.codex, .claude, .claudeCowork, .muse]
        )
    }

    // MARK: - Maintenance gate

    func testMaintenanceGateRefusesASecondClaimUntilItIsReleased() async {
        let gate = SessionIndexMaintenanceGate()
        let firstClaim = await gate.tryAcquire()
        XCTAssertTrue(firstClaim, "a free gate is claimable")
        let secondClaim = await gate.tryAcquire()
        XCTAssertFalse(secondClaim, "a held gate refuses the maintenance pass")
        await gate.release()
        let afterRelease = await gate.tryAcquire()
        XCTAssertTrue(afterRelease, "release hands the gate back")
        await gate.release()
    }

    func testMaintenanceGateMakesAWaiterRunAfterTheHolder() async throws {
        // `acquire` is the refresh side: it waits rather than skipping.
        let gate = SessionIndexMaintenanceGate()
        try await gate.acquire()
        let order = OrderRecorder()

        let waiter = Task {
            try? await gate.acquire()
            await order.append("second")
            await gate.release()
        }
        // Give the waiter a chance to park on the gate before releasing.
        try? await Task.sleep(for: .milliseconds(50))
        await order.append("first")
        await gate.release()
        await waiter.value

        let recorded = await order.entries
        XCTAssertEqual(recorded, ["first", "second"])
    }

    private actor OrderRecorder {
        var entries: [String] = []
        func append(_ value: String) { entries.append(value) }
    }

    /// A refresh parked behind the launch compactor's multi-minute pass has
    /// to be able to give up when the Workbench closes. A non-cancellable
    /// continuation held that task alive for the rest of the compaction.
    func testAWaitingAcquireGivesUpWhenItsTaskIsCancelled() async throws {
        let gate = SessionIndexMaintenanceGate()
        try await gate.acquire()

        let waiter = Task { () -> Bool in
            do {
                try await gate.acquire()
                return false
            } catch {
                return error is CancellationError
            }
        }
        // Let it park on the gate before cancelling.
        try? await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        let threw = await waiter.value
        XCTAssertTrue(threw, "a cancelled wait must throw rather than hang")

        // And it claimed nothing on the way out, so the holder's release
        // still leaves the gate free rather than double-held.
        await gate.release()
        let claimable = await gate.tryAcquire()
        XCTAssertTrue(claimable, "a cancelled waiter must not have taken the gate")
        await gate.release()
    }

    /// Cancelled before it ever waits: the free-gate fast path has to check
    /// too, or a closing window still starts an 11 000-file sweep.
    func testAcquireOnAFreeGateStillHonoursAnAlreadyCancelledTask() async {
        let gate = SessionIndexMaintenanceGate()
        let task = Task { () -> Bool in
            // A new task can start running before the cancel below lands,
            // and a free gate then simply grants the claim — what failed on
            // a loaded CI runner. Poll on the clock until the cancel has
            // landed, so `acquire` always runs on an already-cancelled task.
            var polls = 0
            while !Task.isCancelled, polls < 300 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                polls += 1
            }
            do {
                try await gate.acquire()
                return false
            } catch {
                return error is CancellationError
            }
        }
        task.cancel()
        let threw = await task.value
        XCTAssertTrue(threw)
        let claimable = await gate.tryAcquire()
        XCTAssertTrue(claimable, "the gate was never claimed")
        await gate.release()
    }

    func testBoundedRegistryKeepsProvidersAndOrder() {
        let registry = SessionProviderRegistry.standard(homeDirectory: directory.path)
        let bounded = SessionIndexingBounds.boundedRegistry(
            registry,
            scratchDirectory: scratchURL
        )
        XCTAssertEqual(bounded.providers, registry.providers)
        XCTAssertTrue(bounded.adapter(for: .grok) is GrokSessionAdapter)
        XCTAssertTrue(bounded.adapter(for: .cursor) is CursorSessionAdapter)
        let wrapped = bounded.adapters.filter { $0.provider != .grok && $0.provider != .cursor }
        XCTAssertTrue(wrapped.allSatisfy { $0 is BoundedSessionAdapter })
    }
    func testCodexIDEEnvelopeIsStrippedBeforeTheCap() {
        // Kilobytes of editor context ahead of the marker: a raw-text cap
        // would cut both the marker and the request away and the index
        // would only ever see the context prefix.
        let context = "# Context from my IDE setup:\n" + String(repeating: "x", count: 5_000)
        let raw = context + "\n## My request for Codex:\nfind the flaky retry test"
        let document = TranscriptDocument(
            messages: [SessionMessage(seq: 0, role: .user, text: raw, timestamp: nil)],
            totalMessageCount: 1,
            truncated: false
        )
        let trimmed = SessionIndexingBounds.trimmed(
            document, policy: .standard, headTruncated: false, provider: .codex
        )
        XCTAssertTrue(
            trimmed.messages.first?.text.contains("find the flaky retry test") ?? false,
            "the user's actual request must survive the excerpt cap"
        )
        XCTAssertFalse(trimmed.messages.first?.text.hasPrefix("xxxx") ?? true)
    }
}
