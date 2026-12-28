import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore

final class DeviceSyncQueryTests: XCTestCase {
    private let local = "00000000-0000-4000-8000-000000000010"
    private let peer = "00000000-0000-4000-8000-000000000011"

    func testLegacyDemoAttachmentSupportsQuotaWindows() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("LegacyDemo")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        try db.exec("DROP TABLE usage_writer_bounds")
        try await ledger.attachDemoDevices(at: url, local: local, peers: [peer])
        let end = Date()
        let usage = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: nil,
            from: end.addingTimeInterval(-3600), to: end, devices: .devices([peer]))
        XCTAssertEqual(usage.requests, 0)
        XCTAssertTrue(try db.all("SELECT device FROM usage_writer_bounds").isEmpty)
    }

    @MainActor
    func testPrivacyTransitionBlocksDeviceCostsBeforeMockFallback() async throws {
        var mockReads = 0
        let service = CostUsageService(homeDirectory: "/synthetic", mockProvider: {
            mockReads += 1
            return true
        }, initialSnapshots: [.codex: .empty(tool: .codex)])
        let devices = UsageDeviceSelection.devices([peer])
        let before = await service.deviceScopedSnapshot(for: .codex, devices: devices, localID: local)
        let history = await service.deviceScopedHistory(for: .codex, timeframe: .week, devices: devices, localID: local)
        XCTAssertNotNil(before)
        XCTAssertFalse(history.days.isEmpty)

        service.setPrivacyTransitionInFlight(true)
        XCTAssertEqual(service.privacyRecovery, .transitioning)
        mockReads = 0
        let paused = await service.deviceScopedSnapshot(for: .codex, devices: devices, localID: local)
        let hidden = await service.deviceScopedHistory(for: .codex, timeframe: .week, devices: devices, localID: local)
        XCTAssertNil(paused)
        XCTAssertTrue(hidden.days.isEmpty)
        XCTAssertEqual(mockReads, 0)
    }

    func testQuotaWindowMergesSameAccountAndDeduplicatesLaggingPeer() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("SyncedCapacity")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)

        let bucketStart = Date(timeIntervalSince1970: 1_767_225_600)
        let start = bucketStart.addingTimeInterval(1_800)
        let end = start.addingTimeInterval(9_000)
        let native = try XCTUnwrap(UsageNativeIdentity("response", "synthetic-response"))
        let shared = try XCTUnwrap(SyncUsage.id(harness: .codex, native: native))
        let event = UsageLedgerFixtures.event(date: start.addingTimeInterval(120),
                                               input: 30, output: 10, harness: .codex)
            .withNativeIdentity(native)
        let localOnlyEvent = UsageLedgerFixtures.event(date: start.addingTimeInterval(200),
                                                        input: 7, output: 0, harness: .codex)
        try await ledger.ingest(UsageLedgerFixtures.batch(events: [event, localOnlyEvent].map {
            UsageLedgerFixtures.priced($0)
        }))
        // Different source keys can legitimately leave two raw rows with
        // the same portable ID before the sync index is attached.
        try await ledger.ingest(UsageLedgerFixtures.batch(path: "/Users/example/.codex/sessions/copy.jsonl",
                                                          events: [UsageLedgerFixtures.priced(event)]))

        func insert(_ device: String, id: String, at time: Date, tokens: Int64, micros: Int64, winner: Int64 = 1) throws {
            try db.run(
                """
                INSERT INTO usage_remote_events (
                    device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,day,model,
                    fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
                ) VALUES (?,X'A1','fixture',0,1,0,?,'codex','codex',?,'2026-01-01','gpt-5',?,0,0,0,0,?,?)
                """,
                [.text(device), .text(id), .int(Int64(time.timeIntervalSince1970)), .int(tokens), .int(micros), .int(winner)]
            )
        }
        try insert(peer, id: shared, at: event.date, tokens: 400, micros: 100, winner: 0) // A winner can be the peer.
        try insert(local, id: shared, at: event.date, tokens: 35, micros: 100, winner: 0)
        try insert(peer, id: "only-on-peer", at: start.addingTimeInterval(300), tokens: 60, micros: 500_000, winner: 0)
        try insert(peer, id: "before-refill", at: bucketStart, tokens: 1_000, micros: 9_000_000, winner: 0)
        try insert(peer, id: "after-reading", at: end.addingTimeInterval(1), tokens: 1_000, micros: 9_000_000, winner: 0)
        // A legacy day overlaps the refill and cannot be split or deduplicated.
        try db.run(
            """
            INSERT INTO usage_legacy VALUES
            (?,X'A2','2026-01-01','codex','codex','gpt-5',1,9000,0,0,0,9000000,0,0,0)
            """, [.text(peer)]
        )

        try db.run("UPDATE usage_remote_events SET parser=2 WHERE device=?", [.text(peer)])
        try db.exec("INSERT INTO usage_dirty SELECT DISTINCT native_id FROM usage_remote_events WHERE native_id IS NOT NULL")
        try SyncStore.chooseWinners(db, unpublishedLocal: nil)
        let devices = UsageDeviceSelection.devices([peer])
        for published in [false, true] {
            try await ledger.attachSyncedUsage(.init(url: url, localDevice: local, devices: [peer], published: published))
            let total = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: nil,
                                                          from: start, to: end, devices: devices)
            XCTAssertEqual(total.requests, 3)
            XCTAssertEqual(total.syncedRequests, published ? 2 : 1)
            XCTAssertEqual(total.tokens, published ? 467 : 107)
            XCTAssertEqual(total.costMicros, published ? 750_100 : 1_000_000)
            XCTAssertEqual(total.nextEventAt, end.addingTimeInterval(1))
        }

        let publishedOnly = "published-without-raw-detail"
        let timestamp = start.addingTimeInterval(600)
        try insert(peer, id: publishedOnly, at: timestamp, tokens: 900, micros: 900, winner: 0)
        try insert(local, id: publishedOnly, at: timestamp, tokens: 80, micros: 80, winner: 0)
        try db.run("UPDATE usage_remote_events SET parser=3 WHERE native_id=? AND device=?",
                   [.text(publishedOnly), .text(local)])
        try db.run("INSERT OR IGNORE INTO usage_dirty VALUES (?)", [.text(publishedOnly)])
        try SyncStore.chooseWinners(db, unpublishedLocal: nil)
        let withPublishedOnly = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex],
            modelSubstrings: nil, from: start, to: end, devices: devices)
        XCTAssertEqual(withPublishedOnly.requests, 4)
        XCTAssertEqual(withPublishedOnly.tokens, 547)

        let localOnly = UsageDeviceSelection.local
        let total = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: nil,
                                                      from: start, to: end, devices: localOnly)
        XCTAssertEqual(total.requests, 2)
        XCTAssertEqual(total.syncedRequests, 0)
        XCTAssertEqual(total.tokens, 47)
        XCTAssertEqual(total.costMicros, 500_000)
    }

    func testQuotaWindowUsesBestSelectedCopyWhenGlobalWinnerIsExcluded() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("SelectedCapacityWinner")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)

        let otherPeer = "00000000-0000-4000-8000-000000000012"
        let outside = "00000000-0000-4000-8000-000000000013"
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        let second = Int64(start.timeIntervalSince1970)
        let end = start.addingTimeInterval(600)
        let reading = AccountQuota(accountId: "synthetic", tool: .codex, buckets: [], queriedAt: end)
        let receipt = SyncQuotaReceipt(receivedAt: second, accounts: ["codex": "portable"])
        let sources = QuotaCapacitySources(reading: .init(reading), provider: "codex", tag: "portable",
            fullDevices: [peer, otherPeer], receipts: [peer: [receipt], otherPeer: [receipt]],
            writerDevices: [], writersMatchCurrentAccounts: false)

        func insert(_ owner: String, _ identity: String, rank: Int64 = 1, parser: Int64, offset: Int64,
                    tokens: Int64, via: String? = nil) throws {
            try db.run("""
                INSERT INTO usage_remote_events (
                    device,record_key,wire_id,rank,parser,position,native_id,via,tool,harness,ts,day,model,
                    fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
                ) VALUES (?,X'A1','fixture',?,?,0,?,?,'codex','codex',?,'2026-01-01','gpt-5',?,0,0,0,0,?,0)
                """, [.text(owner), .int(rank), .int(parser), .text(identity), via.map(SyncDatabase.Value.text) ?? .null,
                       .int(second + offset), .int(tokens), .int(tokens * 10)])
        }

        try insert(outside, "shared", rank: 0, parser: 1, offset: 100, tokens: 500)
        try insert(peer, "shared", parser: 1, offset: 100, tokens: 40)
        try insert(otherPeer, "shared", parser: 2, offset: 100, tokens: 60)
        try insert(otherPeer, "shared", rank: 0, parser: 3, offset: 100, tokens: 900, via: "replaced")
        try db.run("INSERT INTO usage_replacements(via, ts) VALUES ('replaced', ?)", [.int(second)])
        try insert(otherPeer, "selected-winner", parser: 2, offset: 120, tokens: 30)
        try insert(peer, "selected-winner", parser: 1, offset: 120, tokens: 20)
        try insert(outside, "outside-only", parser: 1, offset: 130, tokens: 800)
        try insert(outside, "next-shared", rank: 0, parser: 1, offset: 610, tokens: 500)
        try insert(peer, "next-shared", parser: 1, offset: 610, tokens: 70)
        try db.exec("INSERT INTO usage_dirty SELECT DISTINCT native_id FROM usage_remote_events")
        try SyncStore.chooseWinners(db, unpublishedLocal: nil)

        for revoke in [false, true] {
            try await ledger.attachSyncedUsage(.init(url: url, localDevice: local,
                devices: [peer, otherPeer, outside], published: true,
                excludedDevices: revoke ? [] : [outside], revokedDevices: revoke ? [outside] : []))
            let usage = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex],
                modelSubstrings: nil, from: start, to: end, capacitySources: sources, windowStart: start)
            XCTAssertEqual(usage.requests, 2)
            XCTAssertEqual(usage.syncedRequests, 2)
            XCTAssertEqual(usage.tokens, 90)
            XCTAssertEqual(usage.costMicros, 900)
            XCTAssertEqual(usage.contributingDevices, [otherPeer])
            XCTAssertEqual(usage.nextEventAt, end.addingTimeInterval(10))
        }

        let storedWinners = try db.all(
            "SELECT device FROM usage_remote_events WHERE native_id = 'shared' AND winner = 1"
        )
        XCTAssertEqual(storedWinners.compactMap { $0.first?.text }, [outside])
    }

    func testSyncedQuotaEstimateRequiresCoverageFromEachContributingPeer() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("SyncedCapacityCoverage")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let secondPeer = "00000000-0000-4000-8000-000000000012"
        let windowStart = Date(timeIntervalSince1970: 1_767_225_600)
        let start = windowStart.addingTimeInterval(600)
        let end = start.addingTimeInterval(1_200)
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 20,
                                 resetAt: windowStart.addingTimeInterval(604_800), rawWindowSeconds: 604_800)
        let reading = AccountQuota(accountId: "synthetic", tool: .codex, buckets: [bucket], queriedAt: end)
        let receipt = SyncQuotaReceipt(receivedAt: Int64(windowStart.timeIntervalSince1970),
                                       accounts: ["codex": "portable"])
        let sources = QuotaCapacitySources(reading: .init(reading), provider: "codex", tag: "portable",
            fullDevices: [peer, secondPeer], receipts: [peer: [receipt], secondPeer: [receipt]],
            writerDevices: [], writersMatchCurrentAccounts: false)
        try await ledger.attachSyncedUsage(.init(url: url, localDevice: local,
                                                devices: [peer, secondPeer], published: true))

        func insert(_ owner: String, id: String, offset: TimeInterval, tokens: Int64,
                    model: String = "gpt-5", winner: Int64 = 1) throws {
            try db.run("""
                INSERT INTO usage_remote_events (
                    device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,day,model,
                    fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
                ) VALUES (?,X'A1','fixture',0,1,0,?,'codex','codex',?,'2026-01-01',?,?,0,0,0,0,50,?)
                """, [.text(owner), .text(id), .int(Int64(start.addingTimeInterval(offset).timeIntervalSince1970)),
                       .text(model), .int(tokens), .int(winner)])
        }
        func estimate(synced: Bool = true) async throws -> QuotaCapacityEstimate {
            let usage = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex],
                modelSubstrings: ["gpt"], from: start, to: end,
                capacitySources: synced ? sources : nil, windowStart: windowStart)
            return QuotaCapacityEstimator.estimate(tool: .codex, bucket: bucket, usage: usage,
                privacyMode: false, countingStart: .from(start))
        }

        try insert(peer, id: "before-counting-start", offset: -60, tokens: 1_000)
        try insert(peer, id: "counted", offset: 300, tokens: 60)
        let beforeScan = try await estimate()
        XCTAssertEqual(beforeScan.unreliableReason, .ledgerCoverage)

        await ledger.scanPassFinished(tool: .codex, complete: true)
        let peerOnly = try await estimate()
        XCTAssertEqual(peerOnly.tokens, 300)
        XCTAssertTrue(peerOnly.includesSyncedUsage)

        let late = UsageLedgerFixtures.event(date: start.addingTimeInterval(400), model: "gpt-5",
                                             input: 40, output: 0, harness: .codex)
        try await ledger.ingest(UsageLedgerFixtures.batch(events: [UsageLedgerFixtures.priced(late)]))
        let combined = try await estimate()
        XCTAssertEqual(combined.tokens, 500)
        let localOnly = try await estimate(synced: false)
        XCTAssertEqual(localOnly.unreliableReason, .ledgerCoverage)

        try insert(secondPeer, id: "late-peer", offset: 500, tokens: 20)
        try insert(secondPeer, id: "wrong-model", offset: 0, tokens: 2, model: "other")
        try insert(secondPeer, id: "counted", offset: 0, tokens: 2, winner: 0)
        let uncoveredPeer = try await estimate()
        XCTAssertEqual(uncoveredPeer.unreliableReason, .ledgerCoverage)

        try insert(secondPeer, id: "covered-peer", offset: 30, tokens: 20)
        let coveredPeers = try await estimate()
        XCTAssertEqual(coveredPeers.tokens, 700)
    }

    func testQuotaWindowFallsBackWhenAnyProviderContributorIsUnattributed() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("QuotaAttribution")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let unknown = "00000000-0000-4000-8000-000000000012"
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        let timestamp = Int64(start.timeIntervalSince1970) + 120
        let event = UsageLedgerFixtures.event(date: start.addingTimeInterval(120), model: "gpt-5",
                                               input: 40, output: 0, harness: .codex)
        try await ledger.ingest(UsageLedgerFixtures.batch(events: [UsageLedgerFixtures.priced(event)]))

        try await ledger.attachSyncedUsage(.init(url: url, localDevice: local, devices: [peer, unknown], published: true))
        let reading = AccountQuota(accountId: "synthetic", tool: .codex, buckets: [], queriedAt: start)
        let sources = QuotaCapacitySources(reading: .init(reading), provider: "codex", tag: "portable",
            fullDevices: [], receipts: [:], writerDevices: [peer], writersMatchCurrentAccounts: true)
        func insert(_ owner: String, _ model: String) throws {
            try db.run("""
                INSERT INTO usage_remote_events (
                    device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,day,model,
                    fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
                ) VALUES (?,X'A1','fixture',0,1,0,?,'codex','codex',?,'2026-01-01',?,60,0,0,0,0,50,1)
                """, [.text(owner), .text(owner), .int(timestamp), .text(model)])
        }
        try insert(peer, "gpt-5")
        let end = start.addingTimeInterval(300)
        let synced = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: ["gpt"],
            from: start, to: end, capacitySources: sources, windowStart: start)
        XCTAssertEqual(synced.tokens, 100)
        XCTAssertEqual(synced.syncedRequests, 1)
        XCTAssertTrue(synced.includesUnverifiedWriterUsage)

        try insert(unknown, "different-model")
        let fallback = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: ["gpt"],
            from: start, to: end, capacitySources: sources, windowStart: start)
        XCTAssertEqual(fallback.tokens, 40)
        XCTAssertEqual(fallback.syncedRequests, 0)
        XCTAssertFalse(fallback.includesUnverifiedWriterUsage)

        // The roster can revoke a device without discarding its usage history.
        // Capacity attribution still has to admit the matching active writer.
        try db.run("UPDATE usage_remote_events SET model=? WHERE device=?", [.text("gpt-5"), .text(unknown)])
        try await ledger.attachSyncedUsage(.init(url: url, localDevice: local, devices: [peer, unknown],
                                                published: true, revokedDevices: [unknown]))
        let reports = await ledger.usageDeviceIDs()
        XCTAssertTrue(reports.contains(unknown))
        let afterRevocation = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: ["gpt"],
            from: start, to: end, capacitySources: sources, windowStart: start)
        XCTAssertEqual(afterRevocation.tokens, 100)
        XCTAssertEqual(afterRevocation.contributingDevices, [peer])
        XCTAssertTrue(afterRevocation.includesUnverifiedWriterUsage)
    }

    func testQuotaUsageMetadataOnlyBackfillInvalidatesRevision() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("CapacityIdentity")
        defer { try? FileManager.default.removeItem(at: root) }
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let input = UsageLedgerFixtures.event(date: time, input: 40, output: 0, harness: .codex)
        let source = root.appendingPathComponent("synthetic.jsonl").path
        func batch(_ event: CostUsageScanCache.ParsedEvent, version: Int) -> UsageEventFileBatch {
            .init(tool: .codex, filePath: source, mtime: time, size: 1,
                  events: [UsageLedgerFixtures.priced(event)], usageParserVersion: version)
        }
        try await ledger.ingest(batch(input, version: 1))
        let before = await ledger.quotaCapacityRevision()
        let id = try XCTUnwrap(UsageNativeIdentity("response", "synthetic-identity"))
        try await ledger.ingest(batch(input.withNativeIdentity(id), version: 2))
        let after = await ledger.quotaCapacityRevision()
        XCTAssertGreaterThan(after, before)
        let usage = try await ledger.quotaWindowUsage(tool: .codex, harnesses: [.codex], modelSubstrings: nil,
                                                     from: time, to: time.addingTimeInterval(60))
        XCTAssertEqual(usage.tokens, 40)
    }

    func testQuotaWindowReadinessRequiresSuccessfulScanAndResetsAfterErase() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("CapacityScan")
        defer { try? FileManager.default.removeItem(at: root) }
        let beforeScan = try await ledger.quotaCapacityReady(for: .codex)
        XCTAssertFalse(beforeScan)
        await ledger.scanPassFinished(tool: .codex, complete: false)
        let afterPartialScan = try await ledger.quotaCapacityReady(for: .codex)
        XCTAssertFalse(afterPartialScan)
        await ledger.scanPassFinished(tool: .codex, complete: true)
        let afterCompleteScan = try await ledger.quotaCapacityReady(for: .codex)
        XCTAssertTrue(afterCompleteScan)
        await ledger.scanPassFinished(tool: .codex, complete: false)
        let afterLaterPartial = try await ledger.quotaCapacityReady(for: .codex)
        XCTAssertTrue(afterLaterPartial)
        try await ledger.eraseAll()
        let afterErase = try await ledger.quotaCapacityReady(for: .codex)
        XCTAssertFalse(afterErase)
    }

    func testDisabledLedgerMatchesBaselineAndMeasuresHundredThousandRemoteRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"))
        let remoteURL = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: remoteURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.exec(SyncStore.usageIndexSchema)
        let now = Date(timeIntervalSince1970: 1_796_787_600)
        let start = now.addingTimeInterval(-7 * 86_400)
        let filter = UsageQueryFilter(range: DateInterval(start: start, end: now))
        let ts = Int64(start.timeIntervalSince1970)
        let events = (0..<10_000).map { n in
            PricedUsageEvent(event: .init(date: start.addingTimeInterval(Double(n) * 43), model: "gpt-5",
                                         input: 15, output: 3, cache: 10, harness: .codex,
                                         projectPath: "/example/local"), costMicros: 12)
        }
        try await ledger.ingest(UsageEventFileBatch(tool: .codex, filePath: root.appendingPathComponent("synthetic.jsonl").path,
                                                   mtime: now, size: 1, events: events))
        let baseline = try await facts(ledger, filter: filter)
        let baselineTiming = try await benchmark(ledger, filter: filter)
        try db.exec("""
            WITH RECURSIVE positions(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM positions WHERE i<99999)
            INSERT INTO usage_remote_events (
                device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,day,model,project,
                fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
            )
            SELECT '\(peer)',X'AA','test',0,1,i,printf('identity-%06d',i),'codex','codex',\(ts)+i*6,
                   strftime('%Y-%m-%d',\(ts)+i*6,'unixepoch','localtime'),'gpt-5','/example/remote',
                   2,1,3,0,0,12,1 FROM positions
            """)
        try SyncStore.rebuildUsageSlots(db, all: true)
        try await ledger.attachSyncedUsage(.init(url: remoteURL, localDevice: local, devices: [peer]), indexChanged: true)
        let combined = try await ledger.summary(filter)
        XCTAssertEqual(combined.requests, baseline.summary.requests + 100_000)
        var remote = filter
        remote.devices = .devices([peer])
        let remoteOnly = try await ledger.summary(remote)
        XCTAssertEqual(remoteOnly.realTotalTokens, 600_000)
        XCTAssertEqual(remoteOnly.costMicros, 1_200_000)
        let dashboard = try await ledger.dashboardFacts(remote)
        XCTAssertEqual(dashboard.slots.reduce(0) { $0 + $1.requests }, remoteOnly.requests)
        XCTAssertEqual(dashboard.slots.reduce(0) { $0 + $1.tokens.total }, remoteOnly.realTotalTokens)
        var partial = remote
        partial.range = DateInterval(start: start.addingTimeInterval(33), end: now.addingTimeInterval(-4_081))
        let partialSummary = try await ledger.summary(partial)
        let partialDashboard = try await ledger.dashboardFacts(partial)
        XCTAssertEqual(partialDashboard.slots.reduce(0) { $0 + $1.requests }, partialSummary.requests)

        let page1 = try await ledger.requestPage(filter, pageSize: 100)
        let page2 = try await ledger.requestPage(filter, after: page1.nextCursor, pageSize: 100, includeTotal: false)
        XCTAssertTrue(Set(page1.rows.map(\.id)).isDisjoint(with: page2.rows.map(\.id)))
        XCTAssertTrue(page1.rows.allSatisfy { $0.deviceID == peer || $0.deviceID == local })
        let timing = try await benchmark(ledger, filter: filter)
        for name in baselineTiming.keys.sorted() {
            print(String(format: "Device sync query %@: %.2f ms local; %.2f ms with 100k remote rows",
                         name, baselineTiming[name] ?? 0, timing[name] ?? 0))
        }

        try await ledger.attachSyncedUsage(nil)
        let disabled = try await facts(ledger, filter: filter)
        XCTAssertEqual(disabled, baseline)
        let disabledRemote = try await ledger.summary(remote)
        XCTAssertEqual(disabledRemote, .empty)
    }

    /// While this Mac publishes, the request log reads its own rows from the
    /// synchronized index, which carries no timing. They still show the
    /// duration and first token this Mac measured; a peer's rows show none.
    func testOwnPublishedRowsKeepTheirLocalTiming() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remoteURL = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: remoteURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        let completed = start.addingTimeInterval(3_600)
        let ledger = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"),
                                          timeZone: TimeZone(secondsFromGMT: 0)!)
        let event = PricedUsageEvent(event: .init(date: completed, model: "model-a", input: 15, output: 400, cache: 5,
                                                  harness: .codex, requestStartedAt: completed.addingTimeInterval(-10),
                                                  firstBlockAt: completed.addingTimeInterval(-8), completedAt: completed),
                                     costMicros: 60)
        try await ledger.ingest(UsageEventFileBatch(tool: .codex, filePath: root.appendingPathComponent("synthetic.jsonl").path,
                                                   mtime: completed, size: 1, events: [event]))
        let alone = try await ledger.requestPage(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)),
                                                 after: nil, pageSize: 10, includeTotal: false)
        let measured = try XCTUnwrap(alone.rows.first)
        XCTAssertEqual(measured.durationMs, 10_000)
        XCTAssertEqual(measured.firstTokenMs, 2_000)

        try db.run("""
            INSERT INTO usage_remote_events (
                device,record_key,wire_id,rank,parser,position,tool,harness,ts,day,model,
                fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
            ) VALUES
              (?,X'A1','own',0,1,0,'codex','codex',?,'2026-01-01','model-a',?,?,?,?,0,60,1),
              (?,X'A2','peer',0,1,0,'codex','codex',?,'2026-01-01','model-a',?,?,?,?,0,60,1)
            """, [.text(local), .int(Int64(completed.timeIntervalSince1970)), .int(measured.freshInput), .int(measured.output),
                  .int(measured.cacheRead), .int(measured.cacheCreation),
                  .text(peer), .int(Int64(completed.timeIntervalSince1970)), .int(measured.freshInput), .int(measured.output),
                  .int(measured.cacheRead), .int(measured.cacheCreation)])
        try await ledger.attachSyncedUsage(.init(url: remoteURL, localDevice: local, devices: [peer], published: true))
        let page = try await ledger.requestPage(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)),
                                                after: nil, pageSize: 10, includeTotal: false)
        XCTAssertEqual(page.rows.count, 2)
        let own = try XCTUnwrap(page.rows.first { $0.deviceID == local })
        XCTAssertEqual(own.durationMs, 10_000)
        XCTAssertEqual(own.firstTokenMs, 2_000)
        XCTAssertNotNil(own.outputTokensPerSecond)
        let other = try XCTUnwrap(page.rows.first { $0.deviceID == peer })
        XCTAssertNil(other.durationMs)
        XCTAssertNil(other.firstTokenMs)

        // The speed figures take this Mac's samples too, once.
        let facts = try await ledger.dashboardFacts(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)))
        XCTAssertEqual(facts.speedSamples.count, 1)

        // A second local request that the same published row could be: the
        // row cannot be told apart from its twin and shows no timing.
        let twin = PricedUsageEvent(event: .init(date: completed, model: "model-a", input: 15, output: 400, cache: 5,
                                                 harness: .codex, projectPath: "/example/twin",
                                                 requestStartedAt: completed.addingTimeInterval(-30),
                                                 firstBlockAt: completed.addingTimeInterval(-20), completedAt: completed),
                                    costMicros: 60)
        try await ledger.ingest(UsageEventFileBatch(tool: .codex, filePath: root.appendingPathComponent("twin.jsonl").path,
                                                   mtime: completed, size: 1, events: [twin]))
        let ambiguous = try await ledger.requestPage(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)),
                                                     after: nil, pageSize: 10, includeTotal: false)
        XCTAssertNil(try XCTUnwrap(ambiguous.rows.first { $0.deviceID == local }).durationMs)
    }

    func testToolSnapshotSubtractsTokenSplitAndArchiveBasisAcrossHarnesses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let remoteURL = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: remoteURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let day = "2026-01-01"
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        try db.run("""
            INSERT INTO usage_legacy VALUES (?,X'A0',?,'codex','codex','unknown',0,100,0,0,0,250,0,0,1)
            """, [.text(peer), .text(day)])
        try db.run("""
            INSERT INTO usage_remote_events (
                device,record_key,wire_id,rank,parser,position,tool,harness,ts,day,model,
                fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner,source_day,basis_cost
            ) VALUES
              (?,X'A1','first',0,1,0,'codex','codex',1767229200,?,'model-a',10,20,5,10,0,60,1,?,40),
              (?,X'A2','other',0,1,0,'codex','chatgptWork',1767232800,?,'model-b',8,9,4,4,0,100,1,?,80)
            """, [.text(peer), .text(day), .text(day), .text(peer), .text(day), .text(day)])

        let ledger = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"),
                                          timeZone: TimeZone(secondsFromGMT: 0)!)
        var attachment = SyncUsageAttachment(url: remoteURL, localDevice: local, devices: [peer], published: true)
        try await ledger.attachSyncedUsage(attachment)
        let filter = UsageQueryFilter(range: DateInterval(start: start, duration: 86_400))
        let combined = try await ledger.summary(filter)
        XCTAssertEqual(combined.requests, 2)
        XCTAssertEqual(combined.realTotalTokens, 100)
        XCTAssertEqual(combined.costMicros, 290)

        attachment.excludedLegacyDevices.insert(peer)
        try await ledger.attachSyncedUsage(attachment)
        let detail = try await ledger.summary(filter)
        XCTAssertEqual(detail.realTotalTokens, 70)
        XCTAssertEqual(detail.costMicros, 160)
    }

    func testCursorCostDaysDeduplicateEachAccountAndHandleUnknownHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let day = "2026-01-01"
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let third = "00000000-0000-4000-8000-000000000012"
        for id in [local, peer, third] {
            try db.run("INSERT INTO usage_cost_coverage VALUES (?,X'AA')", [.text(id)])
        }
        func record(_ device: String, _ account: String, tokens: Int, price: Double) throws {
            var builder = RemoteCostSnapshotBuilder(tool: .cursor, now: date, calendar: calendar)
            builder.add(occurredAt: date, model: nil, tokens: tokens, costUSD: price, requestCount: 0, dailyOnly: true)
            var snapshot = builder.snapshot(sourceCount: 1)
            if !account.isEmpty { snapshot.cursorAccountDays = [account: snapshot.dailyHistory] }
            let source = DeviceSyncLocalCost(revision: 1, snapshots: [.cursor: snapshot])
            let wire = try XCTUnwrap(SyncCostAuthority.records(source, calendar: calendar, now: date).first?.payload)
            XCTAssertEqual(wire["day"]?.text, day)
            try SyncCostAuthority.index(wire, binding: [.text(device), .bytes(Data(account.utf8))], db: db)
        }
        try record(local, "acct-a", tokens: 500, price: 6)
        try record(peer, "acct-a", tokens: 550, price: 5)
        try record(peer, "acct-b", tokens: 250, price: 3)
        try record(third, "", tokens: 600, price: 8)

        let scope = SyncUsageAttachment(url: url, localDevice: local, devices: [peer, third],
                                        published: true, authoritative: true)
        let knownWins = try SyncCostAuthority.contribution(db, scope: scope, calendar: calendar, now: date)
        XCTAssertEqual(knownWins.publishedTotal?[.cursor]?.allTimeCostUSD, 9)
        XCTAssertEqual(knownWins.publishedTotal?[.cursor]?.allTimeTokens, 750)
        XCTAssertEqual(knownWins.snapshots[peer]?[.cursor]?.allTimeCostUSD, 8)

        try db.run("UPDATE usage_cost_days SET micros=10000000 WHERE device=?", [.text(third)])
        let fallbackWins = try SyncCostAuthority.contribution(db, scope: scope, calendar: calendar, now: date)
        XCTAssertEqual(fallbackWins.publishedTotal?[.cursor]?.allTimeCostUSD, 10)
        XCTAssertEqual(fallbackWins.publishedTotal?[.cursor]?.allTimeTokens, 600)
    }

    private struct Facts: Equatable {
        let summary: UsageSummaryMetrics
        let trend: UsageTrendSeries
        let harnesses: [UsageHarnessStat]
        let models: [UsageModelStat]
        let projects: [UsageProjectStat]
        let requests: UsageRequestPage
        let heatmap: [UsageLedgerDashboardFacts.SlotRow]
    }

    private func facts(_ ledger: UsageEventLedger, filter: UsageQueryFilter) async throws -> Facts {
        try await Facts(summary: ledger.summary(filter), trend: ledger.trend(filter, bucket: .day),
                        harnesses: ledger.harnessStats(filter), models: ledger.modelStats(filter),
                        projects: ledger.projectStats(filter), requests: ledger.requestPage(filter, pageSize: 100),
                        heatmap: ledger.dashboardFacts(filter).slots.sorted { $0.start < $1.start })
    }

    private func benchmark(_ ledger: UsageEventLedger, filter: UsageQueryFilter) async throws -> [String: Double] {
        var values: [String: [Double]] = [:]
        for _ in 0..<3 {
            values["summary", default: []].append(try await time { _ = try await ledger.summary(filter) })
            values["trend", default: []].append(try await time { _ = try await ledger.trend(filter, bucket: .day) })
            values["harnesses", default: []].append(try await time { _ = try await ledger.harnessStats(filter) })
            values["models", default: []].append(try await time { _ = try await ledger.modelStats(filter) })
            values["projects", default: []].append(try await time { _ = try await ledger.projectStats(filter) })
            values["requests + count", default: []].append(try await time { _ = try await ledger.requestPage(filter, pageSize: 100) })
            values["dashboard / heatmap", default: []].append(try await time { _ = try await ledger.dashboardFacts(filter) })
        }
        return values.mapValues { $0.sorted()[1] }
    }

    private func time(_ body: () async throws -> Void) async throws -> Double {
        let clock = ContinuousClock()
        let began = clock.now
        try await body()
        let elapsed = began.duration(to: clock.now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }
}

