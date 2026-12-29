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
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let merge = LegacyModelMerge(limit: 3, directory: directory)
        for n in (0..<1000).shuffled() {
            try merge.add(.init(day: "one", model: "m\(n % 50)", tokens: 1, micros: 2))
        }
        XCTAssertTrue(merge.privateUnlinkedRuns)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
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
        input.legacyFeeds[0].facts = []
        let mark = try await store.usageSummaryReadMark()
        let stream = reader.selectionStream()
        let worker = UsageSelectionWorker.shared
        input.full[UPF.macA] = UPF.covered(tokens: 17, micros: 3)
        for i in 0..<16 {
            let variant = i % 4
            let sample = facts.shuffled()
            var coverage = UPF.coverage(sample)
            var reference = input
            if variant == 1 { coverage.factsDigest = "bad" }
            if variant == 2 { coverage.factCount += 1 }
            if variant == 3 { coverage = UPF.coverage(Array(sample.dropLast())) }
            input.legacyFeeds[0].coverage = coverage
            reference.legacyFeeds = [UPF.feed(sample, coverage: coverage)]
            var published = input
            published.scope = .group
            var expected = reference
            expected.scope = .group
            let group = try UsageProjection.calculate(published, stream: stream)
            let oracleGroup = try UsageProjection.run(expected).get()
            XCTAssertEqual(group.days, oracleGroup.days)
            XCTAssertEqual(group.states, oracleGroup.states)
            for state in group.states { XCTAssertNoThrow(try SyncUsageSummary.state(state.payload)) }
            XCTAssertTrue(group.fingerprints == oracleGroup.fingerprints)
            let oracle = try UsageProjection.run(reference).get()
            var selection = AdoptedUsage.SelectionInput(input: input, mark: mark,
                local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
            selection.stream = stream
            let rows = try await worker.rows(selection, subjects: ids)
            XCTAssertEqual(rows.days, oracle.days)
            XCTAssertEqual(rows.expiredTools, oracle.expiredTools)
            if variant != 0 {
                XCTAssertEqual(try UsageProjection.prepare(input, reader: reader).legacy[UPF.subject]?.history, "check_failed")
                XCTAssertEqual(rows.days.first?.tokens, 17)
                XCTAssertTrue(try UsageProjection.prepare(input, reader: reader).failed.contains(
                    UsageProjectionContext.key(UPF.macA, UPF.subject)))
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

extension UsageBackgroundTests {
    @MainActor
    func testSnapshotRetriesConcurrentAdoption() async throws {
        let service = CostUsageService(homeDirectory: "/synthetic", initialSnapshots: [:])
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        func apply(_ tokens: Int64) {
            let row = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day, tokens: tokens, ledgerTokens: tokens)
            let usage = AdoptedUsage(digest: String(tokens), days: [row], states: [])
            service.setRemoteSnapshots([:], contribution: usage.contribution(now: now, calendar: .current), excluding: [])
        }
        apply(1)
        let output = try await service.mcpSnapshots([.codex], devices: .all, local: nil, now: now) {
            apply(2)
            return []
        }
        XCTAssertNil(output.issue)
        XCTAssertEqual(output.tools.count, 1)
        var changes: Int64 = 2
        let local = try await service.mcpSnapshots([.codex], devices: .local, local: nil, now: now) {
            changes += 1
            apply(changes)
            return []
        }
        XCTAssertNil(local.issue)
    }

    func testHiddenCardRetainsIndependentFrozenRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let row = UsageSummaryDay(scope: "device", subject: UPF.macA, tool: .codex, day: "2024-01-02",
                                  tokens: 7, sources: ["full_snapshot"], final: "frozen")
        var adoption = AdoptedUsage(digest: "old", days: [row], states: [], hidden: [UPF.subject])
        let input = UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: UPF.covered(day: row.day)])
        let source = AdoptedUsage.SelectionInput(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        var preferences = DeviceSyncPreferences.default
        preferences.excludedLegacyDevices = [UPF.macA]
        adoption = try await UsageSelectionWorker.shared.adopt(source, members: [UPF.macA], digest: "old",
            states: [], days: [row], hidden: [UPF.subject], status: .current, loss: nil, preferences: preferences)
        XCTAssertEqual(try adoption.rows(.devices([UPF.macA]), local: ""), [row])
        XCTAssertThrowsError(try adoption.rows(.all, local: ""))
    }

    func testDashboardObservesBackgroundPublication() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Background")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root.appendingPathComponent("sync"))
        try SyncStore.prepareUsageIndex(try await store.db())
        let ids: Set<String> = [UPF.w1, UPF.w2]
        let source = AdoptedUsage.SelectionInput(input: UPF.input(devices: []), mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        var adoption = AdoptedUsage(digest: "test", days: [], states: [])
        adoption.selection = source
        try await ledger.attachSyncedUsage(.init(url: await store.databaseURL, localDevice: UPF.macA,
            devices: ids, adopted: adoption, published: true, authoritative: true))
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let aggregator = UsageDashboardAggregator(ledger: ledger, sessions: nil, structures: nil, activity: nil)
        let query = UsageDashboardQuery(range: .week, interval: .init(start: now.addingTimeInterval(-604800), end: now),
                                        devices: .devices(ids))
        for tokens: Int64 in [11, 22, 33] {
            if tokens == 33 {
                for i in 0..<4 {
                    try source.cache.publish(.init(subjects: ["other-\(i)"], days: [], expired: [], expiredTools: [:]))
                }
                XCTAssertNil(source.cache.lookup(ids))
            }
            let row = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day, tokens: tokens, ledgerTokens: tokens)
            try source.cache.publish(.init(subjects: ids, days: [row], expired: [], expiredTools: [:]))
            let snapshot = await aggregator.snapshot(query, now: now)
            XCTAssertEqual(snapshot.hero.tokens.total, tokens)
        }
    }
}

