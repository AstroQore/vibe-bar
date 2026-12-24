import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore

final class GrokHostSessionIntegrationTests: XCTestCase {
    private var home: URL!
    private let id = "aabbccdd-0000-4000-8000-000000000001"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("vibebar-host-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    func testUnifiedStoresListSearchReadAndSyncWithoutLegacyHistory() async throws {
        let cli = try card("unified-cli", store: "agent-host")
        let desktop = try card(id, store: "agent-host-daemon")
        let cliBody = try body("unified-cli", store: "agent-host", text: "quokka cli transcript")
        let desktopBody = try body(id, store: "agent-host-daemon", text: "quokka desktop transcript")
        let (index, _) = try makeIndex()
        let refresh = await index.refreshIndexFully()
        XCTAssertFalse(refresh.failed)
        let page = try await SessionVisibleRows.page(reader: SessionReviewIndex(databaseURL: home.appendingPathComponent("index.sqlite3")))
        XCTAssertEqual(Set(page.summaries.map(\.sourcePath)), Set([cli.path, desktop.path]))
        let found = try await SessionVisibleRows.search(index, query: "quokka")
        XCTAssertEqual(Set(found.hits.map(\.hit.summary.sourcePath)), Set([cli.path, desktop.path]))

        let registry = SessionProviderRegistry.standard(homeDirectory: home.path)
        for fixture in [(cli, cliBody, SessionProvider.grok, "quokka cli transcript"),
                        (desktop, desktopBody, SessionProvider.cursor, "quokka desktop transcript")] {
            let (locator, transcript, provider, message) = fixture
            let row = try XCTUnwrap(page.summaries.first { $0.provider == provider })
            XCTAssertEqual(registry.transcriptFileURL(for: row)?.path, transcript.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: locator.deletingLastPathComponent()
                .appendingPathComponent("chat_history.jsonl").path))
            let adapter = try XCTUnwrap(registry.adapter(for: provider))
            let viewer = try SessionIndexingBounds.readTranscript(adapter: adapter, fileURL: locator, headByteLimit: nil)
            XCTAssertEqual(viewer.document.messages.map(\.text), [message])
            XCTAssertEqual(viewer.fileByteSize, SessionParsing.fileSize(transcript))
            let metadata = SessionMarkdownExport.Metadata(
                harness: row.effectiveHarness.rawValue, title: "Synthetic export", projectDirectory: nil,
                startedAt: nil, endedAt: nil, models: [], sessionID: row.sessionID
            )
            let exported = try SessionMarkdownExport.render(
                messages: viewer.document.messages, metadata: metadata, options: .init(homeDirectory: home.path)
            )
            XCTAssertTrue(exported.contains(message))
            let agent = try SessionIndexingBounds.readTranscriptWindow(
                adapter: adapter, fileURL: locator, request: TranscriptWindowRequest()
            )
            XCTAssertEqual(agent.messages.map(\.text), [message])
            let synced = try await DeviceSyncTranscriptService.localBody(row, homeDirectory: home.path)
            XCTAssertEqual(synced?.messages.map(\.text), [message])
        }
    }

    func testHostRowsAreReadOnlyThroughBothDeletionEntrypoints() throws {
        let cli = try card("unified-cli", store: "agent-host")
        let desktop = try card(id, store: "agent-host-daemon")
        let registry = SessionProviderRegistry.standard(homeDirectory: home.path)
        let trasher = SessionTrasher(homeDirectory: home.path) { _ in XCTFail("Read-only session was moved") }
        let deleter = SessionDeleter(homeDirectory: home.path)
        for fixture in [(cli, SessionProvider.grok), (desktop, SessionProvider.cursor)] {
            let (locator, provider) = fixture
            let adapter = try XCTUnwrap(registry.adapter(for: provider))
            let row = try adapter.extractMetadata(fileURL: locator)
            XCTAssertFalse(registry.supportsDeletion(for: row))
            let trash = try XCTUnwrap(trasher.trash([row], registry: registry).first)
            XCTAssertEqual(trash.outcome.failureReason, .providerIsReadOnly(provider))
            let deleted = try XCTUnwrap(deleter.delete([row], registry: registry).first)
            XCTAssertEqual(deleted.failureReason, .providerIsReadOnly(provider))
            XCTAssertTrue(FileManager.default.fileExists(atPath: locator.path))
        }
        let legacy = SessionSummary(provider: .grok, sessionID: "legacy", sourcePath: home
            .appendingPathComponent(".grok/sessions/legacy/summary.json").path)
        XCTAssertTrue(registry.supportsDeletion(for: legacy))
    }

    func testBodyOnlyEditChangesRevisionAndSyncMeasuresTheBody() async throws {
        let locator = try card("unified-cli", store: "agent-host")
        let transcript = try body("unified-cli", store: "agent-host", text: "initial excerpt")
        let adapter = GrokSessionAdapter()
        let row = try adapter.extractMetadata(fileURL: locator)
        let registry = SessionProviderRegistry.standard(homeDirectory: home.path)
        let before = DeviceSyncTranscriptPreparation.Revision(row, generation: 1, registry: registry)
        _ = try body("unified-cli", store: "agent-host", text: "replacement excerpt")
        let after = DeviceSyncTranscriptPreparation.Revision(row, generation: 1, registry: registry)
        XCTAssertEqual(before.file, after.file)
        XCTAssertNotEqual(before, after)
        let synced = try await DeviceSyncTranscriptService.localBody(row, homeDirectory: home.path)
        XCTAssertEqual(synced?.messages.first?.text, "replacement excerpt")

        let file = try FileHandle(forWritingTo: transcript)
        try file.truncate(atOffset: UInt64(TranscriptWindowRequest.findScanByteLimit + 1))
        try file.close()
        let oversized = try await DeviceSyncTranscriptService.localBody(row, homeDirectory: home.path)
        XCTAssertNil(oversized)
        XCTAssertThrowsError(try SessionIndexingBounds.readTranscriptWindow(
            adapter: adapter, fileURL: locator, request: TranscriptWindowRequest(), byteCeiling: 512
        ))
    }

    func testVerifiedMigrationReplacesOldPathAndInvalidatesPreparedBody() async throws {
        let legacy = try write(line("legacy anchor"), to: ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl")
        let (index, database) = try makeIndex()
        _ = await index.refreshIndexFully()
        let initial = try await index.allSummaries()
        let old = try XCTUnwrap(initial.first)
        XCTAssertEqual(old.sourcePath, legacy.path)
        let listing = SessionReviewIndex(databaseURL: database)
        let registry = SessionProviderRegistry.standard(homeDirectory: home.path)
        let oldRevision = DeviceSyncTranscriptPreparation.Revision(old, generation: 1, registry: registry)
        let key = SyncTranscript.Key(provider: .cursor, id: id)
        let excerpt = try XCTUnwrap(DeviceSyncTranscriptPreparation.Excerpt(.string("fixture excerpt")))
        var cache = DeviceSyncTranscriptPreparation()
        cache.remember(excerpt, for: key, revision: oldRevision)

        let locator = try card(id, store: "agent-host-daemon", migrated: true)
        let export = ".grok/agent-host-daemon/projects/example/agent-transcripts/\(id)/\(id).jsonl"
        _ = try write(line("unrelated host text"), to: export)
        let unverified = await index.refreshIndexFully()
        XCTAssertEqual(unverified.pruned, 0)
        let before = try await index.allSummaries()
        XCTAssertEqual(Set(before.map(\.sourcePath)), Set([legacy.path, locator.path]))

        _ = try write(line("legacy anchor") + line("verified host text"), to: export)
        let result = await index.refreshIndexFully()
        XCTAssertEqual(result.pruned, 1)
        let final = try await index.allSummaries()
        XCTAssertEqual(final.map(\.sourcePath), [locator.path])
        let oldListed = try await listing.containsListedSession(sourcePath: old.sourcePath)
        XCTAssertFalse(oldListed)
        let replacement = try XCTUnwrap(final.first)
        let revision = DeviceSyncTranscriptPreparation.Revision(replacement, generation: 2, registry: registry)
        XCTAssertNil(cache.excerpt(for: key, revision: revision))
        cache.record(.init(revision: revision, active: 1, digest: nil), for: key)
        XCTAssertNil(cache.excerpt(for: key, revision: oldRevision))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testArchivedHostRowsAreHiddenBeforePagingAndInSearch() async throws {
        _ = try card("archived-cli", store: "agent-host", archived: true)
        _ = try card("visible-cli", store: "agent-host")
        _ = try body("archived-cli", store: "agent-host", text: "marmot fixture")
        _ = try body("visible-cli", store: "agent-host", text: "marmot fixture")
        let (index, database) = try makeIndex()
        _ = await index.refreshIndexFully()
        let indexed = try await index.allSummaries()
        XCTAssertEqual(indexed.first { $0.sessionID == "archived-cli" }?.isArchived, true)
        let page = try await SessionVisibleRows.page(reader: SessionReviewIndex(databaseURL: home.appendingPathComponent("index.sqlite3")), limit: 1)
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertEqual(page.summaries.map(\.sessionID), ["visible-cli"])
        let next = try await SessionVisibleRows.page(reader: SessionReviewIndex(databaseURL: home.appendingPathComponent("index.sqlite3")), offset: 1, limit: 1)
        XCTAssertTrue(next.summaries.isEmpty)
        let found = try await SessionVisibleRows.search(index, query: "marmot")
        XCTAssertEqual(found.hits.map(\.hit.summary.sessionID), ["visible-cli"])
        let counts = try await SessionReviewIndex(databaseURL: database).overview()
        XCTAssertEqual(counts.listedRowsByHarness[.grokBuild], 1)
    }

    func testTruncatedDiscoveryKeepsOmittedIndexedRowAndSearchExcerpt() async throws {
        let locator = try card("unified-cli", store: "agent-host")
        _ = try body("unified-cli", store: "agent-host", text: "platypus fixture")
        let missing = try card("removed-cli", store: "agent-host")
        _ = try body("removed-cli", store: "agent-host", text: "platypus removed")
        let (index, database) = try makeIndex()
        _ = await index.refreshIndexFully()
        try FileManager.default.removeItem(at: missing)

        XCTAssertTrue(SessionIndexReparse.markAllForReread(databaseURL: database))
        // Exercise the host's wrapper at a synthetic discovery cap without
        // creating thousands of sessions to reach the native cap.
        let adapter = TruncatedGrokDiscovery()
        let registry = SessionIndexingBounds.boundedRegistry(.init(adapters: [adapter]))
        let reopened = try SessionIndexStore(url: database)
        let limited = SessionIndexService(homeDirectory: home.path, store: reopened, registry: registry, bodyIndexing: { true })
        let refresh = await limited.refreshIndexFully()
        XCTAssertTrue(refresh.discoveryTruncated)
        XCTAssertEqual(refresh.pruned, 1)
        let hits = try await limited.search("platypus")
        XCTAssertEqual(hits.map(\.summary.sourcePath), [locator.path])
    }

    func testArchivedRowsAreFilteredAcrossMultiplePages() async throws {
        let database = home.appendingPathComponent("paged.sqlite")
        let store = try SessionIndexStore(url: database)
        for n in 0..<1_210 {
            let archived = n.isMultiple(of: 2)
            let id = "paged-\(n)"
            _ = try await store.upsertSession(.init(
                provider: .grok, sessionID: id, providerVariant: archived ? "grok-host:archived" : "grok-host:active",
                sourcePath: home.appendingPathComponent(".grok/agent-host/sessions/\(id)/meta.json").path
            ))
        }
        let reader = SessionReviewIndex(databaseURL: database)
        for offset in [0, 200, 400, 600, 605] {
            let page = try await SessionVisibleRows.page(reader: reader, offset: offset, limit: 200)
            XCTAssertEqual(page.totalCount, 605)
            let expected = (offset..<min(offset + 200, 605)).map { "paged-\(1209 - 2 * $0)" }
            XCTAssertEqual(page.summaries.map(\.sessionID), expected)
        }
    }

    func testOversizedHostLineMarksDecodedTranscriptPartial() throws {
        let locator = try card("large", store: "agent-host")
        let transcript = try body("large", store: "agent-host", text: "first message")
        let file = try FileHandle(forWritingTo: transcript)
        try file.seekToEnd()
        try file.write(contentsOf: Data(line(String(repeating: "x", count: (2 << 20) + 1)).utf8))
        try file.close()
        let read = try SessionIndexingBounds.readTranscript(
            adapter: GrokSessionAdapter(), fileURL: locator, headByteLimit: nil
        )
        XCTAssertFalse(read.isHeadTruncated)
        XCTAssertTrue(read.document.truncated)
        XCTAssertEqual(read.document.messages.map(\.text), ["first message"])
    }

    func testUnchangedMetadataOnlyHostRowsCanSkipSpeculativeBodyLookup() throws {
        let registry = SessionProviderRegistry.standard(homeDirectory: home.path)
        for (provider, store) in [(SessionProvider.grok, "agent-host"), (.cursor, "agent-host-daemon")] {
            let locator = try card(id, store: store)
            let adapter = try XCTUnwrap(registry.adapter(for: provider))
            let row = try adapter.extractMetadata(fileURL: locator)
            let revision = DeviceSyncTranscriptPreparation.Revision(row, generation: 1, registry: registry)
            XCTAssertNil(revision.transcriptPath)
            XCTAssertTrue(revision.matchesIndexedHostRow(row, allowingMissingBody: true))
            _ = try body(id, store: store, text: "new transcript")
            let updated = try adapter.extractMetadata(fileURL: locator)
            XCTAssertFalse(revision.matchesIndexedHostRow(updated, allowingMissingBody: true))
        }
    }

    func testSyncLookupPrefersHostWhenLegacyWasIndexedLastInTheSameSecond() async throws {
        let database = home.appendingPathComponent("sync-lookup.sqlite")
        let store = try SessionIndexStore(url: database)
        let active = Date(timeIntervalSince1970: 1_800_000_000)
        let host = SessionSummary(provider: .cursor, sessionID: id, providerVariant: "grok-host:active",
                                  lastActiveAt: active, sourcePath: home.appendingPathComponent(".grok/agent-host-daemon/sessions/\(id)/meta.json").path)
        let legacy = SessionSummary(provider: .cursor, sessionID: id,
                                    lastActiveAt: active, sourcePath: home.appendingPathComponent("legacy").path)
        _ = try await store.upsertSession(host)
        _ = try await store.upsertSession(legacy)
        let preferred = try await SessionReviewIndex(databaseURL: database).preferredSyncSummary(provider: .cursor, id: id)
        XCTAssertEqual(preferred?.sourcePath, host.sourcePath)
    }

    func testRebuildRemovesConfirmedMissingOrphanButKeepsPresentOrphan() async throws {
        let present = try write("fixture", to: "present.jsonl")
        let database = home.appendingPathComponent("rebuild.sqlite")
        let store = try SessionIndexStore(url: database)
        _ = try await store.upsertSession(.init(provider: .grok, sessionID: "missing",
                                               sourcePath: home.appendingPathComponent("missing.jsonl").path))
        _ = try await store.upsertSession(.init(provider: .grok, sessionID: "present", sourcePath: present.path))
        XCTAssertTrue(SessionIndexReparse.markAllForReread(databaseURL: database))
        let rows = try await store.allSummaries()
        XCTAssertEqual(rows.map(\.sessionID), ["present"])
    }

    func testListedPageUsesActivityIndexWithoutTemporarySort() throws {
        let database = home.appendingPathComponent("plan.sqlite")
        _ = try SessionIndexStore(url: database)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = SessionReviewIndex.listedPageSQL(
            predicate: SessionReviewIndex.visibilitySQL,
            sort: "COALESCE(last_active_at, created_at) DESC, id DESC"
        )
        func plan(_ query: String) throws -> [String] {
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, "EXPLAIN QUERY PLAN " + query, -1, &statement, nil), SQLITE_OK)
            let prepared = try XCTUnwrap(statement)
            defer { sqlite3_finalize(prepared) }
            var lines: [String] = []
            while sqlite3_step(prepared) == SQLITE_ROW {
                lines.append(String(cString: sqlite3_column_text(prepared, 3)))
            }
            return lines
        }
        let page = try plan(sql)
        XCTAssertTrue(page.contains { $0.contains("sessions_effective_active_idx") }, "\(page)")
        XCTAssertFalse(page.contains { $0.contains("TEMP B-TREE") }, "\(page)")
        let orphans = try plan(SessionIndexReparse.orphanCandidatesSQL)
        XCTAssertFalse(orphans.contains { $0.contains("CORRELATED") }, "\(orphans)")
    }

    func testLegacyVariantsDoNotHideListedRowsOrSkewCounts() async throws {
        let database = home.appendingPathComponent("visibility.sqlite")
        let store = try SessionIndexStore(url: database)
        for (provider, variant, name) in [(SessionProvider.cursor, "grok-host:archived", "legacy"),
                                           (.cursor, "auto-review:parent", "cursor-mode"),
                                           (.codex, "AUTO-REVIEW:parent", "upper"),
                                           (.codex, "auto-review:parent", "review")] {
            _ = try await store.upsertSession(.init(provider: provider, sessionID: name, providerVariant: variant,
                                                    sourcePath: home.appendingPathComponent(name).path))
        }
        let reader = SessionReviewIndex(databaseURL: database)
        let page = try await SessionVisibleRows.page(reader: reader)
        XCTAssertEqual(Set(page.summaries.map(\.sessionID)), ["legacy", "cursor-mode", "upper"])
        let overview = try await reader.overview()
        XCTAssertEqual(overview.listedRowsByHarness.values.reduce(0, +), page.totalCount)
    }

    func testHostSubtitleHidesMarkerAndGrokSourceActionFindsLegacyBody() throws {
        let host = try card("header", store: "agent-host")
        let adapter = GrokSessionAdapter()
        let row = try adapter.extractMetadata(fileURL: host)
        XCTAssertNil(SessionVisibleRows.displayVariant(row))
        let legacy = try write("{}", to: ".grok/sessions/legacy/summary.json")
        let body = try write("{}", to: ".grok/sessions/legacy/chat_history.jsonl")
        let summary = SessionSummary(provider: .grok, sessionID: "legacy", providerVariant: "legacy-mode",
                                     sourcePath: legacy.path)
        XCTAssertEqual(SessionVisibleRows.displayVariant(summary), "legacy-mode")
        let registry = SessionProviderRegistry.standard(homeDirectory: home.path)
        XCTAssertEqual(SessionVisibleRows.sourceFileURL(summary, registry: registry)?.path, body.path)
    }

    func testLiveArchivedCardCannotSendBodyWithStaleActiveSummary() async throws {
        let locator = try card("live", store: "agent-host")
        _ = try body("live", store: "agent-host", text: "private after archive")
        let summary = try GrokSessionAdapter().extractMetadata(fileURL: locator)
        _ = try card("live", store: "agent-host", archived: true)
        let body = try await DeviceSyncTranscriptService.localBody(summary, homeDirectory: home.path)
        XCTAssertNil(body)
    }

    func testAgentWindowDoesNotReportEOFWhenHostDiscoveryWasCapped() throws {
        let locator = try card("omitted", store: "agent-host")
        let window = try SessionIndexingBounds.readTranscriptWindow(
            adapter: TruncatedGrokDiscovery(), fileURL: locator, request: TranscriptWindowRequest()
        )
        XCTAssertNil(window.totalMessageCount)
        XCTAssertTrue(window.isTruncated)
    }

    private struct TruncatedGrokDiscovery: SessionProviderAdapter {
        let provider = SessionProvider.grok
        let adapter = GrokSessionAdapter()

        func roots(homeDirectory: String) -> [URL] { adapter.roots(homeDirectory: homeDirectory) }
        func discoverSessionFiles(homeDirectory: String) -> [URL] { [] }
        func discoverSessionFilesWithStatus(homeDirectory: String) -> SessionDiscoveryResult {
            SessionDiscoveryResult(files: [], truncated: true)
        }
        func transcriptFileURL(for url: URL) -> URL? { adapter.transcriptFileURL(for: url) }
        func extractMetadata(fileURL: URL) throws -> SessionSummary { try adapter.extractMetadata(fileURL: fileURL) }
        func parseTranscript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
            try adapter.parseTranscript(fileURL: fileURL, range: range)
        }
        func deletionPlan(for summary: SessionSummary, homeDirectory: String) throws -> SessionDeletionPlan {
            try adapter.deletionPlan(for: summary, homeDirectory: homeDirectory)
        }
    }

    private func makeIndex() throws -> (SessionIndexService, URL) {
        let database = home.appendingPathComponent("index.sqlite3")
        let store = try SessionIndexStore(url: database)
        let registry = SessionIndexingBounds.boundedRegistry(.standard(homeDirectory: home.path))
        return (SessionIndexService(homeDirectory: home.path, store: store, registry: registry, bodyIndexing: { true }),
                database)
    }

    private func card(_ id: String, store: String, archived: Bool = false, migrated: Bool = false) throws -> URL {
        let fields: [String: Any] = [
            "schemaVersion": 1, "sessionId": id,
            "origin": migrated ? "migrated-from-renderer-cas" : "host-native",
            "title": "Synthetic session", "isArchived": archived,
            "createdAtMs": 1_700_000_000_000, "updatedAtMs": 1_700_000_123_456,
            "workspacePaths": ["/Users/example/project"], "latestRootBlobIdHex": String(repeating: "ab", count: 32)
        ]
        let data = try JSONSerialization.data(withJSONObject: fields)
        return try write(String(decoding: data, as: UTF8.self), to: ".grok/\(store)/sessions/\(id)/meta.json")
    }

    private func body(_ id: String, store: String, text: String) throws -> URL {
        try write(line(text), to: ".grok/\(store)/projects/example/agent-transcripts/\(id)/\(id).jsonl")
    }

    private func line(_ text: String) -> String {
        #"{"role":"assistant","message":{"content":[{"type":"text","text":"\#(text)"}]}}"# + "\n"
    }

    private func write(_ text: String, to relativePath: String) throws -> URL {
        let url = home.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