extension DeviceSyncQueryTests {
    func testAdoptionSharesAuthorityDaysWithoutAddingIndependentDevices() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Adopted")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let day = "2026-01-01"
        let rows = [
            UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: day, micros: 60, tokens: 10, ledgerTokens: 8,
                            models: [.init(name: "test", tokens: 3, micros: 20)]),
            UsageSummaryDay(scope: "device", subject: peer, tool: .codex, day: day, micros: 40, tokens: 9, ledgerTokens: nil),
            UsageSummaryDay(scope: "device", subject: local, tool: .codex, day: day, micros: 50, tokens: 8, ledgerTokens: 8)
        ]
        let adopted = AdoptedUsage(digest: "fixture", days: rows, states: [])
        let scope = SyncUsageAttachment(url: url, localDevice: local, devices: [peer], adopted: adopted,
                                        published: true, authoritative: true)
        try await ledger.attachSyncedUsage(scope)
        let now = Date(timeIntervalSince1970: 1_767_312_000)
        let range = DateInterval(start: now.addingTimeInterval(-172800), end: now.addingTimeInterval(86400))
        let all = try await ledger.summary(.init(range: range, devices: .all))
        XCTAssertEqual(all.realTotalTokens, 8)
        XCTAssertEqual(all.costMicros, 60)
        let selected = try await ledger.summary(.init(range: range, devices: .devices([peer])))
        XCTAssertEqual(selected.realTotalTokens, 9)
        let model = try await ledger.summary(.init(range: range, models: ["test"], devices: .all))
        XCTAssertEqual(model.costMicros, 20)
        let standalone = try await ledger.summary(.init(range: range, devices: .local))
        XCTAssertEqual(standalone.realTotalTokens, 0)
        let cost = adopted.contribution(now: now, calendar: .current)
        XCTAssertEqual(cost.publishedTotal?[.codex]?.allTimeTokens, 10)
        XCTAssertEqual(cost.snapshots[peer]?[.codex]?.allTimeTokens, 9)
        XCTAssertEqual(cost.publishedTokenDays?[.codex]?.values.first, 8)
        try await ledger.attachSyncedUsage(nil)
        let detached = try await ledger.summary(.init(range: range, devices: .all))
        XCTAssertEqual(detached.realTotalTokens, 0)
    }

    func testWithdrawalSuppressesGroupAndLinkedCardUntilRepublication() throws {
        let state = UsageSummaryState(subject: "s-linux", link: "bound", writers: [peer], requestDetail: "partial")
        let rows = [nil, "s-linux", peer, local].map { id in
            UsageSummaryDay(scope: id == nil ? "group" : "device", subject: id, tool: .codex,
                            day: "2026-01-01", micros: 5, tokens: 6)
        }
        let before = AdoptedUsage(digest: "test", days: rows, states: [state])
        XCTAssertEqual(before.devices["s-linux"]?.count, 2)
        XCTAssertNil(before.devices[peer])
        XCTAssertEqual(try before.rows(.devices([peer]), local: local), before.devices["s-linux"])
        XCTAssertEqual(try before.rows(.devices([peer, "s-linux"]), local: local), before.devices["s-linux"])
        var withdrawn = state
        withdrawn.history = "withdrawn"
        let offline = AdoptedUsage(digest: "old", days: rows, states: [withdrawn])
        XCTAssertTrue(offline.group.isEmpty)
        XCTAssertNil(offline.devices["s-linux"])
        let after = AdoptedUsage(digest: "test", days: rows, states: [state], hidden: ["s-linux"])
        XCTAssertTrue(after.group.isEmpty)
        XCTAssertEqual(after.waitingForRepublication, ["s-linux", peer])
        XCTAssertThrowsError(try after.rows(.all, local: local))
        XCTAssertThrowsError(try after.rows(.devices([peer]), local: local))
        XCTAssertEqual(try after.rows(.devices([local]), local: local).count, 1)
        XCTAssertEqual(Set(after.devices.keys), [local])
        XCTAssertNotNil(after.contribution(now: Date(), calendar: .current).publishedTotal)
    }
}

