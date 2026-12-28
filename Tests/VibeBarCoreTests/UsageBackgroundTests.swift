import Foundation
import Synchronization
import XCTest
@testable import VibeBarCore

final class UsageBackgroundTests: XCTestCase {
    struct Sessions: UsageDashboardSessionSource {
        let now: Date
        func sessions(activeSince: Date) async -> [SessionSummary] {
            [SessionSummary(provider: .codex, sessionID: "synthetic", harness: .codex,
                createdAt: now.addingTimeInterval(-500), lastActiveAt: now.addingTimeInterval(-300),
                sourcePath: "/synthetic/file.jsonl")]
        }
        func totalSessionCount() async -> Int { 1 }
    }

    func testLocalFailureKeepsSessionsAndRetriesYearCoverage() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("LocalFailure")
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let aggregator = UsageDashboardAggregator(ledger: ledger, sessions: Sessions(now: now), structures: nil, activity: nil)
        let query = UsageDashboardQuery(range: .week, interval: .init(start: now.addingTimeInterval(-604800), end: now))
        await ledger.failNextRead(dashboard: true)
        let result = await aggregator.snapshot(query, now: now)
        XCTAssertNil(result.readIssue)
        XCTAssertEqual(result.hero.sessions, 1)
        try await ledger.ingest(UsageLedgerFixtures.batch(path: "/synthetic/file.jsonl",
            events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(date: now.addingTimeInterval(-3600),
                input: 7, output: 0, messageId: "msg", requestId: "req"))]))
        await ledger.failNextRead(dashboard: false)
        let missing = await aggregator.yearHeatmap(query, now: now)
        let recovered = await aggregator.yearHeatmap(query, now: now)
        XCTAssertNil(missing.coversFrom)
        XCTAssertNotNil(recovered.coversFrom)
    }

    func testSharedPassMatchesIndependentScopes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mark = try await SyncStore(directory: root).usageSummaryReadMark()
        try await Task.detached {
            let owners = [UPF.macA, UPF.macB, UPF.macC, "fourth"]
            let scope = Set(owners + [UPF.w1])
            for count in [1, 2, 4] {
                var full: [String: UsageSummaryInput.Full] = [:]
                for owner in owners {
                    var events: [UsageSummaryInput.Event] = []
                    for i in 0..<100 {
                        events.append(UPF.event(owner, id: "id-\(i)", t: UPF.now - Int64(i * 500),
                            tokens: 1, cost: 2, sourceDay: UPF.day, parser: Int64.random(in: 1...4),
                            position: Int64(i), tool: i % 5 == 0 ? .grok : .codex))
                    }
                    full[owner] = UPF.covered(events: events.shuffled())
                }
                let input = UPF.input(devices: owners.map { UPF.full($0) } + [UPF.writer(UPF.w1)],
                    full: full, writers: [UPF.w1: [UPF.event(UPF.w1, id: "id-1", t: UPF.now, tokens: 7)]])
                var source = AdoptedUsage.SelectionInput(input: input, mark: mark,
                    local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
                let scans = Mutex(0)
                source.stream = SelectionStream { consume in
                    scans.withLock { $0 += 1 }
                    try SelectionStream.arrays(input).scan(consume)
                }
                let result = try source.projections(group: scope, cards: Set(owners.prefix(count)))
                XCTAssertEqual(scans.withLock { $0 }, 1)
                XCTAssertEqual(result.count, count + 1)
                for (ids, value) in result {
                    var reference = input
                    reference.scope = .custom(ids)
                    let expected = try UsageProjection.run(reference).get()
                    XCTAssertEqual(value.days, expected.days)
                    XCTAssertEqual(value.expiredTools, expected.expiredTools)
                    XCTAssertEqual(value.summaryDigest, expected.summaryDigest)
                }
            }
        }.value
    }
}