extension UsageBackgroundTests {
    func testIdleHiddenSubjectDoesNotBlockIndependentDevice() throws {
        let row = UsageSummaryDay(scope: "device", subject: UPF.macB, tool: .codex, day: UPF.day, tokens: 7)
        var preferences = DeviceSyncPreferences.default
        preferences.excludedLegacyDevices = [UPF.macA]
        let deferred = AdoptedUsage.deferred(digest: "next", days: [row], states: [], hidden: [UPF.subject],
            loss: nil, preferences: preferences, selection: nil)
        XCTAssertEqual(try deferred.rows(.devices([UPF.macB]), local: ""), [row])
        XCTAssertThrowsError(try deferred.rows(.all, local: ""))
        XCTAssertNil(deferred.contribution(now: Date(), calendar: .current).publishedTotal)
        let idle = AdoptedUsage.deferred(digest: "idle", days: [row], states: [], hidden: [],
            loss: nil, preferences: preferences, selection: nil)
        XCTAssertThrowsError(try idle.rows(.all, local: ""))
        XCTAssertThrowsError(try idle.rows(.devices([UPF.macA]), local: ""))
        XCTAssertNil(idle.contribution(now: Date(), calendar: .current).publishedTotal)
    }
}

extension UsageBackgroundTests {
    func testIdleBoundWriterHasNoEarlyHistoryToExclude() throws {
        let row = UsageSummaryDay(scope: "device", subject: UPF.subject, tool: .codex, day: UPF.day, tokens: 7)
        let state = UsageSummaryState(subject: UPF.subject, link: "bound", writers: [UPF.w1], requestDetail: "partial")
        var preferences = DeviceSyncPreferences.default
        preferences.excludedLegacyDevices = [UPF.w1]
        let pending = AdoptedUsage.deferred(digest: "idle", days: [row], states: [state],
            hidden: [], loss: nil, preferences: preferences, selection: nil)
        XCTAssertEqual(try pending.rows(.devices([UPF.w1]), local: UPF.macA), [row])
    }

    func testIdleDashboardShowsPending() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("Idle")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root.appendingPathComponent("sync"))
        try SyncStore.prepareUsageIndex(try await store.db())
        let pending = AdoptedUsage.deferred(digest: "idle", days: [], states: [],
            hidden: [], loss: nil, preferences: .default, selection: nil)
        try await ledger.attachSyncedUsage(.init(url: await store.databaseURL, localDevice: UPF.macA,
            devices: [UPF.macB], adopted: pending, published: true, authoritative: true))
        let now = Date()
        let aggregator = UsageDashboardAggregator(ledger: ledger, sessions: nil, structures: nil, activity: nil)
        let query = UsageDashboardQuery(range: .week, interval: .init(start: now.addingTimeInterval(-604800), end: now))
        let snapshot = await aggregator.snapshot(query, now: now)
        XCTAssertEqual(snapshot.readIssue, .waitingForRepublication)
    }
}