extension DeviceSyncQueryTests {
    func testSummaryBoundsHoldWriterBeforeStartAndLegacyFromH() throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("SummaryBounds")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = ledger
        let db = try SyncDatabase(url: root.appendingPathComponent("sync.sqlite3"),
                                  flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        try db.exec("""
            INSERT INTO usage_writer_bounds VALUES ('writer',100);
            INSERT INTO usage_replacements VALUES ('via',100);
            INSERT INTO usage_remote_events (
                device,record_key,wire_id,rank,parser,position,native_id,via,tool,harness,ts,day,model,
                fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
            ) SELECT device,X'01','fixture',1,1,ts,'same-'||ts,via,'codex','codex',ts,'2026-01-01','m',1,0,0,0,0,1,0
              FROM (SELECT 'writer' device,NULL via UNION ALL SELECT 'importer','via')
              CROSS JOIN (SELECT 99 ts UNION ALL SELECT 100);
            INSERT INTO usage_dirty SELECT DISTINCT native_id FROM usage_remote_events;
            """)
        try SyncStore.chooseWinners(db, unpublishedLocal: nil)
        let chosen = try db.all("SELECT device FROM usage_remote_events WHERE winner=1 ORDER BY ts").compactMap { $0[0].text }
        XCTAssertEqual(chosen, ["importer", "writer"])
    }