extension UsageBackgroundTests {
    func testRevocationBypassesThrottleAndDemandCoalesces() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mark = try await SyncStore(directory: root).usageSummaryReadMark()
        let subjects: Set<String> = [UPF.w1, UPF.w2]
        func source(_ tokens: Int64) -> AdoptedUsage.SelectionInput {
            let input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)],
                writers: [UPF.w1: [UPF.event(UPF.w1, id: "change", t: UPF.now, tokens: tokens, cost: 1)]])
            return .init(input: input, mark: mark,
                local: .init(usageGeneration: String(tokens), legacyGeneration: nil, retentionStart: nil, devices: [:]))
        }
        XCTAssertEqual(UsageRefreshPolicy.rest(after: .seconds(3)), .seconds(57))
        XCTAssertEqual(UsageRefreshPolicy.rest(after: .seconds(60)), .seconds(600))
        let worker = UsageSelectionWorker.shared
        var previous = source(1)
        _ = try await worker.rows(previous, subjects: subjects)
        for n in 2...20 {
            let next = source(Int64(n))
            XCTAssertTrue(next.canCarry(previous))
            next.cache.inherit(previous.cache)
            XCTAssertEqual(next.cache.runs.withLock { $0 }, 0)
            previous = next
        }
        let stale = try await worker.rows(previous, subjects: subjects)
        XCTAssertTrue(stale.stale)
        XCTAssertEqual(stale.days.first?.tokens, 1)
        previous.cache.force()
        for _ in 0..<10 { _ = try await worker.rows(previous, subjects: subjects) }
        for _ in 0..<100 where previous.cache.isUpdating(subjects) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(previous.cache.runs.withLock { $0 }, 1)
        XCTAssertEqual(previous.cache.lookup(subjects)?.days.first?.tokens, 20)
        var revoked = source(21)
        revoked.input.closedGrants = ["withdrawn"]
        XCTAssertFalse(revoked.canCarry(previous))
        var moved = source(22)
        moved.input.handoffs = [UPF.handoff(writer: UPF.w1, hour: UPF.now)]
        XCTAssertFalse(moved.canCarry(previous))
        var left = source(23)
        left.input.devices[0].revoked = true
        XCTAssertFalse(left.canCarry(previous))
    }

    func testBoundedModelMerge() throws {
        let merge = LegacyModelMerge(limit: 3)
        for n in (0..<1000).shuffled() {
            try merge.add(.init(day: "one", model: "m\(n % 50)", tokens: 1, micros: 2))
        }
        var count = 0
        try merge.finish { row in
            XCTAssertEqual(row.tokens, 20)
            XCTAssertEqual(row.micros, 40)
            count += 1
        }
        XCTAssertEqual(count, 50)
    }

    func testStreamedLegacyMatchesReferenceAndRejectsDamage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let db = try await store.db()
        try SyncStore.prepareUsageIndex(db)
        try db.exec(SyncStore.legacyUsageIndexSchema)
        let facts = (0..<1050).map { UPF.fact("key-\($0)", t: UPF.now - Int64($0 * 60), model: "m\($0 % 35)", input: 1) }
        try db.transaction {
            for fact in facts.shuffled() {
                try db.run("INSERT INTO usage_legacy_facts VALUES (?,x'01',?,?,'codex',?,?,?)",
                    [.text(UPF.macA), .text(UPF.subject), .text(UPF.producer),
                     .int(fact.t - fact.t % 3600), .text(fact.lid), .bytes(try fact.json.encoded())])
            }
        }
        let connection = try await store.openUsageReadConnection(disabled: { false })
        let reader = UsageAuthorityFactReader(connection: connection, owners: [UPF.macA])
        let ids: Set<String> = [UPF.macA, UPF.subject]
        var input = UPF.input(devices: [UPF.full(UPF.macA)], feeds: [UPF.feed(facts)],
            subjects: [UPF.revision()], scope: .custom(ids))
        let expected = try UsageProjection.run(input).get()
        input.legacyFeeds[0].facts = []
        let mark = try await store.usageSummaryReadMark()
        let stream = reader.selectionStream()
        let worker = UsageSelectionWorker.shared
        for bad in [false, true] {
            if bad { input.legacyFeeds[0].coverage?.factsDigest = "bad" }
            var selection = AdoptedUsage.SelectionInput(input: input, mark: mark,
                local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
            selection.stream = stream
            do {
                let rows = try await worker.rows(selection, subjects: ids)
                XCTAssertFalse(bad)
                XCTAssertEqual(rows.days, expected.days)
                XCTAssertFalse(rows.days.isEmpty)
            } catch {
                if !bad { throw error }
                XCTAssertNil(selection.cache.lookup(ids))
            }
        }
    }

    @MainActor
    func testSnapshotFailureAndPrivacy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        var adoption = AdoptedUsage(digest: "stale", days: [], states: [])
        adoption.selection = .init(input: UPF.input(devices: []), mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        adoption.selection?.reopen = { throw UsageAuthoritySnapshotError.closed }
        var settings = CostDataSettings.default
        let service = CostUsageService(homeDirectory: root.path, costDataSettingsProvider: { settings }, initialSnapshots: [:])
        service.setRemoteSnapshots([:], contribution: adoption.contribution(now: now, calendar: .current), excluding: [])
        let devices = UsageDeviceSelection.devices([UPF.w1, UPF.w2])
        let issue = await service.snapshotIssue(tools: [.codex], devices: devices, local: nil)
        XCTAssertEqual(issue, .unavailable)
        let dto = MCPCostSnapshotsDTO(generatedAt: now, privacyModeEnabled: false, tools: [], issue: issue)
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(dto), as: UTF8.self).contains("unavailable"))
        settings.privacyModeEnabled = true
        let hidden = await service.deviceScopedSnapshot(for: .codex, devices: devices, localID: nil, now: now)
        XCTAssertNil(hidden)
        XCTAssertFalse(service.selectionUpdating(devices, local: nil))
    }
}