extension UsageBackgroundTests {
    func testStreamMismatchRestoresTrustedHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let db = try await store.db()
        try SyncStore.prepareUsageIndex(db)
        try db.exec(SyncStore.legacyUsageIndexSchema)
        try SyncStore.prepareLegacyTrust(db)
        let a = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)
        let b = UPF.fact("b", t: UPF.at("2026-12-20T04"), input: 70)
        try db.run("INSERT INTO usage_legacy_trusted_facts VALUES (?,?,0,'codex',?,?)",
            [.text(UPF.macA), .text(UPF.subject), .int(a.t), .bytes(try a.json.encoded())])
        try db.run("INSERT INTO usage_legacy_facts VALUES (?,x'01',?,?,'codex',?,?,?)",
            [.text(UPF.macA), .text(UPF.subject), .text(UPF.producer), .int(b.t), .text(b.lid), .bytes(try b.json.encoded())])
        let connection = try await store.openUsageReadConnection(disabled: { false })
        let reader = UsageAuthorityFactReader(connection: connection, owners: [UPF.macA])
        let old = UsageSummaryInput.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 9,
            headHash: String(repeating: "H", count: 43), coverage: UPF.coverage([a]), facts: [a])
        for bad in [UPF.coverage([b], count: 2), UPF.coverage([b], digest: "bad")] {
            var input = UPF.input(devices: [UPF.full(UPF.macA)], feeds: [UPF.feed([b], coverage: bad)],
                trusted: [old], subjects: [UPF.revision()], scope: .custom([UPF.subject]))
            let expected = try UsageProjection.run(input).get()
            input.trusted[0].facts = []
            input.legacyFeeds[0].facts = []
            let result = try UsageProjection.calculate(input, stream: reader.selectionStream())
            XCTAssertEqual(result.days, expected.days)
            XCTAssertEqual(result.days.first?.tokens, 100)
            XCTAssertEqual(result.states, expected.states)
            let context = try UsageProjection.prepare(input, reader: reader)
            XCTAssertEqual(context.legacy[UPF.subject]?.history, "check_failed")
        }
    }
}

extension UsageBackgroundTests {
    func testCompletedCancelledReadsCanBeReused() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("CancelledCompleted")
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let aggregator = UsageDashboardAggregator(ledger: ledger, sessions: nil, structures: nil, activity: nil)
        let query = UsageDashboardQuery(range: .week, interval: .init(start: now.addingTimeInterval(-604800), end: now))
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = await aggregator.snapshot(query, now: now)
            _ = await aggregator.yearHeatmap(query, now: now)
        }.value
        let counts = await aggregator.cachedReadCounts
        XCTAssertEqual(counts, [2, 1])
    }

    func testAuthorityIgnoresForwardingProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mark = try await SyncStore(directory: root).usageSummaryReadMark()
        var old = AdoptedUsage.SelectionInput(input: UPF.input(devices: []), mark: mark,
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        old.input.reference.states = [.init(subject: UPF.subject, link: "bound", writers: [UPF.w1], requestDetail: "partial", forwardedThrough: 1)]
        var fresh = old
        fresh.input.reference.states[0].forwardedThrough = 2
        XCTAssertTrue(fresh.canCarry(old))
        fresh.input.reference.states[0].history = "withdrawn"
        XCTAssertFalse(fresh.canCarry(old))
    }

    func testPublishedFallbackForUndrainedPeer() {
        XCTAssertTrue(UsageAuthoritySnapshotError.revokedOwnerNotDrained(owner: UPF.macA, collection: "usage").allowsPublishedFallback)
        XCTAssertFalse(UsageAuthoritySnapshotError.notMember.allowsPublishedFallback)
    }

    @MainActor
    func testHiddenStaleSelectionAndWaitingIndicator() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope: Set<String> = [UPF.macA, UPF.macB]
        var hidden = AdoptedUsage(digest: "hidden", days: [], states: [], hidden: [UPF.macA])
        hidden.selection = .init(input: UPF.input(devices: []), mark: try await SyncStore(directory: root).usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let row = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day, tokens: 17)
        try hidden.selection?.cache.publish(.init(subjects: scope, days: [row], expired: [], expiredTools: [:],
            refreshAt: .now + .seconds(600), stale: true))
        hidden.refreshing = true
        let service = CostUsageService(homeDirectory: root.path, initialSnapshots: [:])
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        service.setRemoteSnapshots([:], contribution: hidden.contribution(now: now, calendar: .current), excluding: [])
        let result = try await service.selectedCosts(scope, adoption: hidden, now: now)
        XCTAssertNil(result)
        XCTAssertFalse(service.refreshingGroup)
    }

    func testSlowReadAdvancesThroughNumericGenerations() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("GenerationOverlap")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root.appendingPathComponent("sync"))
        let mark = try await store.usageSummaryReadMark()
        let scope: Set<String> = [UPF.w1, UPF.w2]
        var prior: AdoptedUsage.SelectionInput?
        var latest: Int64 = 0
        for generation in 1...40 {
            let input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)],
                writers: [UPF.w1: [UPF.event(UPF.w1, id: "test", t: UPF.now, tokens: Int64(generation), cost: 1)]])
            var source = AdoptedUsage.SelectionInput(input: input, mark: mark,
                local: .init(usageGeneration: String(generation), legacyGeneration: nil, retentionStart: nil, devices: [:]))
            if let prior {
                source.cache.inherit(prior.cache)
                source.cache.force()
                source.stream = SelectionStream { consume in
                    Thread.sleep(forTimeInterval: 0.3)
                    try SelectionStream.arrays(input).scan(consume)
                }
            }
            var adopted = AdoptedUsage(digest: String(generation), days: [], states: [])
            adopted.selection = source
            try await ledger.attachSyncedUsage(.init(url: await store.databaseURL, localDevice: UPF.macA,
                devices: scope, adopted: adopted, published: true, authoritative: true))
            let rows = try await UsageSelectionWorker.shared.rows(source, subjects: scope)
            latest = rows.days.first?.tokens ?? 0
            prior = source
            try await Task.sleep(for: .milliseconds(200))
        }
        print("Overlap generation 40 displayed", latest)
        XCTAssertGreaterThan(latest, 1)
        try await ledger.attachSyncedUsage(nil)
    }
}