    func testComparisonReportsChangedDayAndFingerprint() throws {
        let input = UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: UPF.covered(events: [])])
        var result = try UsageProjection.run(input).get()
        let day = try XCTUnwrap(result.days.first)
        let range = day.day...day.day
        let matching = try UsageComparison.compare(input, published: result, window: range)
        XCTAssertTrue(matching.differentDays.isEmpty)
        result.days[0].micros += 1
        result.fingerprints[day.id] = .init(writers: ["changed"])
        let mismatch = try UsageComparison.compare(input, published: result, window: range)
        XCTAssertEqual(mismatch.differentDays, [day.id])
        XCTAssertTrue(mismatch.differentFingerprints.contains(day.id))
    }
}

extension DeviceSyncQueryTests {
    @MainActor
    func testSelectedCostsUseOneBackgroundProjectionAndSeparateProbes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
            full: [UPF.macA: UPF.covered(), UPF.macB: UPF.covered()])
        var adopted = AdoptedUsage(digest: "generation", days: try UsageProjection.run(input).get().days, states: [])
        adopted.selection = .init(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let service = CostUsageService(homeDirectory: root.path, initialSnapshots: [:])
        let contribution = adopted.contribution(now: now, calendar: .current)
        let probes = try XCTUnwrap(contribution.publishedTotal)
        service.setRemoteSnapshots(probes, contribution: contribution, excluding: [])
        XCTAssertEqual(service.snapshot(for: .codex)?.allTimeTokens, probes[.codex]?.allTimeTokens)
        let selection = UsageDeviceSelection.devices([UPF.macA, UPF.macB])
        let first = await service.deviceScopedSnapshot(for: .codex, devices: selection, localID: nil, now: now)
        let second = await service.deviceScopedSnapshot(for: .cursor, devices: selection, localID: nil, now: now)
        XCTAssertEqual(first?.allTimeTokens, 200)
        XCTAssertNil(second)
        XCTAssertEqual(service.selectionProjectionCount, 1)
        let pending = AdoptedUsage(digest: "generation", days: adopted.group, states: [], hidden: [UPF.macA])
        service.setRemoteSnapshots(probes, contribution: pending.contribution(now: now, calendar: .current), excluding: [])
        let overview = service.deviceSyncOverview(tools: [.codex], localDeviceID: nil)
        XCTAssertTrue(overview.groupWaitingForRepublication)
        XCTAssertEqual(overview.waitingForRepublication, [UPF.macA])
        let suppressed = await service.deviceScopedSnapshot(for: .codex, devices: selection, localID: nil, now: now)
        XCTAssertNil(suppressed)
        service.setRemoteSnapshots(probes, contribution: contribution, excluding: [])
        let restored = await service.deviceScopedSnapshot(for: .codex, devices: selection, localID: nil, now: now)
        XCTAssertEqual(restored?.allTimeTokens, 200)
        XCTAssertEqual(service.selectionProjectionCount, 2)
        XCTAssertFalse(service.deviceSyncOverview(tools: [.codex], localDeviceID: nil).groupWaitingForRepublication)
    }
}