extension UsageBackgroundTests {
    func testRetiredFlightCannotPublishEvenIfComputationIgnoresCancellation() async throws {
        let old = AdoptedUsage.ProjectionCache()
        let latest = AdoptedUsage.ProjectionCache()
        let subjects: Set<String> = [UPF.w1, UPF.w2]
        let row = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day, tokens: 10)
        try old.publish(.init(subjects: subjects, days: [row], expired: [], expiredTools: [:]))
        let started = expectation(description: "running")
        let stopped = expectation(description: "cancelled")
        old.launch(subjects) {
            started.fulfill()
            do { try await Task.sleep(for: .seconds(10)) }
            catch { stopped.fulfill() }
        }
        await fulfillment(of: [started], timeout: 2)
        latest.inherit(old)
        latest.cancel()
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertThrowsError(try old.publish(.init(subjects: subjects, days: [], expired: [], expiredTools: [:])))
        XCTAssertEqual(latest.lookup(subjects)?.days, [row])
        let restored = AdoptedUsage.ProjectionCache()
        restored.inherit(latest)
        XCTAssertNil(restored.lookup(subjects))
    }

    func testDuplicateAndMissingStreamDoNotPoisonCards() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let db = try await store.db()
        try SyncStore.prepareUsageIndex(db)
        try db.exec(SyncStore.legacyUsageIndexSchema)
        let fact = UPF.fact("duplicate", t: UPF.now - 3600, input: 42)
        let mark = try await store.usageSummaryReadMark()
        for copies in [0, 2] {
            for index in 0..<copies {
                try db.run("INSERT INTO usage_legacy_facts VALUES (?,?,?,?,'codex',?,?,?)",
                    [.text(UPF.macA), .bytes(Data([UInt8(index)])), .text(UPF.subject), .text(UPF.producer),
                     .int(fact.t - fact.t % 3600), .text(fact.lid), .bytes(try fact.json.encoded())])
            }
            let connection = try await store.openUsageReadConnection(disabled: { false })
            let reader = UsageAuthorityFactReader(connection: connection, owners: [UPF.macA])
            let input = UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: UPF.covered(tokens: 17)],
                feeds: [UPF.feed([], coverage: UPF.coverage([fact]))], subjects: [UPF.revision()])
            var source = AdoptedUsage.SelectionInput(input: input, mark: mark,
                local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
            source.stream = reader.selectionStream()
            let result = try await Task.detached { [source] in
                try source.projections(group: [UPF.macA, UPF.subject], cards: [UPF.macA])
            }.value
            XCTAssertEqual(result.count, 2)
            for value in result.values { XCTAssertEqual(value.days.map(\.tokens), [17]) }
            connection.close()
        }
    }
}

extension UsageBackgroundTests {
    func testManualExpediteIsConsumedByOneAdmittedFlight() async throws {
        let scope: Set<String> = [UPF.macA, UPF.macB]
        let old = AdoptedUsage.ProjectionCache()
        let next = AdoptedUsage.ProjectionCache()
        let result = AdoptedUsage.ProjectionCache.Rows(subjects: scope, days: [], expired: [], expiredTools: [:],
                                                       refreshAt: .now + .seconds(60))
        try old.publish(result)
        let current = AdoptedUsage.ProjectionCache()
        current.inherit(old)
        current.force()
        let entered = expectation(description: "running")
        let release = DispatchSemaphore(value: 0)
        let completed = expectation(description: "forwarded")
        current.launch(scope) {
            entered.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else { return }
            do { try current.publish(result) } catch { XCTFail("\(error)") }
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 2)
        next.inherit(current)
        release.signal()
        await fulfillment(of: [completed], timeout: 2)
        let row = try XCTUnwrap(next.lookup(scope))
        XCTAssertTrue(row.stale)
        XCTAssertFalse(row.expedited)
        XCTAssertEqual(row.refreshAt, result.refreshAt)
    }

    // AppKit is outside the test target. Check the wiring at its actual
    // lifecycle boundaries, including the retained-window close path.
    func testWorkbenchVisibilityOnlyChangesDemand() throws {
        let services = try appSource("Controllers/WorkbenchServices.swift")
        let body = try XCTUnwrap(services.components(separatedBy: "private func reconcileUsage() {").last?
            .components(separatedBy: "\n    }").first)
        XCTAssertFalse(body.contains(".stop()"))
        XCTAssertFalse(body.contains(".activate()"))
        XCTAssertTrue(services.contains("usageStatsStorage?.stop()"))
        let root = try appSource("Views/Workbench/WorkbenchRootView.swift")
        XCTAssertTrue(root.contains("model.activate()"))
        XCTAssertTrue(root.contains("model.stop()"))
    }

    func testPopoverDemandUsesPresentation() throws {
        let controller = try appSource("StatusItemController.swift")
        XCTAssertTrue(controller.contains("popoverPresentation.$isShown"))
        XCTAssertFalse(try appSource("Views/PopoverRoot.swift").contains("deviceSync.showUsage("))
    }

    func testPopoverRootDoesNotObserveCostService() throws {
        let root = try appSource("Views/PopoverRoot.swift").components(separatedBy: "var body: some View")[0]
        XCTAssertFalse(root.contains(": CostUsageService"))
    }

    func testFollowerDemandAndManualRefreshUseReadPermission() throws {
        let model = try appSource("Controllers/DeviceSyncModel.swift")
        XCTAssertTrue(model.contains("guard await engine.readsSharedUsage"))
        XCTAssertTrue(model.contains("let exclusive = await engine.readsSharedUsage"))
    }

    func testOverlayLeaveDiscardsPendingPair() throws {
        let model = try appSource("Controllers/DeviceSyncModel.swift")
        let leave = try XCTUnwrap(model.components(separatedBy: "case .leave:").last?
            .components(separatedBy: "usageChanged()").first)
        XCTAssertTrue(leave.contains("pendingUsageTotals = nil"))
        XCTAssertTrue(leave.contains("requestedSummary = .unavailable"))
    }

    func testManualUsageDoesNotSurviveFailedAttempt() throws {
        let model = try appSource("Controllers/DeviceSyncModel.swift")
        let attempt = try XCTUnwrap(model.components(separatedBy: "let ticket = manualUsage").last?
            .components(separatedBy: "try await usage.mergeVisibleUsage").first)
        XCTAssertTrue(attempt.contains("manualUsage = nil"))
    }

    private func appSource(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/VibeBarApp/" + name), encoding: .utf8)
    }
}

extension UsageBackgroundTests {
    func testManualSyncWaitsForBackgroundRefreshBeforeForcing() throws {
        let model = try appSource("Controllers/DeviceSyncModel.swift")
        let sync = try XCTUnwrap(model.components(separatedBy: "case .syncNow:").last?
            .components(separatedBy: "manualUsage = UUID()").first)
        XCTAssertFalse(sync.contains("await refreshTask?.value"))
        XCTAssertTrue(sync.contains("await completion.first"))
        XCTAssertTrue(sync.contains("try Task.checkCancellation()"))
        XCTAssertTrue(model.contains("refreshTask != nil || manualRefreshActive"))
        let entry = try XCTUnwrap(model.components(separatedBy: "func requestRefresh() {").last?
            .components(separatedBy: "if refreshTask != nil").first)
        XCTAssertTrue(entry.contains("!isLeaving"))
    }
}

extension UsageBackgroundTests {
    func testOverlayClampingLosesCorrectionsWithoutDuplicates() throws {
        func total(_ tokens: Int64) throws -> Int64 {
            let input = UPF.input(devices: [UPF.full(UPF.macA)],
                full: [UPF.macA: UPF.covered(tokens: tokens, micros: tokens)])
            let result = try UsageProjection.run(input).get()
            return try XCTUnwrap(result.days.first { $0.subject == nil }).micros
        }
        let before = try total(100)
        let corrected = try total(70)
        XCTAssertEqual(before + max(0, corrected - before) - corrected, 30)
    }