extension DeviceSyncQueryTests {
    @MainActor
    func testCustomExpirationRetryAndEarlyHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let mark = try await store.usageSummaryReadMark()
        let service = CostUsageService(homeDirectory: root.path, initialSnapshots: [:])
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let subjects = UsageDeviceSelection.devices([UPF.macA, UPF.macB])
        func make(_ full: UsageSummaryInput.Full, excluding: Set<String> = []) -> AdoptedUsage {
            let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                                  full: [UPF.macA: full, UPF.macB: full])
            let row = UsageSummaryDay(scope: "device", subject: UPF.macA, tool: .codex,
                                      day: UPF.day, micros: 5, tokens: 5)
            var adopted = AdoptedUsage(digest: UUID().uuidString, days: [row], states: [])
            adopted.selection = .init(input: input, mark: mark,
                local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]),
                excludingEarly: excluding)
            return adopted
        }
        let fixture = make(.init(costCoverage: true, tokenCoverage: true), excluding: [UPF.macA])
        let excluded = try await Task.detached {
            var filtered = fixture
            try filtered.attachSelection(fixture.selection, excludingEarly: [UPF.macA])
            return filtered
        }.value
        XCTAssertTrue(try excluded.rows(.devices([UPF.macA]), local: "").isEmpty)
        XCTAssertNil(excluded.contribution(now: now, calendar: .current).snapshots[UPF.macA]?[.codex])

        let old = make(.init(costCoverage: true, tokenCoverage: true,
            costDays: [UPF.cost("2024-01-01", tokens: 5, micros: 5), UPF.cost(tokens: 2, micros: 2)]))
        let expired = await Task.detached { () -> Bool in
            do { _ = try old.rows(subjects, local: ""); return false }
            catch let error as SyncProtocolError { return error.code == "usage_custom_history_expired" }
            catch { return false }
        }.value
        XCTAssertTrue(expired)
        let recent = try await Task.detached {
            try old.rows(subjects, local: "", range: UPF.day...UPF.day)
        }.value
        XCTAssertEqual(recent.first?.tokens, 4)
        service.setRemoteSnapshots([:], contribution: old.contribution(now: now, calendar: .current), excluding: [])
        let incomplete = await service.deviceScopedSnapshot(for: .codex, devices: subjects, localID: nil, now: now)
        XCTAssertNil(incomplete)

        let broken = make(.init(costCoverage: true, tokenCoverage: true,
            costDays: [UPF.cost(tokens: SyncCostAuthority.limit, micros: 0)]))
        service.setRemoteSnapshots([:], contribution: broken.contribution(now: now, calendar: .current), excluding: [])
        let count = service.selectionProjectionCount
        for _ in 0..<2 {
            let failed = await service.deviceScopedSnapshot(for: .codex, devices: subjects, localID: nil, now: now)
            XCTAssertNil(failed)
        }
        XCTAssertEqual(service.selectionProjectionCount, count + 2)
    }

    @MainActor
    func testCustomSelectionDetectsPrunedFrozenWriterBeforeCaching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let day = "2024-01-02"
        let frozen = UsageSummaryDay(scope: "device", subject: UPF.w1, tool: .codex, day: day,
                                     tokens: 4, sources: ["writer_hour"], final: "frozen")
        let state = UsageSummaryState(subject: UPF.subject, link: "bound", writers: [UPF.w1], requestDetail: "partial")
        var input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.full(UPF.macA), UPF.full(UPF.macB)],
                              full: [UPF.macA: UPF.covered(day: UPF.day), UPF.macB: UPF.covered(day: UPF.day)])
        input.reference.days = [frozen]
        input.reference.states = [state]
        var adoption = AdoptedUsage(digest: "pruned", days: [frozen], states: [state])
        try adoption.attachSelection(.init(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:])),
            excludingEarly: [])
        let selected = UsageDeviceSelection.devices([UPF.w1, UPF.macA])
        let accepted = adoption
        try await Task.detached {
            let current = try accepted.rows(selected, local: "", range: UPF.day...UPF.day)
            XCTAssertFalse(current.isEmpty)
            XCTAssertThrowsError(try accepted.rows(selected, local: "", range: day...day)) {
                XCTAssertEqual(($0 as? SyncProtocolError)?.code, "usage_custom_history_expired")
            }
            XCTAssertNoThrow(try accepted.rows(selected, local: "", tools: [.gemini]))
            XCTAssertNoThrow(try accepted.rows(.devices([UPF.macA, UPF.macB]), local: ""))
        }.value
        let service = CostUsageService(homeDirectory: root.path, initialSnapshots: [:])
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        service.setRemoteSnapshots([:], contribution: accepted.contribution(now: now, calendar: .current), excluding: [])
        let lifetime = await service.deviceScopedSnapshot(for: .codex, devices: selected, localID: nil, now: now)
        XCTAssertNil(lifetime)
    }

    @MainActor
    func testPublisherFreezeDoesNotInvalidateRecomputedReaderDay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let event = UPF.event(UPF.w1, id: "recent", t: UPF.at(UPF.day + "T12:00:00Z"), tokens: 8, cost: 5)
        let cutoff = try XCTUnwrap(UsageProjection.earliest(UPF.day)) - 48 * 3600
        let readerNow = cutoff + 400 * 86400 - 3600
        var input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)],
                              writers: [UPF.w1: [event]], now: readerNow)
        input.reference.days = [UsageSummaryDay(scope: "device", subject: UPF.w1, tool: .codex,
            day: UPF.day, tokens: 8, sources: ["writer_hour"], final: "frozen")]
        let selection = AdoptedUsage.SelectionInput(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let result = try await Task.detached { try selection.projectedRows([UPF.w1, UPF.w2]) }.value
        XCTAssertEqual(result.days.first?.tokens, 8)
        XCTAssertTrue(result.expired.isEmpty)
        XCTAssertTrue(result.expiredTools.isEmpty)
        XCTAssertTrue(selection.advance(to: readerNow + 3599))
        XCTAssertFalse(selection.advance(to: readerNow + 3600))
    }

    @MainActor
    func testLinkedOverviewAndIndependentFrozenDays() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = UsageSummaryState(subject: UPF.subject, link: "bound", writers: [peer], requestDetail: "partial")
        let rows = [UsageSummaryDay(scope: "device", subject: UPF.subject, tool: .codex, day: "2024-01-02",
                                   tokens: 3, sources: ["legacy_hour"], final: "frozen"),
                    UsageSummaryDay(scope: "device", subject: peer, tool: .codex, day: "2024-01-02",
                                   tokens: 4, sources: ["writer_hour"], final: "frozen")]
        let adopted = AdoptedUsage(digest: "linked", days: rows, states: [state])
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let service = CostUsageService(homeDirectory: root.path, initialSnapshots: [:])
        service.setRemoteSnapshots([:], contribution: adopted.contribution(now: now, calendar: .current), excluding: [])
        let overview = service.deviceSyncOverview(tools: [.codex], localDeviceID: nil)
        XCTAssertEqual(Set(overview.byDevice.keys), [peer])
        XCTAssertEqual(overview.byDevice[peer]?.allTimeTokens, 7)
        let store = SyncStore(directory: root)
        let mark = try await store.usageSummaryReadMark()
        let writerID = peer
        let filtered = try await Task.detached {
            var result = adopted
            let input = UPF.input(devices: [UPF.writer(writerID)])
            try result.attachSelection(.init(input: input, mark: mark,
                local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:])),
                excludingEarly: [writerID])
            return result
        }.value
        XCTAssertNil(filtered.devices[peer])
        XCTAssertEqual(filtered.devices[UPF.subject]?.count, 2)
    }

    func testEarlyFilterKeepsUnrelatedFrozenDaysWhileWaiting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let day = "2024-01-02"
        let row = UsageSummaryDay(scope: "device", subject: UPF.macA, tool: .codex, day: day,
                                  tokens: 7, sources: ["full_snapshot"], final: "frozen")
        var adopted = AdoptedUsage(digest: "old", days: [row], states: [], hidden: [UPF.subject])
        let input = UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: UPF.covered(day: day)])
        try adopted.attachSelection(.init(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:])),
            excludingEarly: [UPF.macA])
        XCTAssertEqual(try adopted.rows(.devices([UPF.macA]), local: ""), [row])
    }

    func testEarliestRetainedDayAndRangeCache() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Retained")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root.appendingPathComponent("sync"))
        let db = try await store.db()
        try SyncStore.prepareUsageIndex(db)
        let full = UsageSummaryInput.Full(costCoverage: true, tokenCoverage: true,
            costDays: [UPF.cost("2024-01-02", tokens: 3, micros: 3), UPF.cost(tokens: 4, micros: 4)])
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [UPF.macA: full])
        let custom = try UsageProjection.run(UPF.input(devices: input.devices, full: input.full,
            scope: .custom([UPF.macA, UPF.macB]))).get()
        var adopted = AdoptedUsage(digest: "partial", days: [], states: [], custom: custom)
        adopted.selection = .init(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let contribution = adopted.contribution(now: now, calendar: .current)
        XCTAssertNil(contribution.publishedTotal)
        let scope = SyncUsageAttachment(url: await store.databaseURL, localDevice: UPF.macA, devices: [UPF.macB],
                                        adopted: adopted, published: true, authoritative: true)
        try await ledger.attachSyncedUsage(scope)
        let selection = UsageDeviceSelection.devices([UPF.macA, UPF.macB])
        for range in ["2026-12-01"...UPF.day, UPF.day...UPF.day] {
            XCTAssertEqual(try adopted.rows(selection, local: UPF.macA, range: range).first?.tokens, 4)
        }
        let earliest = try await ledger.earliestUsageDate(devices: selection)
        XCTAssertNotNil(earliest)
        XCTAssertEqual(adopted.selection?.cache.calculations.withLock { $0 }, 1)
    }

    @MainActor
    func testUnavailableAdoptionAndSharedWriterCard() async throws {
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let service = CostUsageService(homeDirectory: "/synthetic", initialSnapshots: [:])
        for status in [SyncUsageSummary.ReadResult.Status.waitingForEvidence, .recoveryRequired] {
            let missing = AdoptedUsage(digest: "", days: [], states: [], status: status)
            XCTAssertThrowsError(try missing.rows(.all, local: local))
            XCTAssertThrowsError(try missing.rows(.devices([peer]), local: local))
            XCTAssertEqual(try missing.rows(.local, local: local), [])
            let contribution = missing.contribution(now: now, calendar: .current)
            XCTAssertNil(contribution.publishedTotal)
            service.setRemoteSnapshots([:], contribution: contribution, excluding: [])
            XCTAssertEqual(service.deviceSyncOverview(tools: [.codex], localDeviceID: nil).unavailableStatus, status)
        }
        let shared = UsageSummaryState(subject: UPF.subject, link: "bound", writers: [UPF.w1, UPF.w2],
                                       requestDetail: "partial")
        let record = UsageSummaryDay(scope: "device", subject: UPF.subject, tool: .codex, day: UPF.day, tokens: 5)
        let adopted = AdoptedUsage(digest: "shared", days: [record], states: [shared])
        service.setRemoteSnapshots([:], contribution: adopted.contribution(now: now, calendar: .current), excluding: [])
        let overview = service.deviceSyncOverview(tools: [.codex], localDeviceID: nil)
        XCTAssertEqual(Set(overview.byDevice.keys), [UPF.subject])
        XCTAssertEqual(overview.linkedWriters[UPF.subject], shared.writers.sorted())
        XCTAssertEqual(overview.byDevice[UPF.subject]?.allTimeTokens, 5)
        for writer in shared.writers {
            XCTAssertEqual(try adopted.rows(.devices([writer]), local: local), [record])
        }
    }

    func testOneFrozenToolDoesNotClearAnotherToolsExpiration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let day = "2024-01-02"
        let row = UsageSummaryDay(scope: "device", subject: UPF.macA, tool: .codex,
                                  day: day, tokens: 7, sources: ["full_snapshot"], final: "frozen")
        var adopted = AdoptedUsage(digest: "old", days: [row], states: [])
        var full = UPF.covered(day: day)
        full.costDays.append(UPF.cost(day, tool: .cursor, tokens: 6, micros: 2))
        let input = UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: full])
        try adopted.attachSelection(.init(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:])),
            excludingEarly: [UPF.macA])
        XCTAssertEqual(adopted.expiredByDevice[UPF.macA], [day])
        XCTAssertThrowsError(try adopted.rows(.devices([UPF.macA]), local: ""))
        XCTAssertNil(adopted.contribution(now: Date(), calendar: .current).snapshots[UPF.macA])
    }

    func testRecoveryAndUnavailableDaysNeverBecomeZero() throws {
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let past = "2024-01-02"
        let rows = [nil, peer].flatMap { id in
            [UsageSummaryDay(scope: id == nil ? "group" : "device", subject: id, tool: .codex,
                             day: past, final: "unavailable", finalReason: "withdrawn"),
             UsageSummaryDay(scope: id == nil ? "group" : "device", subject: id, tool: .codex,
                             day: UPF.day, tokens: 7)]
        }
        let recovery = AdoptedUsage(digest: "recovery", days: rows, states: [], status: .recoveryRequired)
        XCTAssertTrue(recovery.contribution(now: now, calendar: .current).snapshots.isEmpty)
        let current = AdoptedUsage(digest: "current", days: rows, states: [])
        for selection in [UsageDeviceSelection.all, .devices([peer])] {
            XCTAssertThrowsError(try current.rows(selection, local: local, range: past...past))
            XCTAssertEqual(try current.rows(selection, local: local, range: UPF.day...UPF.day).map(\.tokens), [7])
        }
        let contribution = current.contribution(now: now, calendar: .current)
        XCTAssertNil(contribution.publishedTotal)
        XCTAssertNil(contribution.snapshots[peer])
    }

    @MainActor
    func testLinkedUnavailableDayUsesRosterIdentityWithoutMaskingIndependentHistory() async throws {
        let state = UsageSummaryState(subject: UPF.subject, link: "bound", writers: [peer], requestDetail: "partial")
        let day = "2024-01-02"
        let missing = UsageSummaryDay(scope: "device", subject: peer, tool: .codex, day: day,
                                      final: "unavailable", finalReason: "withdrawn")
        let valid = UsageSummaryDay(scope: "device", subject: UPF.subject, tool: .codex, day: day,
                                    tokens: 3, sources: ["legacy_hour"], final: "frozen")
        let independent = AdoptedUsage(digest: "independent", days: [missing, valid], states: [state])
        XCTAssertEqual(try independent.rows(.devices([peer]), local: local), [valid])
        let other = UsageSummaryDay(scope: "device", subject: local, tool: .codex, day: day, tokens: 2)
        let adopted = AdoptedUsage(digest: "missing", days: [missing, other], states: [state])
        let service = CostUsageService(homeDirectory: "/synthetic", initialSnapshots: [:])
        service.setRemoteSnapshots([:], contribution: adopted.contribution(now: Date(), calendar: .current), excluding: [])
        let overview = service.deviceSyncOverview(tools: [.codex], localDeviceID: local)
        XCTAssertEqual(overview.expiredDeviceDays[peer], [day])
        XCTAssertNil(overview.expiredDeviceDays[UPF.subject])
        let breakdown = try XCTUnwrap(OverviewDeviceBreakdown(overview, devices: []))
        XCTAssertEqual(Set(breakdown.entries.map(\.id)), [local, peer])
        XCTAssertEqual(breakdown.unavailableDevices, [peer])
    }

    func testUnavailableDayRespectsLedgerToolFilter() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("UnavailableTool")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root.appendingPathComponent("sync"))
        let db = try await store.db()
        try SyncStore.prepareUsageIndex(db)
        let rows = [UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day,
                                    final: "unavailable", finalReason: "withdrawn"),
                    UsageSummaryDay(scope: "group", subject: nil, tool: .cursor, day: UPF.day,
                                    micros: 8, tokens: 7, ledgerTokens: 7)]
        let adopted = AdoptedUsage(digest: "tools", days: rows, states: [])
        try await ledger.attachSyncedUsage(SyncUsageAttachment(url: await store.databaseURL, localDevice: local,
            devices: [peer], adopted: adopted, published: true, authoritative: true))
        let start = Date(timeIntervalSince1970: Double(UPF.at("2026-12-19T00")))
        let range = DateInterval(start: start, duration: 3 * 86400)
        let value = try await ledger.summary(.init(range: range, tools: [.cursor], devices: .all))
        XCTAssertEqual(value.costMicros, 8)
        do {
            _ = try await ledger.summary(.init(range: range, tools: [.codex], devices: .all))
            XCTFail("Expected unavailable tool")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "usage_custom_history_expired")
        }
    }

    func testBreakdownDistinguishesPendingFromUnavailable() throws {
        var scope = DeviceSyncCostOverview(total: .empty, byDevice: [local: .empty, peer: .empty])
        scope.waitingForRepublication = [UPF.subject]
        let pending = try XCTUnwrap(OverviewDeviceBreakdown(scope, devices: []))
        XCTAssertTrue(pending.groupWaitingForRepublication)
        XCTAssertFalse(pending.groupUnavailable)
        scope.waitingForRepublication = []
        scope.expiredDays = [UPF.day]
        let expired = try XCTUnwrap(OverviewDeviceBreakdown(scope, devices: []))
        XCTAssertTrue(expired.groupUnavailable)
    }

    @MainActor
    func testRecentOverviewSurvivesLossAndMockHistoryIsIsolated() async throws {
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: now)
        let limit = formatter.string(from: now.addingTimeInterval(-15 * 86400))
        let rows = [nil, peer].map { id in
            UsageSummaryDay(scope: id == nil ? "group" : "device", subject: id, tool: .codex, day: day,
                            micros: 123456789, tokens: 73, ledgerTokens: 71)
        }
        let loss = AdoptedUsage(digest: "recent", days: rows, states: [], unrecoverableThrough: limit)
        let service = CostUsageService(homeDirectory: "/synthetic", initialSnapshots: [:])
        service.setRemoteSnapshots([:], contribution: loss.contribution(now: now, calendar: .current), excluding: [])
        let overview = service.deviceSyncOverview(tools: [.codex], localDeviceID: local)
        XCTAssertEqual(overview.total.todayTokens, 73)
        XCTAssertEqual(overview.unavailablePeriods, [.all, .month])
        XCTAssertEqual(overview.byDevice[peer]?.last7DaysTokens, 73)
        let changed = AdoptedUsage(digest: "today", days: rows, states: [], unrecoverableThrough: day)
        service.setRemoteSnapshots([:], contribution: changed.contribution(now: now, calendar: .current), excluding: [])
        let updated = service.deviceSyncOverview(tools: [.codex], localDeviceID: local)
        XCTAssertEqual(updated.unavailablePeriods, [.all, .month, .week, .yesterday, .today])
        let mock = CostUsageService(homeDirectory: "/synthetic", mockProvider: { true }, initialSnapshots: [:])
        mock.setRemoteSnapshots([:], contribution: loss.contribution(now: now, calendar: .current), excluding: [])
        let history = await mock.deviceScopedHistory(for: .codex, timeframe: .week, devices: .all, localID: local, now: now)
        XCTAssertFalse(history.days.contains { $0.costUSD == 123.456789 })
    }

    @MainActor
    func testCancellingOneCostWaiterKeepsSharedProjectionAlive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)])
        var adoption = AdoptedUsage(digest: "joined", days: [], states: [])
        adoption.selection = .init(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let started = expectation(description: "projection started")
        let resume = DispatchSemaphore(value: 0)
        adoption.selection?.stream = SelectionStream { consume in
            started.fulfill()
            guard resume.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            try consume([UPF.event(UPF.w1, id: "shared", t: UPF.now - 86400, tokens: 8, cost: 3)])
        }
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let service = CostUsageService(homeDirectory: root.path, initialSnapshots: [:])
        service.setRemoteSnapshots([:], contribution: adoption.contribution(now: now, calendar: .current), excluding: [])
        let devices = UsageDeviceSelection.devices([UPF.w1, UPF.w2])
        let first = Task { await service.deviceScopedSnapshot(for: .codex, devices: devices, localID: nil, now: now) }
        await fulfillment(of: [started], timeout: 3)
        let joined = expectation(description: "second waiter entered")
        let second = Task { @MainActor in
            joined.fulfill()
            return await service.deviceScopedSnapshot(for: .codex, devices: devices, localID: nil, now: now)
        }
        await fulfillment(of: [joined], timeout: 3)
        first.cancel()
        resume.signal()
        let surviving = await second.value
        XCTAssertEqual(surviving?.allTimeTokens, 8)
        let cancelled = await first.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(service.selectionProjectionCount, 1)
    }

    func testOpenLegacyRangeChangesAtSubjectMidnight() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let midnight = UPF.at("2026-12-22T16:00:00Z")
        let handoff = midnight - 86400
        let writer = UPF.writer(UPF.w1, marker: .init(via: UPF.producer, hour: handoff))
        let event = UPF.event(UPF.w1, id: "future-writer", t: midnight + 60, tokens: 7, cost: 1)
        let coverage = UPF.coverage([], state: "catching_up", forwarded: midnight + 3600)
        let input = UPF.input(devices: [UPF.full(UPF.macA), writer], writers: [UPF.w1: [event]],
            feeds: [UPF.feed([], coverage: coverage)], subjects: [UPF.revision(zone: "Asia/Shanghai")],
            handoffs: [UPF.handoff(writer: UPF.w1, hour: handoff)], now: midnight - 3601,
            scope: .custom([UPF.subject]))
        let source = AdoptedUsage.SelectionInput(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let before = try await UsageSelectionWorker.shared.rows(source, subjects: [UPF.subject])
        XCTAssertEqual(before.days.first?.partial, false)
        var later = input
        later.now = midnight
        let expected = try UsageProjection.run(later).get()
        XCTAssertEqual(expected.days.first?.partial, true)
        XCTAssertTrue(source.advance(to: midnight - 1))
        XCTAssertFalse(source.advance(to: midnight))
    }

    func testCancelledSelectionNeverInstallsRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)])
        var selection = AdoptedUsage.SelectionInput(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: "one", legacyGeneration: nil, retentionStart: nil, devices: [:]))
        selection.stream = SelectionStream { consume in
            try consume([UPF.event(UPF.w1, id: "one", t: UPF.now, tokens: 1)])
            withUnsafeCurrentTask { $0?.cancel() }
            try consume([])
        }
        let source = selection
        let task = Task { try await UsageSelectionWorker.shared.rows(source, subjects: [UPF.w1, UPF.w2]) }
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertNil(source.cache.lookup([UPF.w1, UPF.w2]))
        XCTAssertNil(source.cache.prefix.withLock { $0 })
    }

    func testStreamingElectionAcrossShuffledDays() async throws {
        let start = UPF.now - 10 * 86400
        let subjects: Set<String> = [UPF.w1, UPF.w2]
        for _ in 0..<8 {
            var writers: [String: [UsageSummaryInput.Event]] = [:]
            for owner in subjects {
                var rows: [UsageSummaryInput.Event] = []
                for i in 0..<600 {
                    let offset = i % 5 + (owner == UPF.w1 ? 0 : 2)
                    rows.append(UPF.event(owner, id: i % 13 == 0 ? nil : "id-\(i)",
                        t: start + Int64(offset * 86400), tokens: owner == UPF.w1 ? 1 : 4,
                        cost: 1, parser: owner == UPF.w2 && i % 2 == 0 ? 2 : 1, position: Int64(i)))
                }
                writers[owner] = rows.shuffled()
            }
            let input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)].shuffled(),
                                  writers: writers, scope: .custom(subjects))
            let expected = try UsageProjection.run(input).get()
            let actual = try UsageProjection.run(input, stream: .arrays(input)).get()
            XCTAssertEqual(actual.days, expected.days)
            XCTAssertEqual(actual.expiredTools, expected.expiredTools)
        }
    }

    // Run in a fresh test process with VIBEBAR_LARGE_SELECTION=1.
    // Darwin ru_maxrss is the process high-water mark in bytes.
    func testCustomSelectionHistoryBenchmark() async throws {
        let large = ProcessInfo.processInfo.environment["VIBEBAR_LARGE_SELECTION"] == "1"
        let days = large ? 730 : 2
        let perWriter = large ? 1_000 : 10
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let mark = try await store.usageSummaryReadMark()
        try await Task.detached {
            func peak() -> Int {
                var usage = rusage()
                precondition(getrusage(RUSAGE_SELF, &usage) == 0)
                return Int(usage.ru_maxrss)
            }
            let baseline = peak()
            let start = UPF.now - UPF.now % 86_400 - Int64(days * 86_400)
            func events(_ owner: String) -> [UsageSummaryInput.Event] {
                (0..<(days * perWriter)).map { index in
                    let timestamp = start + Int64(index / perWriter * 86_400 + index % perWriter * 60)
                    return UPF.event(owner, id: "shared-\(index)", t: timestamp, tokens: 1, cost: 1,
                                     position: Int64(index))
                }
            }
            let input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)],
                                  writers: [UPF.w1: events(UPF.w1), UPF.w2: events(UPF.w2)])
            let selection = AdoptedUsage.SelectionInput(input: input, mark: mark,
                local: .init(usageGeneration: "initial", legacyGeneration: nil, retentionStart: nil, devices: [:]))
            let published = (0..<days).map { i in
                UsageSummaryDay(scope: "group", subject: nil, tool: .codex,
                    day: UsageProjectionContext.utcLabel(start + Int64(i * 86400)),
                    micros: Int64(perWriter), tokens: Int64(perWriter), ledgerTokens: Int64(perWriter))
            }
            let beforeDefault = peak()
            let defaultStart = ContinuousClock.now
            let adoption = AdoptedUsage(digest: "fixture", days: published, states: [])
            let defaultElapsed = defaultStart.duration(to: .now)
            XCTAssertEqual(adoption.group.count, days)
            let defaultPeak = peak()
            var latest = published
            latest[days - 1].tokens += 1
            let refresh = ContinuousClock.now
            let updated = AdoptedUsage(digest: "next", days: latest, states: [])
            let defaultUpdate = refresh.duration(to: .now)
            XCTAssertNotEqual(adoption.group, updated.group)
            print("Default delta=\(defaultPeak - beforeDefault) elapsed=\(defaultElapsed) update=\(defaultUpdate)")
            let loaded = peak()
            let clock = ContinuousClock()
            let begin = clock.now
            let result = try selection.project([UPF.w1, UPF.w2])
            let elapsed = begin.duration(to: clock.now)
            let high = peak()
            let updateStart = clock.now
            var recent = input
            for owner in [UPF.w1, UPF.w2] {
                recent.writerEvents[owner] = Array((input.writerEvents[owner] ?? []).suffix(perWriter))
            }
            recent.writerEvents[UPF.w1]?.append(UPF.event(UPF.w1, id: "extra", t: start + Int64(days * 86400 - 1),
                                                         tokens: 1, cost: 1))
            var next = AdoptedUsage.SelectionInput(input: recent, mark: mark,
                local: .init(usageGeneration: "next", legacyGeneration: nil, retentionStart: nil, devices: [:]))
            let saved = selection.cache.prefix.withLock { $0 }
            XCTAssertNotNil(saved)
            next.cache.prefix.withLock { $0 = saved }
            next.cut = published.last?.day
            next.suffix = .arrays(recent)
            let refreshed = try next.project([UPF.w1, UPF.w2])
            let updateElapsed = updateStart.duration(to: clock.now)
            XCTAssertEqual(refreshed.days.count, result.days.count)
            XCTAssertEqual(refreshed.days.last?.tokens, Int64(perWriter + 1))
            print("Custom update=\(updateElapsed) delta=\(peak() - loaded)")
            XCTAssertEqual(result.days.count + result.expiredDays.count, days)
            XCTAssertFalse(result.days.isEmpty)
            XCTAssertTrue(result.days.allSatisfy { $0.tokens == Int64(perWriter) })
            print("Custom selection facts=\(days * perWriter * 2) baseline=\(baseline) inputPeak=\(loaded) peak=\(high) elapsed=\(elapsed) retained=\(result.days.count) expired=\(result.expiredDays.count)")
        }.value
    }
}