    func testOverlayFullProjectionAgreement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let mark = try await store.usageSummaryReadMark()
        let start = UPF.at("2026-12-19T23:00:00Z")
        var seed: UInt64 = 631
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 32) % UInt64(n))
        }
        var count = 0, rows = 0, different = 0
        let begin = ContinuousClock.now
        for trial in 0..<100 {
            var writers: [String: [UsageSummaryInput.Event]] = [:]
            for owner in [UPF.w1, UPF.w2] {
                var events: [UsageSummaryInput.Event] = []
                for i in 0..<80 where next(5) != 0 {
                    let t = start + Int64(next(200_000))
                    events.append(UPF.event(owner, id: "request-\(i)", t: t, tokens: Int64(1 + next(100)),
                        cost: Int64(next(50)), parser: Int64(next(4)), position: Int64(i), model: "m\(next(3))"))
                }
                writers[owner] = trial.isMultiple(of: 2) ? events : Array(events.reversed())
                count += events.count
            }
            let facts = (0..<20).map { UPF.fact("legacy-\($0)", t: start + Int64($0 * 60), input: 10) }
            let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1), UPF.writer(UPF.w2, zone: "Asia/Shanghai")],
                full: [UPF.macA: UPF.covered()], writers: writers, feeds: [UPF.feed(facts)], subjects: [UPF.revision()])
            let reference = try UsageProjection.run(input).get()
            var selection = AdoptedUsage.SelectionInput(input: input, mark: mark,
                local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
            selection.stream = .arrays(input)
            let local = try await UsageSelectionWorker.shared.localGroup(selection)
            XCTAssertTrue(local.days.contains { $0.subject == UPF.subject && $0.tokens > 0 })
            rows += local.days.count
            if local.days != reference.days || local.states != reference.states { different += 1 }
            XCTAssertEqual(local.summaryDigest, reference.summaryDigest)
        }
        print("FOLLOW_CHECK trials=100 events=\(count) rows=\(rows) mismatches=\(different) duration=\(begin.duration(to: .now))")
        XCTAssertEqual(different, 0)
    }

    func testOverlayGroupKeepsFrozenDayWhileSubsetExpires() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let day = "2024-01-01"
        let card = UsageSummaryDay(scope: "device", subject: UPF.w1, tool: .codex, day: day,
                                   micros: 10, tokens: 12, sources: ["writer_hour"], final: "frozen")
        var total = card
        total.scope = "group"
        total.subject = nil
        let input = UPF.input(devices: [UPF.writer(UPF.w1)], reference: .init(days: [card, total]))
        var source = AdoptedUsage.SelectionInput(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        source.stream = .arrays(input)
        let group = try await UsageSelectionWorker.shared.localGroup(source)
        XCTAssertEqual(group.days.first { $0.subject == nil }, total)
        let subset = try await UsageSelectionWorker.shared.rows(source, subjects: [UPF.w1])
        XCTAssertTrue(subset.expired.contains(day))
    }

    func testOverlayAuthorityDoesNotSurviveControlChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let first = try await store.usageSummaryReadMark()
        XCTAssertTrue(first.matchesUsageAuthority(first))
        try await store.db().run("INSERT INTO streams (collection,owner,state) VALUES (?,?,?)",
            [.text(SyncCollection.usageSummary), .text(UPF.macA), .text("conflict")])
        let changed = try await store.usageSummaryReadMark()
        XCTAssertFalse(first.matchesUsageAuthority(changed))
        let scan = SyncUsageSummary.ReadResult.Authorization(mark: first, closed: [])
        XCTAssertFalse(scan.matches(changed, grants: []))
        XCTAssertFalse(scan.matches(first, grants: ["withdrawn"]))
        let proof = AdoptedUsage.ReadAuthority(mark: first, devices: [:], closed: [])
        XCTAssertEqual(proof, .init(mark: first, devices: [:], closed: []))
        XCTAssertNotEqual(proof, .init(mark: first, devices: [:], closed: ["withdrawn"]))
        XCTAssertNotEqual(proof, .init(mark: changed, devices: [:], closed: []))
    }

    func testOverlayInvalidationCannotBecomeAppliedSharedTotals() {
        let waiting = AdoptedUsage(digest: "", days: [], states: [], status: .waitingForEvidence)
        let verified = AdoptedUsage(digest: "verified", days: [], states: [])
        XCTAssertFalse(DeviceSyncUsageService.canKeepAfterRace(waiting))
        XCTAssertFalse(DeviceSyncUsageService.canKeepAfterRace(nil))
        XCTAssertTrue(DeviceSyncUsageService.canKeepAfterRace(verified))
    }

    func testOverlayLocalVisibilityIsNotAuthorization() {
        var replay = AdoptedUsage(digest: "verified", days: [], states: [])
        replay.localProjection = true
        replay.sourceHidden = [UPF.subject]
        XCTAssertTrue(replay.hidden.isEmpty)
        XCTAssertEqual(replay.authorizationHidden, [UPF.subject])
        XCTAssertNotEqual(replay.authorizationHidden, [UPF.subject2])
    }

    func testOverlayAppliedBasisWaitsForCost() throws {
        var shared = SharedUsageState(available: true)
        shared.basis = .shared
        shared.asOf = Date(timeIntervalSince1970: 42)
        var local = SharedUsageState(available: true)
        local.fallbackReason = .newerUsage
        let pending = local.retainingAppliedView(shared)
        XCTAssertEqual(pending.basis, .shared)
        XCTAssertEqual(pending.asOf, shared.asOf)
        var cost = DeviceSyncCostContribution.empty
        cost.appliedFallback = .newerUsage
        let committed = pending.applying(cost)
        XCTAssertEqual(committed.basis, .local)
        XCTAssertEqual(committed.fallbackReason, .newerUsage)
    }

    func testOverlayAlternatingProgress() {
        var policy = UsageFollowPolicy()
        func sample(_ t: Int, _ a: Int64, _ b: Int64) -> SharedUsageState.Basis {
            policy.evaluate(device: "reader", following: true, now: .seconds(t),
                            lag: ["a": a, "b": b], status: .current, accepted: true).basis
        }
        XCTAssertEqual(sample(0, 1, 1), .shared)
        XCTAssertEqual(sample(1200, 1, 1), .local)
        XCTAssertEqual(sample(1201, 2, 1), .local)
        XCTAssertEqual(sample(1202, 2, 2), .local)
        XCTAssertEqual(sample(1261, 3, 2), .local)
        XCTAssertEqual(sample(1262, 3, 3), .shared)
    }

    func testFallbackPausedToggleResetsRecovery() {
        var policy = UsageFollowPolicy()
        func sample(_ time: Int?, _ following: Bool) -> SharedUsageState.Basis {
            policy.evaluate(device: "reader", following: following, now: time.map { .seconds($0) },
                lag: ["a": 1], status: .current, accepted: true).basis
        }
        XCTAssertEqual(sample(0, true), .shared)
        XCTAssertEqual(sample(1200, true), .local)
        XCTAssertEqual(sample(nil, false), .shared)
        XCTAssertEqual(sample(nil, true), .shared)
        XCTAssertEqual(sample(1201, true), .shared)
    }

    func testFallbackBadgeGrace() {
        for following in [true, false] {
            var policy = UsageFollowPolicy()
            func behind(_ time: Int, _ head: Int64) -> Bool {
                policy.evaluate(device: "d", following: following, now: .seconds(time),
                    lag: ["a": head], status: .current, accepted: true).behind
            }
            XCTAssertFalse(behind(0, 1))
            XCTAssertFalse(behind(599, 1))
            XCTAssertTrue(behind(600, 1))
            XCTAssertFalse(behind(601, 2))
        }
    }

    func testFallbackUnchangedCostDoesNotRestartAggregation() throws {
        let model = try appSource("Controllers/DeviceSyncModel.swift")
        XCTAssertFalse(model.contains("if cost != lastReportedCost || pendingUsageTotals != nil"))
    }

    func testOverlaySleepAndIndependentOwners() {
        var policy = UsageFollowPolicy()
        func sample(_ seconds: Int?, _ lag: [String: Int64]) -> SharedUsageState.Basis {
            policy.evaluate(device: "here", following: true, now: seconds.map { .seconds($0) },
                            lag: lag, status: .current, accepted: true).basis
        }
        XCTAssertEqual(sample(1, ["a": 1]), .shared)
        XCTAssertEqual(sample(nil, ["a": 1]), .shared)
        XCTAssertEqual(sample(2, ["a": 1]), .shared)
        XCTAssertEqual(sample(600, ["a": 1, "b": 2]), .shared)
        XCTAssertEqual(sample(1201, ["a": 1, "b": 3]), .local)
        XCTAssertEqual(sample(1202, ["a": 2, "b": 4]), .local)
        XCTAssertEqual(sample(1262, ["a": 3, "b": 5]), .shared)
        XCTAssertEqual(sample(2462, ["a": 3]), .local)
        XCTAssertEqual(sample(2463, ["a": 4]), .local)
        XCTAssertEqual(sample(2523, ["a": 4, "c": 0]), .shared)
        XCTAssertEqual(sample(2584, ["a": 4, "c": 0]), .shared)
    }
}

extension UsageBackgroundTests {
    func testFallbackIncludesNewLinuxSubjectInFilteredGroup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let facts = [UPF.fact("new", t: UPF.now - 7200, input: 19)]
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
            feeds: [UPF.feed(facts)], subjects: [UPF.revision()])
        var source = AdoptedUsage.SelectionInput(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        source.stream = .arrays(input)
        var preferences = DeviceSyncPreferences.default
        preferences.excludedCostDevices = [UPF.macB]
        let result = try await UsageSelectionWorker.shared.adopt(source, members: [UPF.macA, UPF.macB],
            digest: "old", states: [], days: [], hidden: [], status: .current, loss: nil,
            preferences: preferences, replay: true)
        XCTAssertEqual(result.group.first?.tokens, 19)
        XCTAssertEqual(result.devices[UPF.subject]?.first?.tokens, 19)
        preferences.excludedCostDevices.insert(UPF.subject)
        let filtered = try await UsageSelectionWorker.shared.adopt(source, members: [UPF.macA, UPF.macB],
            digest: "old", states: [], days: [], hidden: [], status: .current, loss: nil,
            preferences: preferences, replay: true)
        XCTAssertTrue(filtered.group.isEmpty)
    }

    func testFallbackFailureRestAndManualRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let source = AdoptedUsage.SelectionInput(input: UPF.input(devices: []),
            mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: "first", legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let queue = UsageFallbackReplay()
        let prior = AdoptedUsage(digest: "prior", days: [], states: [])
        func attempt(_ demand: Bool, force: Bool = false) async -> AdoptedUsage? {
            await queue.request(source: source, digest: "prior", hidden: [], excluded: [],
                previous: prior, demand: demand, force: force, notify: {}) {
                    throw UsageAuthoritySnapshotError.changing
                }
        }
        _ = await attempt(false)
        let idle = await queue.starts
        XCTAssertEqual(idle, 0)
        let start = ContinuousClock.now
        _ = await attempt(true)
        await queue.waitForCompletion()
        let waiting = await attempt(true)
        XCTAssertEqual(waiting?.digest, "prior")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(waiting?.refreshAt), start + .seconds(1))
        let count = await queue.starts
        XCTAssertEqual(count, 1)
        _ = await attempt(true, force: true)
        await queue.waitForCompletion()
        let forced = await queue.starts
        XCTAssertEqual(forced, 2)
    }
}

extension UsageBackgroundTests {
    func testStandardBuildOffersSharedTotalsWithoutTheTrialLabel() {
        XCTAssertTrue(UsageSummaryAvailability.production.available)
        XCTAssertFalse(UsageSummaryAvailability.closed.available)
        XCTAssertFalse(UsageSummaryAvailability.production.isTrial)
        XCTAssertEqual(UsageSummaryAvailability.production.versionSuffix, "")
        XCTAssertTrue(UsageSummaryAvailability.testing.available)
        XCTAssertFalse(UsageSummaryAvailability.testing.isTrial)
    }

    func testTrialReplayRestAndFollowUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let source = AdoptedUsage.SelectionInput(input: UPF.input(devices: []), mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        let queue = UsageFallbackReplay()
        let (gate, signal) = AsyncStream<Void>.makeStream()
        let prior = AdoptedUsage(digest: "A", days: [], states: [])
        func ask(_ digest: String, force: Bool = false) async -> AdoptedUsage? {
            await queue.request(source: source, digest: digest, hidden: [], excluded: [], previous: prior,
                                demand: true, force: force, notify: {}) {
                for await _ in gate {}
                return prior
            }
        }
        let running = await ask("A")
        XCTAssertNil(running?.refreshAt)
        var contribution = DeviceSyncCostContribution.empty
        contribution.adopted = running
        XCTAssertNil(contribution.nextSelectionRefresh)
        XCTAssertFalse(running?.awaitingFirstProjection ?? true)
        _ = await ask("A", force: true)
        _ = await ask("A", force: true)
        signal.finish()
        await queue.waitForCompletion()
        let forced = await queue.starts
        XCTAssertEqual(forced, 2)
        let deadline = await queue.retryAt
        _ = await ask("B")
        let after = await queue.retryAt
        XCTAssertNotNil(deadline)
        XCTAssertEqual(after, deadline)
        await queue.reset()
    }

    func testTrialRemovedImporterKeepsOtherHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let x = UPF.fact("x", t: UPF.now - 7200, input: 11)
        let y = UPF.fact("y", t: UPF.now - 7200, input: 17)
        let input = UPF.input(devices: [UPF.full(UPF.macA, revoked: true), UPF.full(UPF.macB)],
            feeds: [UPF.feed([x]), UPF.feed([y], importer: UPF.macB, subject: UPF.subject2, via: UPF.producer2)],
            subjects: [UPF.revision(), UPF.revision(owner: UPF.macB, producer: UPF.producer2)])
        var source = AdoptedUsage.SelectionInput(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        source.stream = .arrays(input)
        let published = try UsageProjection.run(input).get()
        XCTAssertEqual(published.days.filter { $0.subject == nil }.map(\.tokens), [28])
        let replay = try await UsageSelectionWorker.shared.adopt(source, members: [UPF.macA, UPF.macB],
            digest: "old", states: [], days: [], hidden: [], status: .current, loss: nil,
            preferences: .default, replay: true)
        XCTAssertEqual(replay.group.map(\.tokens), [28])
        XCTAssertEqual(replay.devices[UPF.subject]?.first?.tokens, 11)
        XCTAssertEqual(replay.devices[UPF.subject2]?.first?.tokens, 17)
    }
}
