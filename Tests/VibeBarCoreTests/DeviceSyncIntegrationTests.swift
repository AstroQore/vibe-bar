import CryptoKit
import Darwin
import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore

final class DeviceSyncTestVault: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]
    private var locked = false

    func setLocked(_ locked: Bool) { lock.withLock { self.locked = locked } }
    var accounts: Set<String> { lock.withLock { Set(entries.keys) } }

    var backend: SyncIdentityStore.Backend {
        .init(read: { [self] key in
            try lock.withLock {
                guard !locked, let bytes = entries[key] else { throw SyncProtocolError("keys_unavailable") }
                return bytes
            }
        }, write: { [self] key, value in
            try lock.withLock {
                guard !locked else { throw SyncProtocolError("keys_unavailable") }
                entries[key] = value
            }
        }, remove: { [self] key in
            try lock.withLock {
                guard !locked else { throw SyncProtocolError("keys_unavailable") }
                entries[key] = nil
            }
        })
    }
}

final class LocalDeviceSyncRelay {
    private let source: URL
    private let python: URL
    private let directory: URL
    private let admin = UUID().uuidString
    private var process: Process?
    private var exited = DispatchSemaphore(value: 0)
    private(set) var port = 0
    private(set) var workspace = ""

    init(root: URL) throws {
        guard let path = ProcessInfo.processInfo.environment["VIBEBAR_RELAY_SOURCE"], !path.isEmpty else {
            throw XCTSkip("Set VIBEBAR_RELAY_SOURCE to run the real loopback Relay")
        }
        source = URL(fileURLWithPath: path, isDirectory: true)
        python = ProcessInfo.processInfo.environment["VIBEBAR_RELAY_PYTHON"].map { URL(fileURLWithPath: $0) }
            ?? source.appendingPathComponent(".venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw SyncProtocolError("relay_python_unavailable")
        }
        directory = root.appendingPathComponent("relay", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("admin")
        try Data(admin.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    deinit { kill() }

    var origin: SyncRelayOrigin { get throws { try .init("http://127.0.0.1:\(port)", allowLoopback: true) } }

    func start() throws {
        let process = Process()
        process.executableURL = python
        process.currentDirectoryURL = directory
        process.environment = ["PYTHONPATH": source.appendingPathComponent("src").path,
                               "PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1"]
        process.arguments = ["-u", "-c", """
            import pathlib
            import sqlite3
            import sys
            from vibebar_relay.app import RelayHTTPServer
            from vibebar_relay.config import RelayIdentity
            from vibebar_relay.store import RelayStore
            store = RelayStore("relay.sqlite3")
            path = pathlib.Path("workspace")
            if not path.exists():
                path.write_text(store.create_workspace("Synthetic Device Sync"))
            # SQLite 3.51.0 and 3.51.1 can deadlock when the last connection of
            # a process closes while another one opens (fixed in 3.51.2). The
            # Relay opens one per request, so on those versions a request
            # hangs now and then. One connection held open keeps every close
            # from being the last.
            held = sqlite3.connect("relay.sqlite3")
            held.execute("SELECT COUNT(*) FROM sqlite_master").fetchone()
            identity = RelayIdentity("00000000-0000-4000-8000-000000000002", bytes(32), b"")
            with RelayHTTPServer(("127.0.0.1", int(sys.argv[1])), store, identity,
                                 pathlib.Path("admin").read_text()) as server:
                print(server.server_port, path.read_text(), flush=True)
                server.serve_forever()
            """, String(port)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        self.process = process
        self.exited = exited
        var readiness = Data()
        let clock = ContinuousClock()
        // A cold interpreter start (first import, no bytecode) can take
        // several seconds on a loaded machine.
        let deadline = clock.now.advanced(by: .seconds(15))
        while readiness.count < 128, !readiness.contains(0x0a), clock.now < deadline {
            var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, 100)
            if ready < 0 { break }
            if ready == 0 { continue }
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            readiness.append(chunk)
        }
        let ready = String(decoding: readiness, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard readiness.contains(0x0a), ready.count == 2, let port = Int(ready[0]) else {
            kill()
            throw SyncProtocolError("relay_start_failed")
        }
        self.port = port
        workspace = String(ready[1])
    }

    func kill() {
        guard let process else { return }
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        // `waitUntilExit` spins this thread's run loop, which on a
        // cooperative thread can miss the exit and wait for ever.
        _ = exited.wait(timeout: .now() + 10)
        self.process = nil
    }

    /// The loopback administration token, for a test double that stands in
    /// for the control plane.
    var adminToken: String { admin }

    /// One loopback administration request, e.g. suspending a workspace.
    func administer(_ path: String, body: SyncJSON) async throws -> (status: Int, body: SyncJSON?) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = try body.encoded()
        request.setValue("Bearer " + admin, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, try? SyncJSON.parse(data))
    }

    func setSuspended(_ suspended: Bool) async throws {
        let result = try await administer("/admin/v2/workspaces/\(workspace)/suspend",
                                          body: .object(["suspended": .bool(suspended)]))
        guard result.status == 200 else { throw SyncProtocolError("suspend_failed_\(result.status)") }
    }

    func provision(_ draft: SyncBootstrapDraft) async throws -> SyncFirstDeviceCredential {
        let client = try SyncRelayClient(origin: origin, attempts: 1)
        return try await client.provisionFirstDevice(workspace: workspace, draft: draft, adminBearer: admin,
                                                    device: UUID().uuidString.lowercased())
    }

}

private actor DeviceSyncInterruptedReceipt {
    private var armed = false
    private(set) var usageBodySizes: [Int] = []
    private let session = URLSession(configuration: .ephemeral)

    func arm() { armed = true }

    func send(_ request: URLRequest) async throws -> SyncRelayClient.Response {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SyncRelayError.invalidResponse }
        if request.url?.lastPathComponent == "commits", let body = request.httpBody,
           try SyncJSON.parse(body)["head"]?["collection"] == .string("usage") {
            usageBodySizes.append(body.count)
            if armed, (200..<300).contains(http.statusCode) {
                armed = false
                throw CancellationError()
            }
        }
        return .init(status: http.statusCode, body: data,
                     retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }
}

final class DeviceSyncIntegrationTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func engine(_ root: URL, _ name: String, vault: DeviceSyncTestVault, includeAmounts: Bool = false) -> DeviceSyncEngine {
        DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                         vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1,
                         quotaPublicationPolicy: { .init(includesAmounts: includeAmounts) })
    }

    private func usage(_ amount: Int64, part: Int = 0) -> SyncJSON {
        .object(["schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/2026-12-08T03/\(part)"),
                 "harness": .string("codex"), "hour": .string("2026-12-08T03:00:00Z"), "parser": .int(1), "via": .null,
                 "events": .array([.object(["id": .null, "t": .int(1_796_698_800), "m": .string("example"),
                     "s": .string("example-session"), "in": .int(amount), "out": .int(0),
                     "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])])])
    }

    private func heartbeat() -> SyncJSON {
        .object(["name": .string("Synthetic"), "platform": .string("macos"), "app_version": .string("0"),
                 "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)])
    }

    func testUsagePublicationAndQueriesThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()

        let devices = await first.devices()
        let firstDevice = try XCTUnwrap(devices.first(where: \.isLocal))
        let now = Date()
        let eventTime = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600 - 37)
        let firstHome = root.appendingPathComponent("first")
        let secondHome = root.appendingPathComponent("second")
        let firstLedger = try UsageEventLedger(url: VibeBarLocalStore.baseDirectory(homeDirectory: firstHome.path)
            .appendingPathComponent("usage_events.sqlite3"))
        let secondLedger = try UsageEventLedger(url: VibeBarLocalStore.baseDirectory(homeDirectory: secondHome.path)
            .appendingPathComponent("usage_events.sqlite3"))
        let a = DeviceSyncUsageService(ledger: firstLedger, engine: first, homeDirectory: firstHome.path, clock: { now })
        let b = DeviceSyncUsageService(ledger: secondLedger, engine: second, homeDirectory: secondHome.path, clock: { now })
        let filter = UsageQueryFilter(range: DateInterval(start: eventTime.addingTimeInterval(-1800), end: now))
        func batch(tokens: Int, revision: Int, reply: String = "example-reply", project: String = "/example/private/work") -> UsageEventFileBatch {
            let event = CostUsageScanCache.ParsedEvent(
                date: eventTime, model: "gpt-5", input: tokens, output: 4, cache: 0,
                sessionId: "example-session", harness: .codex, projectPath: project,
                reportedCostUSD: 0.012, nativeIdentity: UsageNativeIdentity("response", reply)
            )
            return UsageEventFileBatch(tool: .codex, filePath: root.appendingPathComponent("fixture.jsonl").path,
                                       mtime: now, size: Int64(revision), events: [.init(event: event, costMicros: 12_000)],
                                       usageParserVersion: revision)
        }
        try await firstLedger.ingest(batch(tokens: 11, revision: 2))
        try await a.publish()
        let receiptState = try await first.usagePublicationState()
        XCTAssertTrue(receiptState.complete)
        XCTAssertEqual(receiptState.receipts.keys.filter { $0.hasPrefix("-/") }.count, 1)
        try await a.publish()
        let unchanged = try await first.usagePublicationState()
        XCTAssertEqual(unchanged.receipts.mapValues(\.digest), receiptState.receipts.mapValues(\.digest))
        try await second.pull()
        try await b.mergeVisibleUsage()
        let aLocal = try await firstLedger.summary(filter)
        let bMerged = try await secondLedger.summary(filter)
        XCTAssertEqual(bMerged, aLocal)
        XCTAssertEqual(bMerged.costMicros, 12_000)
        var onlyA = filter
        onlyA.devices = .devices([firstDevice.id])
        var onlyLocal = filter
        onlyLocal.devices = .local
        let requests = try await secondLedger.requestPage(onlyA, pageSize: 5)
        XCTAssertEqual(requests.rows.first?.deviceID, firstDevice.id)
        XCTAssertEqual(requests.rows.first?.syncedProjectPath, "/example/private/work")
        let localBefore = try await secondLedger.summary(onlyLocal)
        XCTAssertEqual(localBefore.requests, 0)

        // Before this Mac has published, its local ledger supplies the live fallback.
        // Once both publish, the negotiated ranking is identical on both readers.
        try await secondLedger.ingest(batch(tokens: 11, revision: 2))
        try await b.mergeVisibleUsage()
        let copied = try await secondLedger.summary(filter)
        XCTAssertEqual(copied, aLocal)
        try await b.publish()
        try await first.pull()
        try await a.mergeVisibleUsage()
        try await second.pull()
        try await b.mergeVisibleUsage()
        let firstActivity = try await a.quotaForecastActivity()
        let secondActivity = try await b.quotaForecastActivity()
        XCTAssertEqual(firstActivity, secondActivity)
        XCTAssertEqual(firstActivity[.codex]?.heatmap?.totalTokens, Int(aLocal.realTotalTokens))
        XCTAssertEqual(firstActivity[.codex]?.dailyActivity.map(\.totalTokens), [Int(aLocal.realTotalTokens)])

        try await secondLedger.ingest(batch(tokens: 19, revision: 3))
        try await b.mergeVisibleUsage()
        let unpublished = try await secondLedger.summary(filter)
        let localCopy = try await secondLedger.summary(onlyLocal)
        XCTAssertEqual(unpublished.realTotalTokens, 15)
        XCTAssertEqual(localCopy.realTotalTokens, 23)
        try await b.publish()
        try await first.pull()
        try await second.pull()
        try await a.mergeVisibleUsage()
        try await b.mergeVisibleUsage()
        let winnerA = try await firstLedger.summary(filter)
        let winnerB = try await secondLedger.summary(filter)
        XCTAssertEqual(winnerA, winnerB)
        XCTAssertEqual(winnerA.realTotalTokens, 23)
        try await secondLedger.eraseAll()
        try await b.publish()

        try await firstLedger.ingest(batch(tokens: 31, revision: 3))
        try await a.publish(preferences: .init(excludedDirectories: ["/example/private"]))
        try await second.pull()
        try await b.mergeVisibleUsage()
        let updated = try await secondLedger.requestPage(onlyA, pageSize: 5)
        XCTAssertEqual(updated.rows.first?.totalTokens, 35)
        XCTAssertNil(updated.rows.first?.syncedProjectPath)
        try await a.publish(preferences: .init(syncUsage: false))
        try await second.pull()
        try await b.mergeVisibleUsage()
        let disabledUsage = try await secondLedger.summary(onlyA)
        XCTAssertEqual(disabledUsage.requests, 0)
        try await a.publish(preferences: .init(excludedDirectories: ["/example/private"]))
        try await firstLedger.rollupAndPrune(now: now.addingTimeInterval(32 * 86_400), retentionDays: 0)
        let detail = try await firstLedger.usageSyncPage(from: filter.range.start, to: filter.range.end, pageSize: 5)
        XCTAssertTrue(detail.events.isEmpty)
        try await a.publish(preferences: .default)
        try await second.pull()
        try await b.mergeVisibleUsage()
        let archive = try await secondLedger.requestPage(onlyA, pageSize: 5)
        XCTAssertEqual(archive.rows.first?.syncedProjectPath, "/example/private/work")
        XCTAssertEqual(archive.rows.first?.totalTokens, 35)
        let archiveDay = Calendar.current.startOfDay(for: eventTime)
        let archiveEnd = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: archiveDay))
        let archiveSummary = try await secondLedger.summary(.init(range: .init(start: archiveDay, end: archiveEnd),
                                                                devices: onlyA.devices))
        XCTAssertEqual(archiveSummary.realTotalTokens, 35)
        XCTAssertEqual(archiveSummary.costMicros, 12_000)
        try await a.publish(preferences: .init(excludedDirectories: ["/example/private"]))
        try await second.pull()
        try await b.mergeVisibleUsage()
        let privateArchive = try await secondLedger.requestPage(onlyA, pageSize: 5)
        XCTAssertNil(privateArchive.rows.first?.syncedProjectPath)
        XCTAssertEqual(privateArchive.rows.first?.totalTokens, 35)
        let record = try await first.usagePublicationState()
        let id = try XCTUnwrap(record.receipts.keys.first { $0.hasPrefix("-/") })
        let original = try await first.usageArchivedPart(id)?.payload
        let part = try XCTUnwrap(original)
        let invalid = try XCTUnwrap(part["events"]?.items?.first)
            .setting("id", .null)
            .setting("m", .string("/" + String(repeating: "x", count: 513)))
            .setting("in", .int(SyncJSON.limit))
        let valid = try XCTUnwrap(part["events"]?.items?.first)
        try await first.submit(collection: "usage", changes: [
            .init(identifier: id, payload: part.setting("events", .array([valid, invalid])))
        ])
        try await second.pull()
        try await b.mergeVisibleUsage()
        let sanitized = try await secondLedger.summary(onlyA)
        XCTAssertEqual(sanitized.requests, 1)
        XCTAssertEqual(sanitized.realTotalTokens, 35)
        await first.stop()
        try await second.pull()
        try await b.mergeVisibleUsage()
        let offline = try await secondLedger.summary(onlyA)
        XCTAssertEqual(offline.realTotalTokens, 35)
        try await second.revoke(device: firstDevice.id)
        try await second.pull()
        try await b.mergeVisibleUsage()
        let revoked = try await secondLedger.summary(onlyA)
        XCTAssertEqual(revoked, offline)
        await b.detach()
        let detached = try await secondLedger.summary(filter)
        XCTAssertEqual(detached, localBefore)
        await second.stop()
    }

    @MainActor
    func testAuthoritativeHistorySurvivesSyncAndMigratesLegacyPublication() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }

        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let now = today.addingTimeInterval(8 * 3600 + 60)
        let requestDate = now.addingTimeInterval(-120)
        let old = try XCTUnwrap(calendar.date(byAdding: .day, value: -180, to: today))
        let earlier = try XCTUnwrap(calendar.date(byAdding: .day, value: -260, to: today))
        let tools: [ToolType] = [.codex, .cursor]
        func prepare(_ name: String, engine: DeviceSyncEngine, parser: Int, localCost: Int64,
                     oldAmount: Double, oldTokens: Int, newAmount: Double, newTokens: Int, cursorAmount: Double,
                     cursorTokens: Int) async throws -> (UsageEventLedger, DeviceSyncUsageService, CostUsageService) {
            let home = root.appendingPathComponent(name)
            let ledger = try UsageEventLedger(url: home.appendingPathComponent("usage.sqlite"), timeZone: calendar.timeZone)
            let events: [PricedUsageEvent] = [
                .init(event: .init(date: old, model: "ledger-only", input: 1_000, output: 0, cache: 0,
                    harness: .codex, nativeIdentity: .init("response", name + "-folded")), costMicros: 1_000_000),
                .init(event: .init(date: requestDate, model: "shared-model", input: 100_000_000, output: 0, cache: 0,
                    harness: .codex, nativeIdentity: .init("response", "copied-response")), costMicros: localCost),
                .init(event: .init(date: requestDate, model: "unpriced-model", input: 9_000_000, output: 0, cache: 0,
                    harness: .codex, nativeIdentity: .init("response", name + "-unpriced")), costMicros: nil)
            ]
            try await ledger.ingest(.init(tool: .codex, filePath: home.appendingPathComponent("synthetic.jsonl").path,
                mtime: now, size: 1, events: events, usageParserVersion: parser))
            try await ledger.rollupAndPrune(now: now, retentionDays: 0)
            let history = CostHistoryStore(fileURL: home.appendingPathComponent("history.json"), timeZone: calendar.timeZone)
            await history.mergeSeries([.init(date: earlier, costUSD: oldAmount, totalTokens: oldTokens)],
                                      tool: .codex, retentionDays: 0)
            var live = RemoteCostSnapshotBuilder(tool: .codex, now: now, calendar: calendar)
            live.add(occurredAt: today, model: "shared-model", tokens: newTokens, costUSD: newAmount, requestCount: 1)
            let codex = await history.mergeAndAugment(live.snapshot(sourceCount: 1), retentionDays: 0)
            var cursor = RemoteCostSnapshotBuilder(tool: .cursor, now: now, calendar: calendar)
            cursor.add(occurredAt: today, model: "cursor-model", tokens: cursorTokens, costUSD: cursorAmount, requestCount: 1)
            let snapshots = [ToolType.codex: codex, .cursor: cursor.snapshot(sourceCount: 1)]
            return (ledger, .init(ledger: ledger, engine: engine, homeDirectory: home.path, clock: { now }),
                    CostUsageService(homeDirectory: home.path, initialSnapshots: snapshots))
        }
        let (ledgerA, usageA, costA) = try await prepare("first", engine: first, parser: 2, localCost: 700_000_000,
            oldAmount: 225_000, oldTokens: 165_000_000_000, newAmount: 25_000, newTokens: 35_000_000_000,
            cursorAmount: 6_000, cursorTokens: 5_000_000_000)
        let (ledgerB, usageB, costB) = try await prepare("second", engine: second, parser: 1, localCost: 1_000_000_000,
            oldAmount: 90_000, oldTokens: 45_000_000_000, newAmount: 10_000, newTokens: 5_000_000_000,
            cursorAmount: 5_000, cursorTokens: 4_000_000_000)
        let localA = costA.totals(of: tools)
        let localB = costB.totals(of: tools)
        let standaloneSnapshot = costA.snapshot(for: .codex)
        XCTAssertEqual(localA.allTimeCostUSD, 256_000)
        XCTAssertEqual(localA.allTimeTokens, 205_000_000_000)
        let aState = await first.devices()
        let bState = await second.devices()
        let idA = try XCTUnwrap(aState.first(where: \.isLocal)?.id)
        let idB = try XCTUnwrap(bState.first(where: \.isLocal)?.id)
        let window = try XCTUnwrap(calendar.date(byAdding: .day, value: -300, to: today))
        let filter = UsageQueryFilter(range: .init(start: window, end: now))
        let localLedger = try await ledgerA.summary(.init(range: filter.range, devices: .local))
        let ledgerTokens = try await ledgerA.tokenHeadlineTotals(tools: tools, now: now)
        XCTAssertNotEqual(ledgerTokens.allTimeTokens, Int64(localA.allTimeTokens))
        let standalone = costA.overviewTokenHeadline(tools: tools, localLedger: ledgerTokens,
            displayedTotals: localA, selectedRemote: .empty, thisMacOnly: false, now: now)
        XCTAssertEqual(standalone, UsageTokenHeadlineTotals.merging(
            localLedger: ledgerTokens, selectedRemote: .empty, mergedSnapshot: localA))
        XCTAssertEqual([standalone.allTimeTokens, standalone.todayTokens, standalone.yesterdayTokens,
                        standalone.last7DaysTokens, standalone.last30DaysTokens, standalone.peakDayTokens],
                       [109_001_000, 109_000_000, 0, 109_000_000, 109_000_000, 165_000_000_000])
        XCTAssertLessThan(localLedger.costMicros ?? 0, 2_000_000_000)
        XCTAssertEqual(localLedger.unpricedRequests, 1)

        try await usageA.publish()
        try await usageB.publish()
        try await second.pull()
        let oldRecords = try await second.visibleRecords(owner: idA, collection: "usage")
        XCTAssertTrue(oldRecords.contains { $0["kind"] == .string("usage_legacy") })
        let localInputA = try XCTUnwrap(costA.deviceSyncLocalCost())
        let localInputB = try XCTUnwrap(costB.deviceSyncLocalCost())
        // The previous release published the monetary day records, but not
        // the request-ledger token days. Upgrade the same verified records.
        try await first.submit(collection: "usage",
            changes: SyncCostAuthority.records(localInputA, calendar: calendar, now: now) + [SyncCostAuthority.coverage])
        try await second.submit(collection: "usage",
            changes: SyncCostAuthority.records(localInputB, calendar: calendar, now: now) + [SyncCostAuthority.coverage])
        try await first.pull()
        try await usageA.mergeVisibleUsage()
        let beforeTokenUpgrade = try await usageA.costContribution()
        XCTAssertNil(beforeTokenUpgrade.publishedTokenDays)
        XCTAssertEqual(beforeTokenUpgrade.publishedTotal?[.codex]?.allTimeCostUSD, 349_000)
        try await usageA.publish(localCost: localInputA)
        try await usageB.publish(localCost: localInputB)
        try await first.pull()
        try await second.pull()
        try await usageA.mergeVisibleUsage()
        try await usageB.mergeVisibleUsage()

        let migrated = try await second.visibleRecords(owner: idA, collection: "usage")
        XCTAssertTrue(migrated.contains { $0["kind"] == .string(SyncCostAuthority.coverageKind) })
        XCTAssertFalse(migrated.contains { $0["kind"] == .string("usage_legacy") })
        XCTAssertTrue(migrated.contains { $0["kind"] == .string(SyncTokenAuthority.coverageKind) })
        XCTAssertEqual(migrated.filter { $0["kind"] == .string(SyncCostAuthority.kind) }.count, 3)
        XCTAssertEqual(migrated.filter { $0["kind"] == .string(SyncTokenAuthority.kind) }.count, 2)
        let projectionA = try await usageA.costContribution()
        let projectionB = try await usageB.costContribution()
        costA.setRemoteSnapshots([:], synced: projectionA.snapshots, excluding: [], publishedTotal: projectionA.publishedTotal, publishedTokenDays: projectionA.publishedTokenDays)
        costB.setRemoteSnapshots([:], synced: projectionB.snapshots, excluding: [], publishedTotal: projectionB.publishedTotal, publishedTokenDays: projectionB.publishedTokenDays)
        let overviewA = costA.deviceSyncOverview(tools: tools, localDeviceID: idA)
        let overviewB = costB.deviceSyncOverview(tools: tools, localDeviceID: idB)
        XCTAssertEqual(overviewA.local, localA)
        XCTAssertEqual(overviewB.local, localB)
        XCTAssertEqual(overviewA.total, overviewB.total)
        let localAfter = costA.overviewTokenHeadline(tools: tools, localLedger: ledgerTokens,
            displayedTotals: try XCTUnwrap(overviewA.local), selectedRemote: .empty, thisMacOnly: true, now: now)
        XCTAssertEqual(localAfter, standalone)
        let localSnapshot = await costA.deviceScopedSnapshot(for: .codex, devices: .local, localID: idA)
        XCTAssertEqual(localSnapshot, standaloneSnapshot)
        XCTAssertEqual(costA.quotaActivitySnapshot(for: .codex), standaloneSnapshot)
        let headlineA = costA.overviewTokenHeadline(tools: tools, localLedger: ledgerTokens,
            displayedTotals: overviewA.total, selectedRemote: .empty, thisMacOnly: false, now: now)
        let ledgerBTokens = try await ledgerB.tokenHeadlineTotals(tools: tools, now: now)
        let headlineB = costB.overviewTokenHeadline(tools: tools, localLedger: ledgerBTokens,
            displayedTotals: overviewB.total, selectedRemote: .empty, thisMacOnly: false, now: now)
        XCTAssertEqual(headlineA, headlineB)
        XCTAssertEqual([headlineA.allTimeTokens, headlineA.todayTokens, headlineA.yesterdayTokens,
                        headlineA.last7DaysTokens, headlineA.last30DaysTokens, headlineA.peakDayTokens],
                       [118_002_000, 118_000_000, 0, 118_000_000, 118_000_000, 118_000_000])
        XCTAssertEqual(headlineA.peakDay, today)
        let total = overviewA.total
        XCTAssertEqual(total.allTimeCostUSD, localA.allTimeCostUSD + localB.allTimeCostUSD - 1_000 - 5_000)
        XCTAssertEqual(total.allTimeTokens, localA.allTimeTokens + localB.allTimeTokens - 100_000_000 - 4_000_000_000)
        XCTAssertEqual(total.todayCostUSD, 40_000)
        XCTAssertEqual(total.yesterdayCostUSD, 0)
        XCTAssertEqual(total.last7DaysCostUSD, 40_000)
        XCTAssertEqual(total.last30DaysCostUSD, 40_000)
        XCTAssertEqual(total.peakDayCostUSD, 315_000)
        XCTAssertEqual(total.peakDayTokens, 210_000_000_000)

        let aggregateA = try await ledgerA.summary(filter)
        let aggregateB = try await ledgerB.summary(filter)
        XCTAssertEqual(aggregateA, aggregateB)
        XCTAssertEqual(aggregateA.costMicros, 355_000_000_000)
        XCTAssertEqual(aggregateA.realTotalTokens, headlineA.allTimeTokens)
        XCTAssertEqual(aggregateA.unpricedRequests, 2)
        let stillLocal = try await ledgerA.summary(.init(range: filter.range, devices: .local))
        XCTAssertEqual(stillLocal, localLedger)
        let facts = try await ledgerA.dashboardFacts(filter)
        XCTAssertEqual(facts.days.reduce(0) { $0 + $1.costMicros }, aggregateA.costMicros)
        XCTAssertEqual(facts.days.reduce(0) { $0 + $1.tokens.total }, aggregateA.realTotalTokens)
        let perDeviceA = try await usageA.deviceTotals()
        let perDeviceB = try await usageB.deviceTotals()
        XCTAssertEqual(perDeviceA, perDeviceB)
        XCTAssertEqual(perDeviceA[idB]?.today.costMicros, 14_000_000_000)
        let cursor = await costA.deviceScopedSnapshot(for: .cursor, devices: .all, localID: idA, now: now)
        XCTAssertEqual(cursor?.allTimeCostUSD, 6_000)
        let history = await costA.deviceScopedHistory(for: .codex, timeframe: .all, devices: .all, localID: idA, now: now)
        XCTAssertEqual(history.days.reduce(0) { $0 + $1.costUSD }, 349_000)

        let preferences = DeviceSyncPreferences(excludedLegacyDevices: [idB])
        try await usageA.mergeVisibleUsage(preferences: preferences)
        try await usageB.mergeVisibleUsage(preferences: preferences)
        let filteredA = try await ledgerA.summary(filter)
        let filteredB = try await ledgerB.summary(filter)
        XCTAssertEqual(filteredA, filteredB)
        XCTAssertEqual(filteredA.costMicros, 265_000_000_000)
        XCTAssertEqual(filteredA.realTotalTokens, aggregateA.realTotalTokens - 1_000)
        await first.stop()
        await second.stop()
    }

    func testDeviceTotalsConvergeWithDifferentEstimatesAndFoldedHistory() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }

        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()

        let utc = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 86_400) * 86_400 + 8 * 3600 + 60)
        let recent = now.addingTimeInterval(-120)
        let old = now.addingTimeInterval(-45 * 86_400)
        func prepare(_ name: String, engine: DeviceSyncEngine, rate: Int64, oldCount: Int) async throws
            -> (UsageEventLedger, DeviceSyncUsageService) {
            let home = root.appendingPathComponent(name)
            let ledger = try UsageEventLedger(url: VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
                .appendingPathComponent("usage_events.sqlite3"), timeZone: utc)
            func event(_ time: Date, _ id: String, _ tokens: Int) -> PricedUsageEvent {
                .init(event: .init(date: time, model: "gpt-5", input: tokens, output: 0, cache: 0,
                                   harness: .codex, nativeIdentity: .init("response", id)),
                      costMicros: rate * Int64(tokens))
            }
            try await ledger.ingest(.init(tool: .codex, filePath: home.appendingPathComponent("fixture.jsonl").path,
                mtime: now, size: 1,
                events: [event(old, name + "-old", oldCount), event(recent, name + "-recent", 11)],
                usageParserVersion: 1))
            try await ledger.rollupAndPrune(now: now, retentionDays: 0)
            return (ledger, DeviceSyncUsageService(ledger: ledger, engine: engine, homeDirectory: home.path, clock: { now }))
        }
        let (firstLedger, a) = try await prepare("first", engine: first, rate: 1_000, oldCount: 70)
        let (secondLedger, b) = try await prepare("second", engine: second, rate: 2_000, oldCount: 210)
        try await a.publish()
        try await b.publish()
        try await first.pull()
        try await second.pull()
        try await a.mergeVisibleUsage()
        try await b.mergeVisibleUsage()

        let lastHour = UsageQueryFilter(range: .init(start: recent.addingTimeInterval(-600), end: now))
        let firstRecent = try await firstLedger.summary(lastHour)
        let secondRecent = try await secondLedger.summary(lastHour)
        XCTAssertEqual(firstRecent, secondRecent)
        XCTAssertEqual(firstRecent.costMicros, 33_000)
        XCTAssertEqual(firstRecent.realTotalTokens, 22)

        let lifetime = UsageQueryFilter(range: .init(start: old.addingTimeInterval(-86_400), end: now))
        let firstTotal = try await firstLedger.summary(lifetime)
        let secondTotal = try await secondLedger.summary(lifetime)
        XCTAssertEqual(firstTotal, secondTotal)
        XCTAssertEqual(firstTotal.costMicros, 523_000)
        XCTAssertEqual(firstTotal.realTotalTokens, 302)

        let firstCost = try await a.costContribution()
        let secondCost = try await b.costContribution()
        let aSnapshot = try XCTUnwrap(firstCost.publishedTotal?[.codex])
        let bSnapshot = try XCTUnwrap(secondCost.publishedTotal?[.codex])
        XCTAssertEqual(aSnapshot.dailyHistory, bSnapshot.dailyHistory)
        XCTAssertEqual(aSnapshot.allTimeCostUSD, 0.523, accuracy: 1e-9)
        XCTAssertEqual(aSnapshot.allTimeTokens, 302)
        XCTAssertEqual(aSnapshot.dailyHistory.map(\.totalTokens).max(), 280)
        XCTAssertEqual(try XCTUnwrap(aSnapshot.dailyHistory.map(\.costUSD).max()), 0.49, accuracy: 1e-9)
        let calendar = await firstLedger.usageCalendar()
        let firstOverview = CostAggregationCache(calendar: calendar)
        let secondOverview = CostAggregationCache(calendar: calendar)
        firstOverview.setSource(try XCTUnwrap(firstCost.publishedTotal))
        secondOverview.setSource(try XCTUnwrap(secondCost.publishedTotal))
        let headline = firstOverview.totals(of: [.codex], now: now)
        XCTAssertEqual(headline, secondOverview.totals(of: [.codex], now: now))
        XCTAssertEqual([headline.allTimeTokens, headline.peakDayTokens, headline.todayTokens, headline.yesterdayTokens,
                        headline.last7DaysTokens, headline.last30DaysTokens], [302, 280, 22, 0, 22, 22])
        for (actual, expected) in zip([headline.allTimeCostUSD, headline.peakDayCostUSD, headline.todayCostUSD,
                                      headline.yesterdayCostUSD, headline.last7DaysCostUSD, headline.last30DaysCostUSD],
                                     [0.523, 0.49, 0.033, 0, 0.033, 0.033]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9)
        }
        // These requests are today in UTC but yesterday for the UTC-8
        // viewer. Both owners use that viewer's calendar boundary.
        let otherZone = try XCTUnwrap(TimeZone(secondsFromGMT: -8 * 3600))
        let viewerLedger = try UsageEventLedger(url: root.appendingPathComponent("viewer.sqlite3"), timeZone: otherZone)
        let publishedScope = await firstLedger.publishedUsageScope()
        let scope = try XCTUnwrap(publishedScope)
        try await viewerLedger.attachSyncedUsage(scope)
        let viewerCalendar = await viewerLedger.usageCalendar()
        let viewerToday = viewerCalendar.startOfDay(for: now)
        let viewerYesterday = try XCTUnwrap(viewerCalendar.date(byAdding: .day, value: -1, to: viewerToday))
        let inYesterday = try await viewerLedger.summary(.init(range: .init(start: viewerYesterday, end: viewerToday)))
        let inToday = try await viewerLedger.summary(.init(range: .init(start: viewerToday, end: now)))
        XCTAssertEqual(inYesterday.realTotalTokens, 22)
        XCTAssertEqual(inToday.realTotalTokens, 0)
        let viewerTrend = try await viewerLedger.trend(.init(range: .init(start: viewerYesterday, end: now)), bucket: .day)
        XCTAssertEqual(viewerTrend.points.first?.freshInput, 22)
        let viewerCost = try await first.indexedCostContribution(now: now, calendar: viewerCalendar, scope: scope,
                                                                excludingMirrorsOf: [])
        XCTAssertEqual(viewerCost.publishedTotal?[.codex]?.todayTokens, 0)
        XCTAssertEqual(viewerCost.publishedTotal?[.codex]?.dailyHistory.first(where: {
            $0.date == viewerYesterday
        })?.totalTokens, 22)

        let firstDeviceTotals = try await a.deviceTotals()
        let secondDeviceTotals = try await b.deviceTotals()
        XCTAssertEqual(firstDeviceTotals, secondDeviceTotals)
        let firstFacts = try await firstLedger.dashboardFacts(lifetime)
        let secondFacts = try await secondLedger.dashboardFacts(lifetime)
        XCTAssertEqual(firstFacts.days.reduce(0) { $0 + $1.tokens.total }, firstTotal.realTotalTokens)
        XCTAssertEqual(secondFacts.days.reduce(0) { $0 + $1.costMicros }, 523_000)
        let firstLocal = try await firstLedger.summary(.init(range: lifetime.range, devices: .local))
        let secondLocal = try await secondLedger.summary(.init(range: lifetime.range, devices: .local))
        XCTAssertEqual(firstLocal.costMicros, 81_000)
        XCTAssertEqual(secondLocal.costMicros, 442_000)

        let firstDevices = await first.devices()
        let firstID = try XCTUnwrap(firstDevices.first(where: \.isLocal)?.id)
        let preferences = DeviceSyncPreferences(excludedLegacyDevices: [firstID])
        try await a.mergeVisibleUsage(preferences: preferences)
        try await b.mergeVisibleUsage(preferences: preferences)
        let aWithoutHistory = try await firstLedger.summary(lifetime)
        let bWithoutHistory = try await secondLedger.summary(lifetime)
        XCTAssertEqual(aWithoutHistory, bWithoutHistory)
        XCTAssertEqual(aWithoutHistory.realTotalTokens, 232)
        let filteredCost = try await a.costContribution()
        XCTAssertEqual(filteredCost.publishedTotal?[.codex]?.allTimeTokens, 232)

        let revised = CostUsageScanCache.ParsedEvent(date: recent, model: "gpt-5", input: 11,
            output: 0, cache: 0, harness: .codex, nativeIdentity: .init("response", "second-recent"))
        try await secondLedger.ingest(.init(tool: .codex,
            filePath: root.appendingPathComponent("second/fixture.jsonl").path,
            mtime: now.addingTimeInterval(1), size: 2, events: [.init(event: revised, costMicros: 33_000)],
            usageParserVersion: 1))
        try await b.publish()
        try await first.pull()
        try await second.pull()
        try await a.mergeVisibleUsage(preferences: preferences)
        try await b.mergeVisibleUsage(preferences: preferences)
        let repriceA = try await firstLedger.summary(lastHour)
        let repriceB = try await secondLedger.summary(lastHour)
        XCTAssertEqual(repriceA, repriceB)
        XCTAssertEqual(repriceA.costMicros, 44_000)

        let visible = try await second.visibleRecords(owner: firstID, collection: "usage")
        let hour = try XCTUnwrap(visible.first { $0["kind"] == .string("usage_hour") })
        let event = try XCTUnwrap(hour["events"]?.items?.first)
        let invalid = event.setting("est", .object(["revision": .string("fixture"),
                                                    "micros": .int(SyncUsage.maximumCost + 1)]))
        let hourID = try XCTUnwrap(hour["id"]?.text)
        try await first.submit(collection: "usage", changes: [
            .init(identifier: hourID, payload: hour.setting("events", .array([invalid])))
        ])
        try await first.pull()
        try await second.pull()
        try await a.mergeVisibleUsage(preferences: preferences)
        try await b.mergeVisibleUsage(preferences: preferences)
        let untrustedA = try await firstLedger.summary(lastHour)
        let untrustedB = try await secondLedger.summary(lastHour)
        XCTAssertEqual(untrustedA, untrustedB)
        XCTAssertEqual(untrustedA.realTotalTokens, 22)
        XCTAssertEqual(untrustedA.costMicros, 33_000)
        XCTAssertEqual(untrustedA.unpricedRequests, 1)
        let stillLocal = try await firstLedger.summary(.init(range: lastHour.range, devices: .local))
        XCTAssertEqual(stillLocal.costMicros, 11_000)
        await first.stop()
        await second.stop()
    }

    func testInterruptedMultipartUsageBackfillResumesWithoutGaps() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let receipt = DeviceSyncInterruptedReceipt()
        let firstVault = DeviceSyncTestVault()
        let home = root.appendingPathComponent("first")
        let firstStore = SyncStore(homeDirectory: home.path)
        let first = DeviceSyncEngine(store: firstStore, vault: SyncIdentityStore(backend: firstVault.backend),
                                     allowLoopback: true, attempts: 1, transport: { try await receipt.send($0) })
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let firstCredential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: firstCredential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        let ledger = try UsageEventLedger(url: root.appendingPathComponent("first.usage.sqlite"))
        let reader = try UsageEventLedger(url: root.appendingPathComponent("second.usage.sqlite"))
        let now = Date()
        let hour = (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600 - 3600
        let time = Date(timeIntervalSince1970: hour)
        let padding = String(repeating: "p", count: 1500)
        let events = (0..<1_800).map { offset in
            let event = CostUsageScanCache.ParsedEvent(
                date: time.addingTimeInterval(Double(offset)), model: "gpt-5", input: 5, output: 0, cache: 0,
                sessionId: "example-session", harness: .codex, projectPath: "/example/\(padding)/\(offset)",
                nativeIdentity: UsageNativeIdentity("response", "multipart-\(offset)")
            )
            return PricedUsageEvent(event: event, costMicros: nil)
        }
        try await ledger.ingest(.init(tool: .codex, filePath: root.appendingPathComponent("sample.jsonl").path,
                                     mtime: now, size: 1, events: events))
        let service = DeviceSyncUsageService(ledger: ledger, engine: first, homeDirectory: home.path, clock: { now })
        let peerService = DeviceSyncUsageService(ledger: reader, engine: second, homeDirectory: root.path, clock: { now })
        await receipt.arm()
        do {
            try await service.publish()
            XCTFail("Expected a lost receipt")
        } catch is CancellationError {}
        try await second.pull()
        try await peerService.mergeVisibleUsage()
        let range = UsageQueryFilter(range: DateInterval(start: time, end: now))
        let incomplete = try await reader.summary(range)
        XCTAssertEqual(incomplete.requests, 0)
        await first.stop()

        let restarted = DeviceSyncEngine(store: SyncStore(homeDirectory: home.path),
            vault: SyncIdentityStore(backend: firstVault.backend), allowLoopback: true, attempts: 1,
            transport: { try await receipt.send($0) })
        _ = try await restarted.start(automaticPull: false)
        let resumed = DeviceSyncUsageService(ledger: ledger, engine: restarted, homeDirectory: home.path, clock: { now })
        try await resumed.publish()
        let state = try await restarted.usagePublicationState()
        XCTAssertTrue(state.complete)
        XCTAssertGreaterThan(state.receipts.count, 2)
        try await second.pull()
        try await peerService.mergeVisibleUsage()
        let complete = try await reader.summary(range)
        XCTAssertEqual(complete.requests, events.count)
        XCTAssertEqual(complete.realTotalTokens, Int64(events.count * 5))
        let bodySizes = await receipt.usageBodySizes
        XCTAssertGreaterThanOrEqual(bodySizes.count, 3)
        XCTAssertTrue(bodySizes.allSatisfy { $0 <= 3 * 1024 * 1024 })
        await peerService.detach()
        await restarted.stop()
        await second.stop()
    }

    func testExistingGroupAddsCollectionsAndConvergesThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true,
                                  collections: ["device", "usage"])
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Second")
        let secondID = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()

        let original = await first.context?.pin?.latest
        XCTAssertEqual(Set(try XCTUnwrap(original).collections.keys), ["device", "usage"])
        async let extendingFirst: Void = first.ensureCollections(["quota", "session"])
        async let extendingSecond: Void = second.ensureCollections(["quota", "transcript", "request"])
        _ = try await (extendingFirst, extendingSecond)

        try await first.pull()
        try await second.pull()
        let after = await first.context?.pin?.latest
        let peerAfter = await second.context?.pin?.latest
        let upgraded = try XCTUnwrap(after)
        XCTAssertEqual(upgraded, peerAfter)
        XCTAssertEqual(upgraded.version, try XCTUnwrap(original).version + 2)
        XCTAssertEqual(upgraded.collections["usage"], original?.collections["usage"])
        XCTAssertEqual(upgraded.collections["device"], original?.collections["device"])
        let names: Set<String> = ["quota", "session", "transcript", "request"]
        for collection in names {
            XCTAssertEqual(upgraded.collections[collection]?.count, 1)
            XCTAssertEqual(upgraded.devices[secondID]?.grants[collection], .readWrite)
        }

        try await second.ensureCollections(names)
        let sameVersion = await second.context?.pin?.latest?.version
        XCTAssertEqual(sameVersion, upgraded.version)
        let future = SyncJSON.object(["kind": .string("quota_snapshot"), "schema": .int(1), "accounts": .array([])])
        try await second.submit(collection: "quota", changes: [.init(identifier: "quota", payload: future)])
        try await first.pull()
        let rows = try await first.visibleRecords(owner: secondID, collection: "quota")
        XCTAssertEqual(rows, [future])
        await first.stop()
        await second.stop()
    }

    func testViewerJoinsReadOnlyReadsQuotaAndCannotPublishThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let phone = DeviceSyncEngine(store: SyncStore(directory: root.appendingPathComponent("phone", isDirectory: true)),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                     allowLoopback: true, attempts: 1)
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        try await first.ensureCollections(["quota", "session", "transcript", "request"])
        let code = try await first.announcePairing()
        let check = try await phone.join(code: code, name: "Phone", role: .viewer)
        let request = try await first.pairingRequest(code: code)
        XCTAssertEqual(request.role, .viewer)
        XCTAssertEqual(request.kind, .source)
        let phoneID = try await first.approvePairing(code: code, matchingCheck: check)
        try await phone.completeJoin()

        let joined = await first.context?.pin?.latest
        let entry = try XCTUnwrap(joined?.devices[phoneID])
        XCTAssertEqual(entry.kind, .source)
        XCTAssertTrue(entry.isViewer)
        XCTAssertEqual(entry.grants, ["device": .readWrite, "request": .readWrite, "quota": .read, "usage": .read,
                                      "session": .read, "transcript": .read])
        let membership = await phone.membership()
        XCTAssertEqual(membership?.device, phoneID)
        XCTAssertEqual(membership?.isViewer, true)

        // A collection added later reaches the viewer with its read grant and key.
        try await first.ensureCollections([SyncQuotaForecast.collection, SyncLibraryRecords.collection])
        let later = await first.context?.pin?.latest
        let extended = try XCTUnwrap(later?.devices[phoneID])
        XCTAssertEqual(extended.grants[SyncQuotaForecast.collection], .read)
        XCTAssertNil(extended.grants[SyncLibraryRecords.collection])

        // A read-only entry that a build older than viewers left without a
        // collection it should read gets the grant and its key.
        let other = DeviceSyncEngine(store: SyncStore(directory: root.appendingPathComponent("tablet", isDirectory: true)),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                     allowLoopback: true, attempts: 1)
        let secondCode = try await first.announcePairing()
        let secondCheck = try await other.join(code: secondCode, name: "Tablet", kind: .source)
        let otherID = try await first.approvePairing(code: secondCode, matchingCheck: secondCheck,
                                                     sourceGrants: ["device": .readWrite, "usage": .read])
        try await other.completeJoin()
        let before = await first.context?.pin?.latest
        XCTAssertNil(before?.devices[otherID]?.grants["quota"])
        try await first.ensureCollections(["quota"])
        let repaired = await first.context?.pin?.latest
        XCTAssertEqual(repaired?.devices[otherID]?.grants["quota"], .read)
        XCTAssertEqual(repaired?.devices[otherID]?.grants["usage"], .read)
        try await other.pull()
        let otherKey = await other.collectionKey("quota")
        XCTAssertNotNil(otherKey)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let identity = AccountIdentity(id: "local", tool: .codex, accountId: "stable-example", source: .oauthCLI)
        let snapshot = AccountQuota(accountId: "local", tool: .codex, buckets: [
            .init(id: "five_hour", title: "5 Hours", shortLabel: "5 Hours", usedPercent: 37.5)
        ], plan: "Pro", queriedAt: now.addingTimeInterval(-20))
        try await DeviceSyncQuotaService(engine: first)
            .publish(local: [.init(identity: identity, snapshot: snapshot)], enabled: true, now: now)
        try await phone.pull()
        let viewer = SyncViewer(engine: phone, wallSeconds: { 1_800_000_000 })
        let accounts = try await viewer.quota()
        XCTAssertEqual(accounts.map(\.tool), [.codex])
        XCTAssertEqual(accounts.first?.buckets.map(\.usedPercent), [37.5])
        XCTAssertEqual(accounts.first?.plan, "Pro")
        XCTAssertEqual(accounts.first?.fetchedAt, now.addingTimeInterval(-20))

        do {
            try await phone.submit(collection: "quota", changes: [.init(identifier: "quota", payload: .object([:]))])
            XCTFail("a viewer published quota")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "write_grant")
        }
        try await viewer.announce(name: "Phone", appVersion: "1")
        try await first.pull()
        let listed = await first.devices().first { $0.id == phoneID }
        XCTAssertEqual(listed?.platform, "ios")
        XCTAssertEqual(listed?.name, "Phone")
        await first.stop()
        await phone.stop()
        await other.stop()
    }

    @MainActor
    func testViewerForecastMatchesAMacReadingTheSameAccountThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let switchedOff = ViewerSwitch()
        let phone = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("phone").path),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                     allowLoopback: true, attempts: 1, disabled: { switchedOff.isOn })
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        try await first.ensureCollections([SyncQuota.collection, SyncQuotaForecast.collection])
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Second")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        let phoneCode = try await first.announcePairing()
        let phoneCheck = try await phone.join(code: phoneCode, name: "Phone", role: .viewer)
        _ = try await first.approvePairing(code: phoneCode, matchingCheck: phoneCheck)
        try await phone.completeJoin()

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(2 * 86_400)
        let week = 7 * 86_400
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 55,
                                 resetAt: reset, rawWindowSeconds: week)
        let samples = [-10, -8, -6, -4, -2, 0].map { offset in
            let at = now.addingTimeInterval(Double(offset * 3_600 - 60))
            return FillTimelinePoint(accountId: "first-local", tool: .codex, bucketId: "weekly", slotStart: at,
                                     usedPercent: 55 + Double(offset) * 0.5, sampledAt: at, resetAt: reset,
                                     rawWindowSeconds: week)
        }
        let cycles = [1, 2].map { ago in
            let end = reset.addingTimeInterval(Double(-ago * week))
            let start = end.addingTimeInterval(Double(-week))
            return SubscriptionWindowSample(accountId: "first-local", tool: .codex, bucketId: "weekly",
                windowEnd: end.addingTimeInterval(60), windowStart: start, rawWindowSeconds: week,
                peakUsedPercent: 70, lastUsedPercent: 70, firstSeenAt: start, lastSeenAt: end,
                completedAt: end.addingTimeInterval(60))
        }
        let identity = AccountIdentity(id: "first-local", tool: .codex, accountId: "synthetic-portable-account",
                                       source: .oauthCLI)
        let published = DeviceSyncLocalQuota(
            identity: identity,
            snapshot: .init(accountId: "first-local", tool: .codex, buckets: [bucket], queriedAt: now.addingTimeInterval(-20)),
            evidence: ["weekly": .init(observations: samples, cycles: cycles)])
        let firstQuota = DeviceSyncQuotaService(engine: first)
        let oldChat = DeviceSyncLocalQuota(
            identity: .init(id: "web-chatgpt-chat", tool: .chatgptChat, source: .webCookie),
            snapshot: .init(accountId: "web-chatgpt-chat", tool: .chatgptChat, buckets:
                ["image_gen", "deep_research", "gpt6_pro_weekly", "sol_pro_daily", "pro_daily", "pro_weekly"].map {
                    QuotaBucket(id: $0, title: $0, shortLabel: $0, usedPercent: 93)
                }, queriedAt: now)
        )
        // Submit the older wire format directly. The current Mac publisher
        // would remove this entry before serialization.
        let epoch = Int64(now.timeIntervalSince1970)
        let collectionKey = await first.collectionKey(SyncQuota.collection)
        let scalar = try XCTUnwrap(collectionKey)
        let context = await first.context
        let device = try XCTUnwrap(context?.device)
        let chatEntry = try XCTUnwrap(SyncQuota.entry(oldChat, scalar: scalar, device: device, now: epoch))
        let codexEntry = try XCTUnwrap(SyncQuota.entry(published, scalar: scalar, device: device, now: epoch))
        let record = SyncQuota.Record(publishedAt: epoch, entries: [chatEntry, codexEntry])
        try await first.submit(collection: SyncQuota.collection, changes: [
            .init(identifier: SyncQuota.identifier, payload: record.wire)
        ])
        try await firstQuota.publishForecast(local: [published, oldChat], enabled: true, now: now)

        // A second Mac signed in to the same account, with an older reading
        // and no history of its own, shows the first Mac's snapshot and lane.
        try await second.pull()
        var older = bucket
        older.usedPercent = 40
        let reading = DeviceSyncLocalQuota(
            identity: .init(id: "second-local", tool: .codex, accountId: "synthetic-portable-account", source: .oauthCLI),
            snapshot: .init(accountId: "second-local", tool: .codex, buckets: [older], queriedAt: now.addingTimeInterval(-600)))
        let selection = try await DeviceSyncQuotaService(engine: second).read(local: [reading], enabled: true, now: now)
        // The peer published Codex, so its record cannot authorize Claude.
        XCTAssertNil(selection.capacitySources(for: .init(accountId: "unknown-claude", tool: .claude,
                                                          buckets: [bucket], queriedAt: now)))
        XCTAssertNotNil(selection.sharedSnapshots["second-local"])
        XCTAssertTrue(selection.remoteOnly.isEmpty)
        let service = try makeQuotaService(adapters: [:], mockProvider: { false }, homeDirectory: root)
        service.applyDeviceSyncQuota(selection)
        let expected = service.paceForecast(accountId: "second-local", bucket: older, now: now)

        try await phone.pull()
        let viewer = SyncViewer(engine: phone, wallSeconds: { 1_800_000_000 })
        let accounts = try await viewer.quota()
        XCTAssertEqual(accounts.map(\.tool), [.codex])
        let account = try XCTUnwrap(accounts.first)
        let shown = try await viewer.quotaForecast(account: account, bucket: try XCTUnwrap(account.buckets.first))
        XCTAssertNotNil(shown.forecast)
        XCTAssertEqual(shown.forecast, expected)
        XCTAssertEqual(shown.evidence.observations.count, 6)
        XCTAssertEqual(shown.evidence.cycles.count, 2)
        let lanes = try await viewer.quotaForecastLanes()
        XCTAssertEqual(lanes.laneCount, 1)

        // The host's switch turns this read off like every other viewer
        // read, without serving or replacing the cached lanes.
        switchedOff.set(true)
        let off = try await viewer.quotaForecastLanes()
        XCTAssertEqual(off, .empty)
        let offQuota = try await viewer.quota()
        XCTAssertEqual(offQuota, [])
        let offForecast = try await viewer.quotaForecast(account: account, bucket: try XCTUnwrap(account.buckets.first))
        XCTAssertEqual(offForecast.evidence.observations.count, 0)
        switchedOff.set(false)
        let on = try await viewer.quotaForecastLanes()
        XCTAssertEqual(on, lanes)
        await first.stop()
        await second.stop()
        await phone.stop()
    }

    func testQuotaLatestAccountPrivacyThrottleAndDisableThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Second")
        let secondID = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        try await first.ensureCollections(["quota"])
        try await second.pull()
        let firstQuota = DeviceSyncQuotaService(engine: first)
        let secondQuota = DeviceSyncQuotaService(engine: second)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func quota(_ localID: String, _ stableID: String?, _ percent: Double, at elapsed: Double) -> DeviceSyncLocalQuota {
            let identity = AccountIdentity(id: localID, tool: .codex, accountId: stableID, source: .oauthCLI)
            let snapshot = AccountQuota(accountId: localID, tool: .codex, buckets: [
                .init(id: "five_hour", title: "5 Hours", shortLabel: "5 Hours", usedPercent: percent),
                .init(id: "bad", title: "test@example.invalid", shortLabel: "Hidden", usedPercent: 1)
            ], plan: "Pro", queriedAt: now.addingTimeInterval(elapsed))
            return .init(identity: identity, snapshot: snapshot)
        }
        let local = quota("local", "stable-example", 10, at: -20)
        let peer = quota("peer", "stable-example", 20, at: -10)
        let different = quota("other", "other-example", 40, at: -5)
        let unknown = quota("generic", nil, 60, at: -5)
        try await firstQuota.publish(local: [local, unknown], enabled: true, now: now)
        try await secondQuota.publish(local: [peer, different, unknown], enabled: true, now: now)
        try await first.pull()

        let firstRead = try await firstQuota.read(local: [local, unknown], enabled: true, now: now)
        let selected = try XCTUnwrap(firstRead.preferredRemoteByLocalAccountID["local"])
        XCTAssertEqual(selected.buckets.map(\.usedPercent), [20])
        XCTAssertEqual(selected.source.deviceID, secondID)
        XCTAssertEqual(selected.fetchedAt, now.addingTimeInterval(-10))
        XCTAssertEqual(firstRead.remoteOnly.map(\.buckets).flatMap { $0 }.compactMap(\.usedPercent).sorted(), [40, 60])
        let published = try await first.visibleRecords(owner: secondID, collection: "quota")
        let payload = String(decoding: try XCTUnwrap(published.first).encoded(), as: UTF8.self)
        for hidden in ["stable-example", "other-example", "test@example.invalid"] {
            XCTAssertFalse(payload.contains(hidden))
        }

        let changed = quota("peer", "stable-example", 35, at: 15)
        let later = now.addingTimeInterval(15)
        try await secondQuota.publish(local: [changed, different, unknown], enabled: true, now: later)
        try await first.pull()
        let throttled = try await firstQuota.read(local: [local], enabled: true, now: later)
        XCTAssertEqual(throttled.preferredRemoteByLocalAccountID["local"]?.buckets.first?.usedPercent, 20)
        let afterThrottle = now.addingTimeInterval(61)
        try await secondQuota.publish(local: [changed, different, unknown], enabled: true, now: afterThrottle)
        try await first.pull()
        let updated = try await firstQuota.read(local: [local], enabled: true, now: afterThrottle)
        XCTAssertEqual(updated.preferredRemoteByLocalAccountID["local"]?.buckets.first?.usedPercent, 35)
        let extensionRange = DeviceSyncRange(rawValue: "example-extension")
        var preferences = DeviceSyncPreferences.default
        preferences.setEnabled(true, for: extensionRange)
        let status = try await first.rangeStatus(preferences: preferences, registered: [extensionRange])
        XCTAssertEqual(status[extensionRange]?.enabled, true)
        XCTAssertNotNil(status[.quota]?.lastPublishedAt)
        XCTAssertNotNil(status[.quota]?.lastReceivedAt)
        XCTAssertEqual(status[.quota]?.records, 1)
        XCTAssertGreaterThan(status[.quota]?.bytes ?? 0, 0)
        XCTAssertEqual(status[.transcripts]?.enabled, false)

        try await secondQuota.publish(local: [], enabled: false, now: afterThrottle)
        try await first.pull()
        let deleted = try await firstQuota.read(local: [local], enabled: true, now: afterThrottle)
        XCTAssertTrue(deleted.remoteOnly.isEmpty)
        XCTAssertTrue(deleted.preferredRemoteByLocalAccountID.isEmpty)
        await first.stop()
        await second.stop()
    }


    func testQuotaOverflowPublishesLatestAccountsAndDropsExcludedPool() async throws {
        try await withQuotaPeers { writer, _, _ in
            let now: Int64 = 1_800_000_000
            let local = (0...256).map { index -> DeviceSyncLocalQuota in
                let id = "fixture-\(index)"
                return .init(identity: .init(id: id, tool: .claude, accountId: id, source: .oauthCLI),
                             snapshot: .init(accountId: id, tool: .claude, buckets: [
                                .init(id: "weekly", title: "Weekly", shortLabel: "W", usedPercent: 20)
                             ], queriedAt: Date(timeIntervalSince1970: Double(now - Int64(index)))))
            }
            let pool = DeviceSyncQuotaSharedPool(name: nil, row: .init(accountID: "fixture-256", bucket: "weekly"),
                                                 members: [.init(accountID: "fixture-0")])
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [local[0], local[256]], enabled: true, sharedPool: pool,
                                      now: Date(timeIntervalSince1970: Double(now)))
            let first = try await writer.publishedRecords(collection: "quota")
            XCTAssertNotNil(first.first?["shared_pool"])
            try await service.publish(local: Array(local.reversed()), enabled: true, sharedPool: pool,
                                      now: Date(timeIntervalSince1970: Double(now + 61)))
            let records = try await writer.publishedRecords(collection: "quota")
            let snapshot = try XCTUnwrap(records.first)
            let entries = try XCTUnwrap(snapshot["accounts"]?.items)
            XCTAssertEqual(entries.compactMap { $0["fetched_at"]?.number }.sorted(), Array((now - 255)...now))
            XCTAssertNil(snapshot["shared_pool"])
        }
    }

    func testQuotaMoneyBecomesAdmissibleOnUnchangedHead() async throws {
        try await withQuotaPeers(includeAmounts: true) { writer, reader, _ in
            let now: Int64 = 1_800_000_000
            let money = try XCTUnwrap(SyncQuotaMoney(unit: "USD", limitMicros: 100, remainingMicros: 80, observedAt: now + 305))
            let bucket = DeviceSyncQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "W", usedPercent: 20, money: money)
            let entry = SyncQuota.Entry(tool: .claude, accountHash: String(repeating: "A", count: 43),
                                        fetchedAt: now, plan: nil, buckets: [bucket])
            let payload = SyncQuota.Record(publishedAt: now + 5, entries: [entry]).wire
            try await writer.submit(collection: "quota", changes: [.init(identifier: "quota", payload: payload)])
            try await reader.pull()
            let service = DeviceSyncQuotaService(engine: reader)
            for (offset, expected) in [(0.0, nil), (4.0, nil), (5.0, money), (0.0, nil)] {
                let result = try await service.read(local: [], enabled: true, now: Date(timeIntervalSince1970: Double(now) + offset))
                XCTAssertEqual(result.remoteOnly.count, 1)
                XCTAssertEqual(result.remoteOnly.first?.buckets.first?.money, expected)
            }
        }
    }

    func testQuotaReadExpiresWithinSameDayAndStillMatchesHiddenLocalIdentity() async throws {
        try await withQuotaPeers { writer, reader, _ in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let observed = now.addingTimeInterval(-Double(SyncQuota.longestPublishedAge))
            let id = "synthetic-shared"
            let local = DeviceSyncLocalQuota(
                identity: .init(id: id, tool: .codex, accountId: "synthetic-stable", source: .oauthCLI),
                snapshot: .init(accountId: id, tool: .codex, buckets: [
                    .init(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)
                ], queriedAt: observed))
            try await DeviceSyncQuotaService(engine: writer).publish(local: [local], enabled: true, now: now)
            try await reader.pull()
            let service = DeviceSyncQuotaService(engine: reader)
            let matching = [DeviceSyncLocalQuota(identity: local.identity, snapshot: nil,
                                                 isPublishableAccount: false)]
            let before = try await service.read(local: matching, enabled: true, now: now)
            XCTAssertEqual(before.preferredRemoteByLocalAccountID[id]?.fetchedAt, observed)
            XCTAssertTrue(before.remoteOnly.isEmpty)
            let after = try await service.read(local: matching, enabled: true, now: now.addingTimeInterval(1))
            XCTAssertTrue(after.sharedSnapshots.isEmpty)
            XCTAssertTrue(after.preferredRemoteByLocalAccountID.isEmpty)
            XCTAssertTrue(after.remoteOnly.isEmpty)
        }
    }

    func testUnifiedGrokPoolSurvivesImmediateCursorWithdrawal() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let service = DeviceSyncQuotaService(engine: writer)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let grok = AccountIdentity(id: "grok-example", tool: .grok, source: .oauthCLI)
            let cursor = AccountIdentity(id: "misc-cursor", tool: .cursor, source: .browserCookie)
            let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)
            var grokQuota = AccountQuota(accountId: grok.id, tool: .grok, buckets: [bucket], queriedAt: now)
            grokQuota.xSubscription = true
            let cursorQuota = AccountQuota(accountId: cursor.id, tool: .cursor, buckets: [bucket], queriedAt: now)
            let decision = try XCTUnwrap(DeviceSyncQuotaSharedPool.spaceXAI(
                grok: (grok.id, grokQuota, false), cursor: (cursor.id, cursorQuota, false, true)))
            let grokLocal = DeviceSyncLocalQuota(identity: grok, snapshot: grokQuota)
            let cursorLocal = DeviceSyncLocalQuota(identity: cursor, snapshot: cursorQuota)
            // Simulate an older writer that still sent Cursor beside an already unified Grok pool.
            try await service.publish(local: [grokLocal, cursorLocal], enabled: true, sharedPool: decision, now: now)
            let beforeRows = try await writer.publishedRecords(collection: SyncQuota.collection)
            let before = try XCTUnwrap(SyncQuota.Record(try XCTUnwrap(beforeRows.first), now: Int64(now.timeIntervalSince1970)))
            XCTAssertEqual(before.sharedPool?.members.map(\.tool), [.cursor])
            let eligible = QuotaAccountPolicy.publishableAccountIDs([grok, cursor], settings: .default, grok: grokQuota)
            let local = [grokLocal, cursorLocal].map { $0.withPublicationEligibility(eligible.contains($0.identity.id)) }
            let later = now.addingTimeInterval(1)
            try await service.publish(local: local, enabled: true, sharedPool: decision, now: later)
            try await reader.pull()
            let rows = try await reader.visibleRecords(owner: writerID, collection: SyncQuota.collection)
            let record = try XCTUnwrap(SyncQuota.Record(try XCTUnwrap(rows.first), now: Int64(later.timeIntervalSince1970)))
            XCTAssertEqual(record.entries.map(\.tool), [.grok])
            XCTAssertEqual(record.sharedPool?.name, SyncQuotaSharedPool.xSubscriptionName)
            XCTAssertEqual(record.sharedPool?.row.tool, .grok)
            XCTAssertEqual(record.sharedPool?.members, [])
        }
    }

    func testCapturedAppInputSwapsCursorForFirstUnifiedGrokAndThenStopsWriting() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let service = DeviceSyncQuotaService(engine: writer)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let cursor = AccountIdentity(id: "misc-cursor", tool: .cursor, source: .browserCookie)
            let grok = AccountIdentity(id: "synthetic-grok", tool: .grok, source: .oauthCLI)
            let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)
            let old = DeviceSyncLocalQuota(identity: cursor,
                snapshot: .init(accountId: cursor.id, tool: .cursor, buckets: [bucket], queriedAt: now))
            try await service.publish(local: [old], enabled: true, now: now)
            let later = now.addingTimeInterval(1)
            var snapshot = AccountQuota(accountId: grok.id, tool: .grok, buckets: [bucket], queriedAt: later)
            snapshot.xSubscription = true
            let unified = DeviceSyncLocalQuota(identity: grok, snapshot: snapshot)
            // The same input builder AppEnvironment invokes before the asynchronous read.
            var appAccounts = [old, unified]
            let input = DeviceSyncQuotaInput(accounts: appAccounts)
            _ = try await service.read(local: input.accounts, enabled: true, now: later)
            appAccounts = []
            XCTAssertNil(DeviceSyncQuotaInput(accounts: appAccounts).sharedPool)
            try await service.publish(local: input.accounts, enabled: true, sharedPool: input.sharedPool, now: later)
            let head = try await writer.store.writerHeads()[SyncQuota.collection]
            for seconds in [2.0, 61.0, 122.0] {
                try await service.publish(local: input.accounts, enabled: true, sharedPool: input.sharedPool,
                                          now: now.addingTimeInterval(seconds))
                let unchanged = try await writer.store.writerHeads()[SyncQuota.collection]
                XCTAssertEqual(unchanged, head)
            }
            try await reader.pull()
            let rows = try await reader.visibleRecords(owner: writerID, collection: SyncQuota.collection)
            let record = try XCTUnwrap(SyncQuota.Record(try XCTUnwrap(rows.first), now: Int64(later.timeIntervalSince1970)))
            XCTAssertEqual(record.entries.map(\.tool), [.grok])
            XCTAssertEqual(record.sharedPool?.name, SyncQuotaSharedPool.xSubscriptionName)
        }
    }

    func testKnownNonUnifiedGrokClearsPriorSharedPool() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            func reading(_ tool: ToolType, id: String, at date: Date, unified: Bool) -> DeviceSyncLocalQuota {
                var quota = AccountQuota(accountId: id, tool: tool, buckets: [
                    .init(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)
                ], queriedAt: date)
                quota.xSubscription = unified
                return .init(identity: .init(id: id, tool: tool, source: .oauthCLI), snapshot: quota)
            }
            let initial = reading(.grok, id: "grok", at: now, unified: true)
            let pool = DeviceSyncQuotaSharedPool.spaceXAI(grok: ("grok", initial.snapshot, false), cursor: nil)
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [initial], enabled: true, sharedPool: pool, now: now)
            let later = now.addingTimeInterval(1)
            let legacy = reading(.grok, id: "grok", at: later, unified: false)
            try await service.publish(local: [legacy], enabled: true, now: later)
            try await reader.pull()
            let rows = try await reader.visibleRecords(owner: writerID, collection: SyncQuota.collection)
            let record = try XCTUnwrap(SyncQuota.Record(try XCTUnwrap(rows.first), now: Int64(later.timeIntervalSince1970)))
            XCTAssertEqual(record.entries.map(\.tool), [.grok])
            XCTAssertNil(record.sharedPool)
            XCTAssertEqual(record.entries.first?.fetchedAt, Int64(later.timeIntervalSince1970))
        }
    }

    func testMissingLocalAccountWithdrawsAndReappearingAccountPublishesAgain() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let service = DeviceSyncQuotaService(engine: writer)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "synthetic-local", tool: .codex, accountId: "synthetic-stable", source: .oauthCLI)
            let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)
            let before = DeviceSyncLocalQuota(identity: identity,
                snapshot: .init(accountId: identity.id, tool: identity.tool, buckets: [bucket], queriedAt: now))
            try await service.publish(local: [before], enabled: true, now: now)
            try await reader.pull()
            let published = try await reader.visibleRecords(owner: writerID, collection: SyncQuota.collection)
            XCTAssertEqual(published.count, 1)
            try await service.publish(local: [], enabled: true, now: now.addingTimeInterval(1))
            try await reader.pull()
            let withdrawn = try await reader.visibleRecords(owner: writerID, collection: SyncQuota.collection)
            XCTAssertTrue(withdrawn.isEmpty)
            try await service.publish(local: [before], enabled: true, now: now.addingTimeInterval(2))
            try await reader.pull()
            let recovered = try await reader.visibleRecords(owner: writerID, collection: SyncQuota.collection)
            XCTAssertEqual(recovered.first?["accounts"], published.first?["accounts"])
            XCTAssertEqual(recovered.count, 1)
        }
    }

    func testUnconfiguredPolledCursorAndMiscStillPublishWithPairedPercentage() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let reset = now.addingTimeInterval(3_600)
            func reading(_ tool: ToolType, _ id: String, _ bucket: String, _ percent: Double) -> DeviceSyncLocalQuota {
                let identity = AccountIdentity(id: id, tool: tool, source: .notConfigured)
                return .init(identity: identity, snapshot: .init(accountId: id, tool: tool, buckets: [
                    .init(id: bucket, title: "Weekly", shortLabel: "Weekly", usedPercent: percent, resetAt: reset)
                ], queriedAt: now))
            }
            var settings = AppSettings.default
            settings.miscProviderInstances = [.init(id: "sample", tool: .vercelTokenPass)]
            let input = DeviceSyncQuotaInput(accounts: [
                reading(.grok, "grok", "weekly", 10),
                reading(.cursor, "misc-cursor", "grok_bot_weekly", 23),
                reading(.vercelTokenPass, "misc-sample", "weekly", 34)
            ], settings: settings)
            try await DeviceSyncQuotaService(engine: writer).publish(
                local: input.accounts, enabled: true, sharedPool: input.sharedPool, now: now)
            try await reader.pull()
            let record = try await self.reviewQuotaRecord(reader, writerID, now)
            XCTAssertEqual(Set(record.entries.map(\.tool)), [.grok, .cursor, .vercelTokenPass])
            XCTAssertEqual(record.sharedPool?.percentFrom?.tool, .cursor)
            XCTAssertEqual(record.entries.first { $0.tool == .cursor }?.buckets.first?.usedPercent, 23)
        }
    }

    func testUnconfiguredFailedCursorKeepsItsBucketOutsideTheSharedPool() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let reset = now.addingTimeInterval(3_600)
            let grok = AccountIdentity(id: "synthetic-grok", tool: .grok, source: .oauthCLI)
            let cursor = AccountIdentity(id: "misc-cursor", tool: .cursor, source: .notConfigured)
            var grokReading = AccountQuota(accountId: grok.id, tool: .grok, buckets: [
                .init(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20, resetAt: reset)
            ], queriedAt: now)
            grokReading.xSubscription = false
            let cursorReading = AccountQuota(accountId: cursor.id, tool: .cursor, buckets: [
                .init(id: "grok_bot_weekly", title: "Grok Bot", shortLabel: "Grok Bot", usedPercent: 25,
                      resetAt: reset.addingTimeInterval(10))
            ], queriedAt: now.addingTimeInterval(-120))
            let input = DeviceSyncQuotaInput(accounts: [
                .init(identity: grok, snapshot: grokReading, state: .ok),
                .init(identity: cursor, snapshot: cursorReading, state: .refreshFailed)
            ])
            try await DeviceSyncQuotaService(engine: writer).publish(
                local: input.accounts, enabled: true, sharedPool: input.sharedPool, now: now)
            try await reader.pull()
            let record = try await self.reviewQuotaRecord(reader, writerID, now)
            XCTAssertNil(record.sharedPool)
            XCTAssertEqual(Set(record.entries.map(\.tool)), [.grok, .cursor])
            XCTAssertEqual(record.entries.first { $0.tool == .cursor }?.buckets.map(\.id), ["grok_bot_weekly"])
        }
    }

    func testMissingQuotaSnapshotIsOmittedAndEmptySnapshotIsPublished() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let missing = AccountIdentity(id: "missing-codex", tool: .codex, source: .notConfigured)
            let empty = AccountIdentity(id: "empty-claude", tool: .claude, source: .notConfigured)
            let input = DeviceSyncQuotaInput(accounts: [
                .init(identity: missing, snapshot: nil),
                .init(identity: empty, snapshot: .init(accountId: empty.id, tool: empty.tool, buckets: [], queriedAt: now))
            ])
            try await DeviceSyncQuotaService(engine: writer).publish(
                local: input.accounts, enabled: true, sharedPool: input.sharedPool, now: now)
            try await reader.pull()
            let record = try await self.reviewQuotaRecord(reader, writerID, now)
            XCTAssertEqual(record.entries.map(\.tool), [.claude])
            XCTAssertEqual(record.entries.first?.buckets, [])
        }
    }

    func testLocalForecastEvidenceSurvivesPublicationExclusionAndAge() async throws {
        try await withQuotaPeers { writer, reader, _ in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "synthetic", tool: .codex, accountId: "portable", source: .oauthCLI)
            let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)
            let peer = DeviceSyncLocalQuota(identity: identity, snapshot: .init(
                accountId: identity.id, tool: .codex, buckets: [bucket], queriedAt: now))
            try await DeviceSyncQuotaService(engine: writer).publish(local: [peer], enabled: true, now: now)
            try await reader.pull()
            let service = DeviceSyncQuotaService(engine: reader)
            let point = FillTimelinePoint(accountId: identity.id, tool: .codex, bucketId: bucket.id,
                slotStart: now, usedPercent: 17, sampledAt: now, resetAt: now.addingTimeInterval(86_400),
                rawWindowSeconds: 604_800)
            let local = DeviceSyncLocalQuota(identity: identity, snapshot: .init(accountId: identity.id, tool: .codex,
                buckets: [bucket], queriedAt: now.addingTimeInterval(-Double(SyncQuota.longestPublishedAge + 1))),
                evidence: [bucket.id: .init(observations: [point], cycles: [])], isPublishableAccount: false)
            let selection = try await service.read(local: [local], enabled: true, now: now)
            XCTAssertEqual(selection.preferredRemoteByLocalAccountID[identity.id]?.fetchedAt, now)
            XCTAssertEqual(selection.forecastEvidence[.init(accountId: identity.id, bucketId: bucket.id)]?
                .observations.map(\.usedPercent), [17])
        }
    }

    func testEmptyPeerDoesNotReplaceOldLocalBuckets() async throws {
        try await withQuotaPeers { writer, reader, _ in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "synthetic", tool: .codex, accountId: "portable", source: .oauthCLI)
            let peer = DeviceSyncLocalQuota(identity: identity, snapshot: .init(
                accountId: identity.id, tool: .codex, buckets: [], queriedAt: now))
            try await DeviceSyncQuotaService(engine: writer).publish(local: [peer], enabled: true, now: now)
            try await reader.pull()
            let local = DeviceSyncLocalQuota(identity: identity, snapshot: .init(accountId: identity.id, tool: .codex,
                buckets: [.init(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)],
                queriedAt: now.addingTimeInterval(-Double(SyncQuota.longestPublishedAge + 1))))
            let selection = try await DeviceSyncQuotaService(engine: reader).read(local: [local], enabled: true, now: now)
            XCTAssertNil(selection.preferredRemoteByLocalAccountID[identity.id])
            XCTAssertEqual(selection.sharedSnapshots[identity.id]?.buckets.first?.usedPercent, 20)
            XCTAssertEqual(selection.sharedSnapshots[identity.id]?.fetchedAt, local.snapshot?.queriedAt)
        }
    }

    func testForecastLaneWithdrawsWhenAccountIsNoLongerPublishable() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "synthetic", tool: .codex, accountId: "portable", source: .oauthCLI)
            let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)
            let point = FillTimelinePoint(accountId: identity.id, tool: .codex, bucketId: bucket.id,
                slotStart: now, usedPercent: 20, sampledAt: now, resetAt: now.addingTimeInterval(86_400),
                rawWindowSeconds: 604_800)
            let local = DeviceSyncLocalQuota(identity: identity, snapshot: .init(accountId: identity.id, tool: .codex,
                buckets: [bucket], queriedAt: now), evidence: [bucket.id: .init(observations: [point], cycles: [])])
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publishForecast(local: [local], enabled: true, now: now)
            try await reader.pull()
            let published = try await reader.visibleRecords(owner: writerID, collection: SyncQuotaForecast.collection)
            XCTAssertEqual(published.count, 1)
            try await service.publishForecast(local: [local.withPublicationEligibility(false)], enabled: true,
                                              now: now.addingTimeInterval(1))
            try await reader.pull()
            let withdrawn = try await reader.visibleRecords(owner: writerID, collection: SyncQuotaForecast.collection)
            XCTAssertTrue(withdrawn.isEmpty)
        }
    }

    func testExpiredLocalReadingIsReplacedInsideThrottle() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let boundary = now.addingTimeInterval(-Double(SyncQuota.longestPublishedAge))
            let identity = AccountIdentity(id: "synthetic", tool: .codex, source: .oauthCLI)
            func reading(_ time: Date) -> DeviceSyncLocalQuota {
                .init(identity: identity, snapshot: .init(accountId: identity.id, tool: .codex,
                    buckets: [.init(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)], queriedAt: time))
            }
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [reading(boundary)], enabled: true, now: now)
            let later = now.addingTimeInterval(1)
            try await service.publish(local: [reading(later)], enabled: true, now: later)
            try await reader.pull()
            let record = try await self.reviewQuotaRecord(reader, writerID, later)
            XCTAssertEqual(record.entries.map(\.fetchedAt), [Int64(later.timeIntervalSince1970)])
        }
    }

    func testQuotaRetagKeepsItsEntryDuringThrottleAndSwitchWithdrawsOldLane() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "synthetic-antigravity", tool: .antigravity, source: .localProbe)
            let other = AccountIdentity(id: "synthetic-other", tool: .claude, accountId: "other", source: .oauthCLI)
            let bucket = QuotaBucket(id: "five_hour", title: "Five hours", shortLabel: "5h", usedPercent: 20)
            let a = "user@example.com"
            let b = "other@example.com"
            func point(_ time: Date, _ percent: Double) -> FillTimelinePoint {
                .init(accountId: identity.id, tool: identity.tool, bucketId: bucket.id, slotStart: time,
                      usedPercent: percent, sampledAt: time, rawWindowSeconds: 18_000)
            }
            func reading(_ email: String?, at time: Date, knownEmail: String? = nil) -> DeviceSyncLocalQuota {
                .init(identity: identity, snapshot: .init(accountId: identity.id, tool: identity.tool,
                    buckets: [bucket], queriedAt: time),
                    evidence: [bucket.id: .init(observations: [point(start.addingTimeInterval(-300), 99), point(time, 20)])],
                    portableEmail: email, trustedIntervals: email == nil ? [] : [time...time],
                    lastTrustedEmail: knownEmail ?? email)
            }
            let scalarValue = await writer.collectionKey(SyncQuota.collection)
            let scalar = try XCTUnwrap(scalarValue)
            func tag(_ account: DeviceSyncLocalQuota) -> String {
                SyncQuota.accountHash(account, scalar: scalar, device: writerID)
            }

            let first = reading(a, at: start)
            let unrelated = DeviceSyncLocalQuota(identity: other, snapshot: .init(accountId: other.id, tool: other.tool,
                buckets: [bucket], queriedAt: start))
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [first, unrelated], enabled: true, now: start)
            try await service.publishForecast(local: [first], enabled: true, now: start)
            let cliTime = start.addingTimeInterval(1)
            let cli = reading(nil, at: cliTime, knownEmail: a)
            try await service.publish(local: [cli], enabled: true, now: cliTime)
            try await service.publishForecast(local: [cli], enabled: true, now: cliTime)
            try await reader.pull()
            let retained = try await self.reviewQuotaRecord(reader, writerID, cliTime)
            XCTAssertEqual(retained.entries.map(\.accountHash), [tag(first)])
            let withoutLane = try await reader.visibleRecords(owner: writerID, collection: SyncQuotaForecast.collection)
            XCTAssertTrue(withoutLane.isEmpty)

            let restarted = DeviceSyncQuotaService(engine: writer)
            let throttleElapsed = cliTime.addingTimeInterval(60)
            try await restarted.publish(local: [cli], enabled: true, now: throttleElapsed)
            try await reader.pull()
            let deviceLocal = try await self.reviewQuotaRecord(reader, writerID, throttleElapsed)
            XCTAssertEqual(deviceLocal.entries.map(\.accountHash), [tag(cli)])

            let restoreTime = throttleElapsed.addingTimeInterval(60)
            let restored = reading(a, at: restoreTime)
            try await restarted.publish(local: [restored], enabled: true, now: restoreTime)
            try await restarted.publishForecast(local: [restored], enabled: true, now: restoreTime)

            let switchTime = restoreTime.addingTimeInterval(1)
            let switched = reading(b, at: switchTime)
            let afterRestart = DeviceSyncQuotaService(engine: writer)
            try await afterRestart.publish(local: [switched], enabled: true, now: switchTime)
            try await afterRestart.publishForecast(local: [switched], enabled: true, now: switchTime)
            try await reader.pull()
            let record = try await self.reviewQuotaRecord(reader, writerID, switchTime)
            XCTAssertEqual(record.entries.map(\.accountHash), [tag(switched)])
            let lanes = try await reader.visibleRecords(owner: writerID, collection: SyncQuotaForecast.collection)
            XCTAssertEqual(lanes.map { $0["account"]?.text }, [tag(switched)])
            let selection = try await DeviceSyncQuotaService(engine: reader).read(local: [switched], enabled: true, now: switchTime)
            let key = SubscriptionHistoryKey(accountId: identity.id, bucketId: bucket.id)
            XCTAssertEqual(selection.forecastEvidence[key]?.observations.map(\.usedPercent), [20])
        }
    }

    func testAmountPublicationThrottlesAndReusesAcknowledgedBytesAfterRestart() async throws {
        try await withQuotaPeers(includeAmounts: true) { writer, reader, writerID in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "fixture", tool: .claude, email: "fixture@example.invalid", accountId: "fixture-org", source: .oauthCLI)
            func reading(used: Double, observed: Date) -> DeviceSyncLocalQuota {
                let amount = QuotaAmount(used: used, limit: 100.0, currencyCode: "USD",
                                         unit: .currency("USD"), observedAt: observed)
                let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Week", usedPercent: used,
                                         amount: amount)
                let extras = ProviderExtras(tool: .claude, subscriptionCredits: .claude(prepaid: .available(usd: 7), promotions: []),
                                            subscriptionCreditsObservedAt: observed)
                return .init(identity: identity, snapshot: .init(accountId: identity.id, tool: .claude,
                    buckets: [bucket], queriedAt: start, providerExtras: extras,
                    resetCredits: ResetCredits(availableCount: 0).observed(at: observed)))
            }
            let first = reading(used: 20, observed: start)
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [first], enabled: true, now: start, includeAmounts: false)
            let baseline = try await writer.publishedRecords(collection: SyncQuota.collection)
            let scalarValue = await writer.collectionKey(SyncQuota.collection)
            let scalar = try XCTUnwrap(scalarValue)
            let time = Int64(start.timeIntervalSince1970)
            let hash = SyncQuota.accountHash(first, scalar: scalar, device: writerID)
            // The PR A wire shape, built without using the new projector.
            let prior = SyncQuota.Record(publishedAt: time, entries: [.init(tool: .claude, accountHash: hash,
                fetchedAt: time, plan: nil, buckets: [.init(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)])],
                presentation: .init(hiddenProviders: RetiredQuotaProviders.tools))
            XCTAssertEqual(try baseline.first?.encoded(), try prior.fittedWire(withoutAmounts: true)?.encoded())
            XCTAssertEqual(baseline.first.map(SyncQuotaFitting.stripAmounts), baseline.first)

            let afterThrottle = start.addingTimeInterval(60)
            try await service.publish(local: [first], enabled: true, now: afterThrottle, includeAmounts: true)
            try await reader.pull()
            let full = try await self.reviewQuotaRecord(reader, writerID, afterThrottle)
            XCTAssertEqual(full.entries.first?.buckets.first?.money?.remainingMicros, 80_000_000)
            XCTAssertEqual(full.entries.first?.credits?.first?.totalMicros, 7_000_000)
            XCTAssertEqual(full.entries.first?.resetCredits?.available, 0)

            let next = reading(used: 40, observed: afterThrottle.addingTimeInterval(1))
            try await service.publish(local: [next], enabled: true, now: afterThrottle.addingTimeInterval(1), includeAmounts: true)
            let throttled = try await writer.publishedRecords(collection: SyncQuota.collection)
            XCTAssertEqual(throttled.first?["published_at"], .int(time + 60))
            let restart = DeviceSyncQuotaService(engine: writer)
            try await restart.publish(local: [next], enabled: true, now: start.addingTimeInterval(120), includeAmounts: true)
            let changed = try await writer.publishedRecords(collection: SyncQuota.collection)
            XCTAssertEqual(changed.first?["published_at"], .int(time + 120))

            let again = DeviceSyncQuotaService(engine: writer)
            try await again.publish(local: [next], enabled: true, now: start.addingTimeInterval(180), includeAmounts: true)
            let kept = try await writer.publishedRecords(collection: SyncQuota.collection)
            XCTAssertEqual(kept, changed)
        }
    }

    func testAmountTagTransitionThroughDeviceLocalRejectsCarriedAmountsAfterRestart() async throws {
        try await withQuotaPeers(includeAmounts: true) { writer, reader, writerID in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "fixture-slot", tool: .claude, source: .oauthCLI)
            func reading(_ mailbox: String?, at elapsed: Int, observed: Int) -> DeviceSyncLocalQuota {
                let date = start.addingTimeInterval(Double(elapsed))
                let amountDate = start.addingTimeInterval(Double(observed))
                let amount = QuotaAmount(used: 25.0, limit: 100.0, unit: .credits, observedAt: amountDate)
                let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Week", usedPercent: 25, amount: amount)
                return .init(identity: identity, snapshot: .init(accountId: identity.id, tool: identity.tool,
                    buckets: [bucket], queriedAt: date, resetCredits: ResetCredits(availableCount: 0).observed(at: amountDate)),
                    portableEmail: mailbox)
            }
            let mailbox = "fixture@example.com"
            let first = reading(mailbox, at: 0, observed: 0)
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [first], enabled: true, now: start, includeAmounts: true)
            try await service.publish(local: [reading(nil, at: 1, observed: 0)], enabled: true,
                                      now: start.addingTimeInterval(1), includeAmounts: true)
            // Even an intermediate tag that was throttled must break continuity.
            let restarted = DeviceSyncQuotaService(engine: writer)
            let restoredAt = start.addingTimeInterval(60)
            try await restarted.publish(local: [reading(mailbox, at: 60, observed: 0)], enabled: true,
                                        now: restoredAt, includeAmounts: true)
            try await reader.pull()
            let restored = try await self.reviewQuotaRecord(reader, writerID, restoredAt)
            XCTAssertEqual(restored.entries.count, 1)
            XCTAssertNil(restored.entries.first?.buckets.first?.money)
            XCTAssertNil(restored.entries.first?.resetCredits)

            let freshAt = start.addingTimeInterval(120)
            try await restarted.publish(local: [reading(mailbox, at: 120, observed: 120)], enabled: true,
                                        now: freshAt, includeAmounts: true)
            try await reader.pull()
            let fresh = try await self.reviewQuotaRecord(reader, writerID, freshAt)
            XCTAssertNotNil(fresh.entries.first?.buckets.first?.money)

            let switchedAt = start.addingTimeInterval(180)
            try await restarted.publish(local: [reading("another@example.com", at: 180, observed: 120)],
                                        enabled: true, now: switchedAt, includeAmounts: true)
            try await reader.pull()
            let switched = try await self.reviewQuotaRecord(reader, writerID, switchedAt)
            XCTAssertEqual(switched.entries.count, 1)
            XCTAssertNotEqual(switched.entries.first?.accountHash, fresh.entries.first?.accountHash)
            XCTAssertNil(switched.entries.first?.buckets.first?.money)
            XCTAssertNil(switched.entries.first?.resetCredits)
        }
    }

    func testExpiredAmountsStayOutWhenReusingPublishedQuota() async throws {
        try await withQuotaPeers(includeAmounts: true) { writer, reader, writerID in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let at = start.addingTimeInterval(-2_592_000)
            func reading(id: String, fetched: Date) -> DeviceSyncLocalQuota {
                let identity = AccountIdentity(id: id, tool: .codex, accountId: id, source: .oauthCLI)
                let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Week", usedPercent: 50,
                    amount: QuotaAmount(used: 5, limit: 10, unit: .credits, observedAt: at))
                var snapshot = AccountQuota(accountId: id, tool: .codex, buckets: [bucket],
                    queriedAt: fetched, providerExtras: .init(tool: .codex, subscriptionCredits: .codex(balance: 6),
                                                             subscriptionCreditsObservedAt: at),
                    resetCredits: ResetCredits(availableCount: 0).observed(at: at))
                snapshot.bindAmountProviderID(id)
                return .init(identity: identity, snapshot: snapshot)
            }
            let first = reading(id: "fixture-first", fetched: start)
            let second = reading(id: "fixture-second", fetched: start)
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [first, second], enabled: true, now: start, includeAmounts: true)
            try await reader.pull()
            let before = try await self.reviewQuotaRecord(reader, writerID, start)
            XCTAssertTrue(before.entries.allSatisfy { $0.resetCredits != nil && $0.credits != nil && $0.buckets.first?.money != nil })

            let after = start.addingTimeInterval(1)
            let older = reading(id: "fixture-first", fetched: start.addingTimeInterval(-5))
            try await service.publish(local: [older], enabled: true, now: after, includeAmounts: true)
            try await reader.pull()
            let retained = try await self.reviewQuotaRecord(reader, writerID, after)
            XCTAssertEqual(retained.entries.count, 1)
            XCTAssertEqual(retained.entries.first?.fetchedAt, SyncQuota.seconds(start))
            XCTAssertNil(retained.entries.first?.resetCredits)
            XCTAssertNil(retained.entries.first?.credits)
            XCTAssertNil(retained.entries.first?.buckets.first?.money)
        }
    }

    func testClaudeEmailTagMatchesAcrossWebOAuthAndRestoredReadings() async throws {
        try await withQuotaPeers(includeAmounts: true) { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "fixture-web", tool: .claude, source: .oauthCLI)
            var reading = AccountQuota(accountId: identity.id, tool: .claude,
                buckets: [.init(id: "weekly", title: "Weekly", shortLabel: "Week", usedPercent: 20)], queriedAt: now, providerExtras: .init(tool: .claude,
                    subscriptionCredits: .claude(prepaid: .available(usd: 9), promotions: []),
                    subscriptionCreditsObservedAt: now))
            reading.bindAmountProviderID("fixture-web-organization")
            func local(_ reading: AccountQuota) -> DeviceSyncLocalQuota {
                .init(identity: identity, snapshot: reading, evidence: ["weekly": .init(observations: [
                    .init(accountId: identity.id, tool: .claude, bucketId: "weekly", slotStart: now,
                          usedPercent: 20, sampledAt: now, rawWindowSeconds: 604_800)
                ])], portableEmail: "fixture@example.com")
            }
            let service = DeviceSyncQuotaService(engine: writer)
            let pool = DeviceSyncQuotaSharedPool(name: nil, row: .init(accountID: identity.id, bucket: "weekly"), percentFrom: nil, members: [])
            try await service.publish(local: [local(reading)], enabled: true, sharedPool: pool, now: now, includeAmounts: true)
            try await service.publishForecast(local: [local(reading)], enabled: true, now: now)
            try await reader.pull()
            let published = try await self.reviewQuotaRecord(reader, writerID, now)
            let scalarValue = await writer.collectionKey(SyncQuota.collection)
            let expected = SyncQuota.accountHash(tool: .claude, fields: [.text("email"), .text("fixture@example.com")],
                                                 scalar: try XCTUnwrap(scalarValue))
            var oauth = reading
            oauth.amountProviderScope = nil
            oauth.amountProviderID = nil
            XCTAssertEqual(published.entries.first?.accountHash, expected)
            XCTAssertEqual(published.sharedPool?.row.account, expected)
            let lanes = try await reader.visibleRecords(owner: writerID, collection: SyncQuotaForecast.collection)
            XCTAssertEqual(lanes.first?["account"]?.text, expected)
            let selection = try await DeviceSyncQuotaService(engine: reader).read(local: [local(oauth)], enabled: true, now: now)
            XCTAssertTrue(selection.remoteOnly.isEmpty)
            XCTAssertEqual(selection.sharedSnapshots[identity.id]?.accountHash, expected)
            XCTAssertEqual(published.entries.first?.credits?.first?.totalMicros, 9_000_000)
            let cache = try JSONEncoder().encode(QuotaCacheStore.StoredQuota(reading))
            XCTAssertFalse(String(decoding: cache, as: UTF8.self).contains("fixture-web-organization"))
            let restored = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: cache).quota(accountId: identity.id)
            let restart = DeviceSyncQuotaService(engine: writer)
            try await restart.publish(local: [local(restored)], enabled: true, sharedPool: pool, now: now.addingTimeInterval(60), includeAmounts: true)
            let rows = try await writer.publishedRecords(collection: SyncQuota.collection)
            XCTAssertEqual(rows.first?["published_at"]?.number, SyncQuota.seconds(now))
            XCTAssertEqual(rows.first?["accounts"]?.items?.first?["account"]?.text, expected)
        }
    }

    func testCodexReplacementOfLocalIDCommitsBothTagsWithinThrottle() async throws {
        try await withQuotaPeers { writer, _, _ in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            func local(_ id: String, date: Date) -> DeviceSyncLocalQuota {
                let identity = AccountIdentity(id: id, tool: .codex, accountId: id, source: .cliDetected)
                return .init(identity: identity, snapshot: .init(accountId: id, tool: .codex, buckets: [], queriedAt: date))
            }
            let service = DeviceSyncQuotaService(engine: writer)
            try await service.publish(local: [local("fixture-a", date: now)], enabled: true, now: now)
            let before = try await writer.publishedRecords(collection: SyncQuota.collection)
            let next = now.addingTimeInterval(1)
            try await service.publish(local: [local("fixture-b", date: next)], enabled: true, now: next)
            let after = try await writer.publishedRecords(collection: SyncQuota.collection)
            let entries = try XCTUnwrap(after.first?["accounts"]?.items)
            XCTAssertEqual(entries.count, 1)
            XCTAssertNotEqual(entries.first?["account"], before.first?["accounts"]?.items?.first?["account"])
            XCTAssertEqual(after.first?["published_at"]?.number, SyncQuota.seconds(next))
        }
    }

    func testLegacyQuotaRetagAndForecastContinuityUseAcknowledgedWriterRows() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let identity = AccountIdentity(id: "synthetic-antigravity", tool: .antigravity, source: .localProbe)
            let bucket = QuotaBucket(id: "five_hour", title: "Five hours", shortLabel: "5h", usedPercent: 20)
            let reading = AccountQuota(accountId: identity.id, tool: identity.tool, buckets: [bucket], queriedAt: now)
            let legacy = DeviceSyncLocalQuota(identity: identity, snapshot: reading, portableEmail: "user@example.com")
            let quotaKey = await writer.collectionKey(SyncQuota.collection)
            let scalar = try XCTUnwrap(quotaKey)
            let time = Int64(now.timeIntervalSince1970)
            let record = try XCTUnwrap(SyncQuota.entry(legacy, scalar: scalar, device: writerID, now: time))
            try await writer.submit(collection: SyncQuota.collection, changes: [
                .init(identifier: SyncQuota.identifier, payload: SyncQuota.Record(publishedAt: time, entries: [record]).wire)
            ])
            let point = FillTimelinePoint(accountId: identity.id, tool: identity.tool, bucketId: bucket.id,
                slotStart: now, usedPercent: 20, sampledAt: now, rawWindowSeconds: 18_000)
            let lane = SyncQuotaForecast.Lane(tool: identity.tool, account: record.accountHash, bucket: bucket.id,
                                             evidence: .init(observations: [point]), now: time)
            try await writer.submit(collection: SyncQuotaForecast.collection, changes: [.init(identifier: lane.id, payload: lane.wire)])

            let writerService = DeviceSyncQuotaService(engine: writer)
            let local = DeviceSyncLocalQuota(identity: identity, snapshot: reading)
            let next = now.addingTimeInterval(1)
            try await writerService.publish(local: [local], enabled: true, now: next)
            try await writerService.publishForecast(local: [local], enabled: true, now: next)
            try await reader.pull()
            let retained = try await self.reviewQuotaRecord(reader, writerID, next)
            XCTAssertEqual(retained.entries.map(\.accountHash), [record.accountHash])
            let restarted = DeviceSyncQuotaService(engine: writer)
            let known = await restarted.hasPublishedForecastLane(tool: identity.tool, email: "user@example.com")
            let other = await restarted.hasPublishedForecastLane(tool: identity.tool, email: "other@example.com")
            XCTAssertEqual(known, true)
            XCTAssertEqual(other, false)
        }
    }

    func testQuotaSubjectPersistenceRequiresVerifiedWorkspaceMembership() async throws {
        let root = try temporaryRoot()
        let unconfigured = engine(root, "unconfigured", vault: DeviceSyncTestVault())
        let initial = await unconfigured.hasQuotaWorkspaceMembership
        XCTAssertFalse(initial)
        let unknown = await DeviceSyncQuotaService(engine: unconfigured)
            .hasPublishedForecastLane(tool: .antigravity, email: "user@example.com")
        XCTAssertNil(unknown)

        try await withQuotaPeers { writer, _, _ in
            let member = await writer.hasQuotaWorkspaceMembership
            XCTAssertTrue(member)
        }
    }

    @MainActor
    func testQuotaPublicationWaitsForSubjectLoadThenFallsBackOnVaultFailure() async throws {
        let home = try makeTemporaryVibeBarHome()
        let identity = AccountIdentity(id: "synthetic-antigravity", tool: .antigravity, source: .localProbe)
        let now = Date()
        var reading = AccountQuota(accountId: identity.id, tool: identity.tool,
            buckets: [.init(id: "five_hour", title: "Five hours", shortLabel: "5h", usedPercent: 20)], queriedAt: now)
        reading.readingID = UUID()
        try QuotaCacheStore.save(reading, base: VibeBarLocalStore.baseDirectory(homeDirectory: home.path))
        let seededVault = QuotaSubjectTestVault()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let paths = VibeBarLocalStore.QuotaPaths(base: base)
        let subject = QuotaAccountSubject(email: "user@example.com", subjectID: UUID())
        _ = await seededVault.store().save(subject, for: identity.id)
        let state = QuotaAccountReadingState(subjectID: subject.subjectID, boundReadingID: reading.readingID,
                                            latestReadingID: reading.readingID)
        try VibeBarLocalStore.writeJSON([QuotaAccountReadingStore.key(identity.id): state],
                                       to: paths.quotaAccountReadingStateURL, base: base)
        let unblock = DispatchSemaphore(value: 0)
        let vault = seededVault.store(beforeRead: {
            unblock.wait()
            throw KeychainStore.KeychainError.interactionNotAllowed
        })

        try await withQuotaPeers { writer, reader, writerID in
            let quota = QuotaService(adapters: [:], mockProvider: { false }, initialAccountIds: [identity.id],
                                     homeDirectory: home.path, subjectStore: vault, persistQuotaSubjects: { true })
            addTeardownBlock { await quota.finishPersistence() }
            let service = DeviceSyncQuotaService(engine: writer)
            let ready = quota.quotaAccountSubjectsReady
            unblock.signal()
            XCTAssertFalse(ready)
            // Even an otherwise publishable lane must wait for readiness.
            let point = FillTimelinePoint(accountId: identity.id, tool: identity.tool, bucketId: "five_hour",
                slotStart: now, usedPercent: 20, sampledAt: now, rawWindowSeconds: 18_000)
            let portable = DeviceSyncLocalQuota(identity: identity, snapshot: reading,
                evidence: ["five_hour": .init(observations: [point])], portableEmail: "user@example.com")
            try await service.publish(local: [portable], enabled: true, identityReady: ready, now: now)
            try await service.publishForecast(local: [portable], enabled: true, identityReady: ready, now: now)
            let emptyQuota = try await writer.publishedRecords(collection: SyncQuota.collection)
            let emptyLanes = try await writer.publishedRecords(collection: SyncQuotaForecast.collection)
            XCTAssertTrue(emptyQuota.isEmpty)
            XCTAssertTrue(emptyLanes.isEmpty)

            await quota.finishPersistence()
            XCTAssertTrue(quota.quotaAccountSubjectsReady)
            let local = quota.localQuotaForSync(identity)
            XCTAssertNil(local.portableEmail)
            try await service.publish(local: [local], enabled: true, identityReady: quota.quotaAccountSubjectsReady, now: now)
            try await service.publishForecast(local: [local], enabled: true, identityReady: quota.quotaAccountSubjectsReady, now: now)
            try await reader.pull()
            let record = try await self.reviewQuotaRecord(reader, writerID, now)
            XCTAssertEqual(record.entries.map { $0.extras.deviceLocal }, [true])
            let lanes = try await reader.visibleRecords(owner: writerID, collection: SyncQuotaForecast.collection)
            XCTAssertTrue(lanes.isEmpty)
        }
    }

    private func reviewQuotaRecord(_ engine: DeviceSyncEngine, _ owner: String, _ now: Date) async throws -> SyncQuota.Record {
        let rows = try await engine.visibleRecords(owner: owner, collection: SyncQuota.collection)
        return try XCTUnwrap(SyncQuota.Record(try XCTUnwrap(rows.first), now: Int64(now.timeIntervalSince1970)))
    }

    private func withQuotaPeers(
        includeAmounts: Bool = false,
        _ body: (DeviceSyncEngine, DeviceSyncEngine, String) async throws -> Void
    ) async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let writer = engine(root, "writer", vault: DeviceSyncTestVault(), includeAmounts: includeAmounts)
        let reader = engine(root, "reader", vault: DeviceSyncTestVault())
        let draft = try await writer.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await writer.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await writer.announcePairing()
        let check = try await reader.join(code: code, name: "Reader")
        _ = try await writer.approvePairing(code: code, matchingCheck: check)
        try await reader.completeJoin()
        try await writer.ensureCollections([SyncQuota.collection, SyncQuotaForecast.collection])
        try await reader.pull()
        let writerContext = await writer.context
        try await body(writer, reader, try XCTUnwrap(writerContext).device)
        await writer.stop()
        await reader.stop()
    }

    func testCapacityAttributionReadsQuotaVersionsThroughRelay() async throws {
        try await withQuotaPeers { writer, reader, writerID in
            let now = Date()
            let beforeReceipt = now.addingTimeInterval(-1)
            let nextWindow = now.addingTimeInterval(3_600)
            let firstUsage = Int64(nextWindow.timeIntervalSince1970) + 120
            let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "w", usedPercent: 20,
                                     resetAt: nextWindow.addingTimeInterval(604_800), rawWindowSeconds: 604_800)
            func quota(_ tool: ToolType, _ account: String, when: Date) -> DeviceSyncLocalQuota {
                let identity = AccountIdentity(id: tool.rawValue + account, tool: tool,
                                               email: "\(account)@example.invalid", accountId: account, source: .oauthCLI)
                let snapshot = AccountQuota(accountId: identity.id, tool: tool, buckets: [bucket], queriedAt: when)
                return .init(identity: identity, snapshot: snapshot)
            }
            let publishing = DeviceSyncQuotaService(engine: writer)
            let local = quota(.claude, "synthetic-portable", when: now)
            let snapshot = try XCTUnwrap(local.snapshot)

            let probe = engine(try temporaryRoot(), "probe", vault: DeviceSyncTestVault())
            let probeInvite = try await writer.announcePairing()
            let probeCheck = try await probe.join(code: probeInvite, name: "Probe", kind: .source)
            let probeID = try await writer.approvePairing(code: probeInvite, matchingCheck: probeCheck)
            try await probe.completeJoin()
            defer { Task { await probe.stop() } }
            let usage = [writerID: firstUsage, probeID: firstUsage]

            func sources(at time: Date) async throws -> QuotaCapacitySources {
                // A new service instance must see the receipts accumulated by
                // the feed transaction, even if no quota screen was open.
                let selection = try await DeviceSyncQuotaService(engine: reader).read(local: [local], enabled: true, now: time)
                return try XCTUnwrap(selection.capacitySources(for: snapshot))
            }

            let empty = try await sources(at: now)
            XCTAssertEqual(empty.selection(for: [probeID: firstUsage], countedFrom: beforeReceipt).devices, .local)
            let peer = quota(.claude, "synthetic-portable", when: now)
            try await publishing.publish(local: [peer], enabled: true, now: now)
            try await reader.pull()
            let matched = try await sources(at: now)
            let synced = matched.selection(for: usage, countedFrom: beforeReceipt)
            XCTAssertEqual(synced.devices, .devices([writerID, probeID]))
            XCTAssertEqual(synced.writers, [probeID])

            let later = now.addingTimeInterval(180)
            let foreign = quota(.claude, "synthetic-other", when: later)
            try await publishing.publish(local: [peer, foreign], enabled: true, now: later)
            try await reader.pull()
            let ambiguous = try await sources(at: later)
            XCTAssertEqual(ambiguous.selection(for: usage, countedFrom: beforeReceipt).devices, .local)
            try await writer.revoke(device: probeID)
            try await reader.pull()
            let latest = later.addingTimeInterval(180)
            try await publishing.publish(local: [peer], enabled: true, now: latest)
            try await reader.pull()
            let restored = try await sources(at: latest)
            XCTAssertEqual(restored.selection(for: [writerID: firstUsage], countedFrom: beforeReceipt).devices, .local)
            XCTAssertEqual(restored.selection(for: [writerID: firstUsage], countedFrom: nextWindow).devices, .devices([writerID]))
            XCTAssertFalse(restored.writerDevices.contains(probeID))
        }
    }

    func testQuotaForecastConvergesThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Second")
        let secondID = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        try await first.ensureCollections([SyncQuota.collection, SyncQuotaForecast.collection])
        try await second.pull()
        let firstQuota = DeviceSyncQuotaService(engine: first)
        let secondQuota = DeviceSyncQuotaService(engine: second)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(2 * 86_400)
        let week = 7 * 86_400
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 55,
                                 resetAt: reset, rawWindowSeconds: week)

        func local(_ id: String, snapshot bucket: QuotaBucket, lag: TimeInterval, offsets: [Int],
                   point: (Int) -> Double, cyclesAgo: [Int]) -> DeviceSyncLocalQuota {
            let samples = offsets.map { offset in
                let time = now.addingTimeInterval(Double(offset * 3_600 - 60))
                return FillTimelinePoint(accountId: id, tool: .codex, bucketId: bucket.id,
                    slotStart: time, usedPercent: point(offset), sampledAt: time, resetAt: reset,
                    rawWindowSeconds: week)
            }
            let cycles = cyclesAgo.map { cycleAgo in
                let reportedEnd = reset.addingTimeInterval(Double(-cycleAgo * week))
                let observedEnd = reportedEnd.addingTimeInterval(60 + lag)
                let start = reportedEnd.addingTimeInterval(Double(-week))
                return SubscriptionWindowSample(accountId: id, tool: .codex, bucketId: bucket.id,
                    windowEnd: observedEnd, windowStart: start, rawWindowSeconds: week, peakUsedPercent: 70,
                    lastUsedPercent: 70, firstSeenAt: start, lastSeenAt: reportedEnd, completedAt: observedEnd)
            }
            return .init(identity: .init(id: id, tool: .codex, accountId: "synthetic-portable-account", source: .oauthCLI),
                         snapshot: .init(accountId: id, tool: .codex, buckets: [bucket], queriedAt: now.addingTimeInterval(lag)),
                         evidence: [bucket.id: .init(observations: samples, cycles: cycles)])
        }

        var newerBucket = bucket
        newerBucket.usedPercent = 56
        let a = local("first-local", snapshot: bucket, lag: -40, offsets: [-10, -8, -6, -4, -2, 0],
                      point: { 55 + Double($0) * 0.1 }, cyclesAgo: [1, 2])
        let b = local("second-local", snapshot: newerBucket, lag: -20, offsets: [-9, -7, -5, -3, -1, 0],
                      point: { 55 + Double($0) * 4 }, cyclesAgo: [1])
        let calendar = QuotaActivityContext.synchronizedCalendar

        func forecast(_ local: DeviceSyncLocalQuota, _ read: DeviceSyncQuotaSelection,
                      activity: QuotaActivityContext = .empty, equalBucket: Bool = false) throws -> QuotaPaceForecast {
            let selected = read.sharedSnapshots[local.identity.id]
            let shown = selected?.overlay(on: local.snapshot, accountID: local.identity.id)
            let used = try XCTUnwrap(equalBucket ? bucket : shown?.buckets.first ?? local.snapshot?.buckets.first)
            let key = SubscriptionHistoryKey(accountId: local.identity.id, bucketId: used.id)
            let inputs = try XCTUnwrap(read.forecastEvidence[key] ?? local.evidence[used.id])
            return try XCTUnwrap(QuotaPaceForecast.compute(bucket: used, observations: inputs.observations,
                cycles: inputs.cycles, activityHeatmap: activity.heatmap, dailyActivity: activity.dailyActivity,
                now: selected?.fetchedAt ?? now, calendar: calendar))
        }

        let beforeA = try forecast(a, .init(), equalBucket: true)
        let beforeB = try forecast(b, .init(), equalBucket: true)
        XCTAssertNotEqual(beforeA.verdict, beforeB.verdict)

        try await firstQuota.publish(local: [a], enabled: true, now: now)
        try await secondQuota.publish(local: [b], enabled: true, now: now)
        try await firstQuota.publishForecast(local: [a], enabled: true, now: now)
        let deviceOnly = DeviceSyncLocalQuota(identity: .init(id: b.identity.id, tool: .codex, source: .oauthCLI),
                                             snapshot: b.snapshot, evidence: b.evidence)
        try await secondQuota.publishForecast(local: [b, deviceOnly], enabled: true, now: now)
        let unchangedHead = try await second.store.writerHeads()[SyncQuotaForecast.collection]
        try await secondQuota.publishForecast(local: [b], enabled: true, now: now)
        let repeatedHead = try await second.store.writerHeads()[SyncQuotaForecast.collection]
        XCTAssertEqual(repeatedHead, unchangedHead)

        try await first.pull()
        try await second.pull()
        let firstRead = try await firstQuota.read(local: [a], enabled: true, now: now)
        let secondRead = try await secondQuota.read(local: [b], enabled: true, now: now)
        let aKey = SubscriptionHistoryKey(accountId: a.identity.id, bucketId: bucket.id)
        let shared = try XCTUnwrap(firstRead.sharedSnapshots[a.identity.id])
        XCTAssertEqual(shared.source.deviceID, secondID)
        XCTAssertEqual(shared.buckets.first?.usedPercent, 56)
        XCTAssertEqual(firstRead.forecastEvidence[aKey]?.observations.count, 11)
        XCTAssertEqual(firstRead.forecastEvidence[aKey]?.cycles.count, 2)
        let converged = try forecast(a, firstRead)
        XCTAssertEqual(converged, try forecast(b, secondRead))
        XCTAssertGreaterThan(converged.confidenceScore, beforeA.confidenceScore)
        XCTAssertGreaterThan(converged.confidenceScore, beforeB.confidenceScore)

        // Disable the read scope before any Relay exchange, then remove both
        // collections' local writer records and verify the peer sees the removal.
        let disabled = try await firstQuota.read(local: [a], enabled: false, now: now)
        XCTAssertEqual(try forecast(a, disabled), try forecast(a, .init()))
        XCTAssertTrue(disabled.sharedSnapshots.isEmpty)

        let wire = try await first.visibleRecords(owner: secondID, collection: SyncQuotaForecast.collection)
        XCTAssertEqual(wire.count, 1)
        let payload = try XCTUnwrap(wire.first)
        XCTAssertFalse(String(decoding: try payload.encoded(), as: UTF8.self).contains(b.identity.id))
        let time = Int64(now.timeIntervalSince1970)
        let invalid: [SyncJSON] = [
            .array([.int(time + 1), .int(999_999), .int(0), .int(Int64(week))]),
            .array([.int(time - 100), .int(1_000_001), .int(0), .int(Int64(week))]),
            .array([.int(time - 200), .int(100_000), .int(32_504_000_000), .int(Int64(week))]),
        ]
        let oversized = payload.setting("points", .array(Array(repeating: invalid[0], count: 578)))
        try await second.submit(collection: SyncQuotaForecast.collection, changes: [
            .init(identifier: "invalid-points", payload: payload.setting("points", .array(invalid)).setting("cycles", .array([]))),
            .init(identifier: "oversized-lane", payload: oversized)
        ])
        try await first.pull()
        let attacked = try await firstQuota.read(local: [a], enabled: true, now: now)
        XCTAssertEqual(try forecast(a, attacked), converged)
        XCTAssertEqual(attacked.forecastEvidence[aKey], firstRead.forecastEvidence[aKey])

        let later = now.addingTimeInterval(61)
        var riskySnapshot = try XCTUnwrap(b.snapshot)
        riskySnapshot.buckets[0].usedPercent = 95
        riskySnapshot.queriedAt = later
        let risky = DeviceSyncLocalQuota(identity: b.identity, snapshot: riskySnapshot, evidence: b.evidence)
        try await secondQuota.publish(local: [risky], enabled: true, now: later)
        try await first.pull()
        let riskyFirst = try await firstQuota.read(local: [a], enabled: true, now: later)
        let riskySecond = try await secondQuota.read(local: [risky], enabled: true, now: later)
        let expiry = try forecast(a, riskyFirst)
        XCTAssertNotNil(expiry.runOutAt)
        XCTAssertEqual(expiry, try forecast(risky, riskySecond))

        try await secondQuota.publish(local: [], enabled: false, now: later)
        try await secondQuota.publishForecast(local: [], enabled: false, now: later)
        try await first.pull()
        let removed = try await first.visibleRecords(owner: secondID, collection: SyncQuotaForecast.collection)
        XCTAssertTrue(removed.isEmpty)
        let afterRemoval = try await firstQuota.read(local: [a], enabled: true, now: later)
        XCTAssertEqual(try forecast(a, afterRemoval), try forecast(a, .init()))
        await first.stop()
        await second.stop()
    }

    func testSessionIndexExclusionsDedupAndRemovalThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Second")
        let secondID = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        try await first.ensureCollections(["session"])
        try await second.pull()

        let firstIndex = try SessionIndexStore(url: root.appendingPathComponent("local-first.sqlite3"))
        let secondIndex = try SessionIndexStore(url: root.appendingPathComponent("local-second.sqlite3"))
        let firstService = DeviceSyncSessionService(engine: first, homeDirectory: "/example/first")
        let secondService = DeviceSyncSessionService(engine: second, homeDirectory: "/example/second")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = now.addingTimeInterval(-30)
        func row(_ id: String, _ title: String, _ project: String, home: String) -> SessionSummary {
            .init(provider: .codex, sessionID: id, model: "example-model", title: title, projectDir: project,
                  createdAt: active, lastActiveAt: active, sourcePath: home + "/logs/" + id, messageCount: 5)
        }
        let local = row("copied", "Local original", "/example/first/work", home: "/example/first")
        _ = try await firstIndex.upsertSession(local)
        for peer in [
            row("copied", "Peer copy", "/example/second/work", home: "/example/second"),
            row("visible", "Peer visible", "/example/second/work", home: "/example/second"),
            row("excluded", "Excluded title", "/example/second/private/project", home: "/example/second")
        ] { _ = try await secondIndex.upsertSession(peer) }
        let rules = DeviceSyncPreferences(excludedDirectories: ["~/private"])
        try await firstService.publish(index: firstIndex, generation: 1, preferences: .default, now: now)
        try await secondService.publish(index: secondIndex, generation: 1, preferences: rules, now: now)
        try await first.pull()
        try await second.pull()
        try await firstService.indexRemote(enabled: true)
        try await secondService.indexRemote(enabled: true)

        let remote = try await firstService.remoteRows(index: firstIndex, generation: 1, now: now)
        XCTAssertEqual(remote.map(\.summary.title), ["Peer visible"])
        XCTAssertEqual(remote.map(\.deviceID), [secondID])
        XCTAssertEqual(remote.map(\.summary.projectDir), ["~/work"])
        let found = try await firstService.remoteRows(index: firstIndex, generation: 1, query: "visible",
            filter: .init(harnesses: [.codex], projectDir: "work", from: active), devices: .devices([secondID]), now: now)
        XCTAssertEqual(found, remote)
        let indexChanged = try await firstService.indexRemote(enabled: true)
        XCTAssertFalse(indexChanged)
        var paths = SessionQueryFilter(devices: .devices([secondID]))
        paths.directoryIncludes = ["other", "WORK"]
        let included = try await firstService.query(index: firstIndex, generation: 1, filter: paths, now: now)
        XCTAssertEqual(included.rows, remote)
        paths.directoryExcludes = ["~/work"]
        let excluded = try await firstService.query(index: firstIndex, generation: 1, filter: paths, now: now)
        XCTAssertEqual(excluded.totalCount, 0)
        let indexedLocal = try await firstIndex.summary(provider: .codex, sessionID: "copied")
        let merged = try await firstService.combinedPage(local: [try XCTUnwrap(indexedLocal)], index: firstIndex,
                                                         generation: 1, offset: 0, limit: 5, now: now)
        XCTAssertEqual(merged.rows.map(\.summary.title), ["Local original", "Peer visible"])
        let unified = try await firstService.query(index: firstIndex, generation: 1, now: now)
        XCTAssertEqual(unified, merged)
        let filtered = try await firstService.query(index: firstIndex, generation: 1, text: "visible",
            filter: .init(devices: .devices([secondID])), now: now)
        XCTAssertEqual(filtered.rows, remote)
        let peerMatches = try await secondService.remoteRows(index: secondIndex, generation: 1, now: now)
        XCTAssertTrue(peerMatches.isEmpty)
        let incoming = try await first.visibleRecords(owner: secondID, collection: "session")
        let bytes = try incoming.map { try $0.encoded() }.reduce(Data(), +)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Excluded title"))

        // An older build kept the peer's records without a payload it could
        // not read, and counted them as read. This build reads them again.
        do {
            let db = try SyncDatabase(url: root.appendingPathComponent("first/.vibebar/sync/sync.sqlite3"),
                                      flags: SQLITE_OPEN_READWRITE)
            try db.run("UPDATE records SET payload=NULL WHERE collection='session' AND owner=? AND phase IN (0,1)",
                       [.text(secondID)])
            try db.run("DELETE FROM remote_sessions WHERE owner=?", [.text(secondID)])
            try db.run("DELETE FROM metadata WHERE key='payload_reader'")
        }
        let unread = try await firstService.remoteRows(index: firstIndex, generation: 1, now: now)
        XCTAssertTrue(unread.isEmpty)
        try await first.pull()
        try await firstService.indexRemote(enabled: true)
        let reread = try await firstService.remoteRows(index: firstIndex, generation: 1, now: now)
        XCTAssertEqual(reread, remote)

        let unchanged = await second.context
        let workspace = try XCTUnwrap(unchanged?.workspace)
        let scope = SyncScope(workspace: workspace, collection: "session", owner: secondID)
        let head = try await second.store.head(scope, phase: .writer)?.number
        try await secondService.publish(index: secondIndex, generation: 2, preferences: rules, now: now)
        let same = try await second.store.head(scope, phase: .writer)?.number
        XCTAssertEqual(same, head)

        try await secondService.publish(index: secondIndex, generation: 2,
            preferences: .init(syncSessions: false), now: now)
        try await first.pull()
        try await firstService.indexRemote(enabled: true)
        let cleared = try await firstService.remoteRows(index: firstIndex, generation: 1, now: now)
        XCTAssertTrue(cleared.isEmpty)
        let localCount = try await firstIndex.sessionCount()
        XCTAssertEqual(localCount, 1)
        await first.stop()
        await second.stop()
    }

    func testLongTranscriptPreservesBothEndsAndPublishesOmissionCounts() throws {
        let now: Int64 = 1_800_000_000
        let source = (0..<300).map { SessionMessage(seq: $0, role: .user, text: "Message \($0)", timestamp: nil) }
        let window = TranscriptWindow(messages: source, textTruncated: Array(repeating: false, count: source.count),
            textBytes: source.map { $0.text.utf8.count }, totalMessageCount: source.count, nextFrom: nil,
            reasons: [], bytesRead: 4_000, fileBytes: 4_000)
        let body = SyncTranscript.Body(key: .init(provider: .codex, id: "example"), active: now, window: window)
        let received = try XCTUnwrap(SyncTranscript.Body(body.wire, now: now))
        XCTAssertEqual(received.coverage, .init(mode: .headAndTail, headCount: 100, tailCount: 100, omittedCount: 100))
        XCTAssertEqual(received.messages.first?.text, "Message 0")
        XCTAssertEqual(received.messages[99].text, "Message 99")
        XCTAssertEqual(received.messages[100].text, "Message 200")
        XCTAssertEqual(received.messages.last?.text, "Message 299")
        XCTAssertLessThan(try body.wire.encoded().count, SyncTranscript.maxPayloadBytes)
    }

    func testTranscriptPrepushBudgetRequestResultsAndUntrustedBodyThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Second")
        let secondID = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        try await first.ensureCollections(["transcript", "request"])
        try await second.pull()

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let secondIndex = try SessionIndexStore(url: root.appendingPathComponent("transcript-source.sqlite3"))
        let read = DeviceSyncTranscriptService(engine: first, homeDirectory: "/example/first", clock: { now })
        let share = DeviceSyncTranscriptService(engine: second, homeDirectory: "/example/second", byteBudget: 1_350,
            clock: { now }, load: { row in
                let text = "Example " + row.sessionID + " password=synthetic-value " + String(repeating: "z", count: 650)
                return TranscriptWindow(messages: [.init(seq: 0, role: .user, text: text, timestamp: nil)],
                    textTruncated: [false], textBytes: [text.utf8.count], totalMessageCount: 1, nextFrom: nil,
                    reasons: [], bytesRead: 1_000, fileBytes: 1_000)
            })
        for (id, seconds, project) in [("new", 1.0, "shared"), ("old", 3.0, "shared"), ("excluded", 5.0, "private")] {
            let row = SessionSummary(provider: .codex, sessionID: id, projectDir: "/example/second/" + project,
                lastActiveAt: now.addingTimeInterval(-seconds), sourcePath: "/example/second/logs/" + id)
            _ = try await secondIndex.upsertSession(row)
        }
        let policy = DeviceSyncPreferences(excludedDirectories: ["~/private"], shareTranscripts: true, prepushTranscripts: true)
        try await share.synchronize(index: secondIndex, generation: 1, preferences: policy)
        try await first.pull()
        let prepushed = await read.remoteTranscript(sessionID: "new", device: secondID, waitUpTo: .zero)
        guard case let .available(body) = prepushed else { return XCTFail("Expected pre-pushed body") }
        XCTAssertFalse(body.messages[0].text.contains("synthetic-value"))
        XCTAssertTrue(body.messages[0].text.contains("<redacted>"))
        XCTAssertEqual(body.window(.init(find: "Example")).find?.matchedSeq, 0)

        let waiting = await read.remoteTranscript(sessionID: "old", device: secondID, waitUpTo: .milliseconds(25))
        guard case .requested = waiting else { return XCTFail("Expected a bounded pending reply") }
        func exchange(_ preferences: DeviceSyncPreferences) async throws {
            try await read.synchronize(index: nil, generation: 0, preferences: .default)
            try await second.pull()
            try await share.synchronize(index: secondIndex, generation: 1, preferences: preferences)
            try await first.pull()
            try await read.synchronize(index: nil, generation: 0, preferences: .default)
        }
        try await exchange(policy)
        let pulled = await read.remoteTranscript(sessionID: "old", device: secondID, waitUpTo: .zero)
        guard case .available = pulled else { return XCTFail("Expected the requested body") }
        try await second.pull()
        let requests = try await second.visibleRecords(owner: credential.device, collection: "request")
        XCTAssertTrue(requests.isEmpty)
        let evicted = await read.remoteTranscript(sessionID: "new", device: secondID, waitUpTo: .zero)
        guard case .requested = evicted else { return XCTFail("Expected oldest allocation to be replaced by requested body") }

        _ = await read.remoteTranscript(sessionID: "absent", device: secondID, waitUpTo: .zero)
        _ = await read.remoteTranscript(sessionID: "excluded", device: secondID, waitUpTo: .zero)
        try await exchange(policy)
        let absent = await read.remoteTranscript(sessionID: "absent", device: secondID, waitUpTo: .zero)
        let excluded = await read.remoteTranscript(sessionID: "excluded", device: secondID, waitUpTo: .zero)
        XCTAssertEqual(absent, .notFound)
        XCTAssertEqual(excluded, .notFound)

        _ = await read.remoteTranscript(sessionID: "denied", device: secondID, waitUpTo: .zero)
        try await exchange(.default)
        let denied = await read.remoteTranscript(sessionID: "denied", device: secondID, waitUpTo: .zero)
        XCTAssertEqual(denied, .sharingDisabled)
        let remaining = try await first.visibleRecords(owner: secondID, collection: "transcript")
        XCTAssertTrue(remaining.isEmpty)

        let malformed = SyncJSON.object(["kind": .string("transcript"), "schema": .int(1), "provider": .string("codex"),
            "active_at": .int(1_800_000_000), "session_id": .string("invalid"), "excerpt": .bool(false),
            "messages": .array([.object(["role": .string("user"), "text": .string(String(repeating: "x", count: 9_000)), "at": .null])])])
        try await second.submit(collection: "transcript", changes: [.init(identifier: "malformed", payload: malformed)])
        try await first.pull()
        let invalid = await read.remoteTranscript(sessionID: "invalid", device: secondID, waitUpTo: .zero)
        guard case .requested = invalid else { return XCTFail("Invalid content must never be returned") }
        await first.stop()
        await second.stop()
    }

    func testGrokHostMetadataAndBodyEditsReachPeerThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let sender = engine(root, "host-sender", vault: DeviceSyncTestVault())
        let receiver = engine(root, "host-receiver", vault: DeviceSyncTestVault())
        let draft = try await sender.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await sender.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await sender.announcePairing()
        let check = try await receiver.join(code: code, name: "Host receiver")
        _ = try await sender.approvePairing(code: code, matchingCheck: check)
        try await receiver.completeJoin()
        try await sender.ensureCollections(["session", "transcript", "request"])
        try await receiver.pull()

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let home = root.appendingPathComponent("fixture-home")
        let id = "host-fixture"
        let card = home.appendingPathComponent(".grok/agent-host/sessions/\(id)/meta.json")
        let body = home.appendingPathComponent(".grok/agent-host/projects/example/agent-transcripts/\(id)/\(id).jsonl")
        for file in [card, body] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try """
        {"schemaVersion":1,"sessionId":"host-fixture","origin":"host-native","createdAtMs":1799999900000,
        "title":"Synthetic host session","isArchived":false,"latestRootBlobIdHex":"abcd"}
        """.write(to: card, atomically: true, encoding: .utf8)

        let database = root.appendingPathComponent("host-fixture.sqlite3")
        let store = try SessionIndexStore(url: database)
        let registry = SessionIndexingBounds.boundedRegistry(.standard(homeDirectory: home.path))
        let index = SessionIndexService(homeDirectory: home.path, store: store, registry: registry, bodyIndexing: { true })
        let share = DeviceSyncTranscriptService(engine: sender, homeDirectory: home.path, clock: { now },
                                                sessionReader: SessionReviewIndex(databaseURL: database))
        let read = DeviceSyncTranscriptService(engine: receiver, homeDirectory: home.path, clock: { now })
        let metadata = DeviceSyncSessionService(engine: sender, homeDirectory: home.path)
        let peer = DeviceSyncSessionService(engine: receiver, homeDirectory: home.path)
        let policy = DeviceSyncPreferences(syncSessions: true, shareTranscripts: true, prepushTranscripts: true)

        for (generation, text) in [(UInt64(1), "first quokka excerpt"), (UInt64(2), "updated quokka excerpt")] {
            try (#"{"role":"assistant","message":{"content":[{"type":"text","text":"\#(text)"}]}}"# + "\n")
                .write(to: body, atomically: true, encoding: .utf8)
            let refreshed = await index.refreshIndexFully()
            XCTAssertEqual(refreshed.written, 1)
            try await metadata.publish(index: store, generation: generation, preferences: policy, shareTranscripts: true, now: now)
            for _ in 0..<12 {
                try await share.synchronize(index: store, generation: generation, preferences: policy)
                if await !share.hasPendingPublication() { break }
            }
            try await receiver.pull()
            _ = try await peer.indexRemote(enabled: true)
            let summary = try await peer.remoteSummary(sessionID: id, provider: .grok, device: credential.device, now: now)
            XCTAssertEqual(summary?.effectiveHarness, .grokBuild)
            let received = await read.remoteTranscript(sessionID: id, device: credential.device, waitUpTo: .zero, provider: .grok)
            guard case let .available(transcript) = received else { return XCTFail("Expected peer transcript for generation \(generation), received \(received)") }
            XCTAssertEqual(transcript.messages.map(\.text), [text])
        }
        let archived = try String(contentsOf: card, encoding: .utf8)
            .replacingOccurrences(of: "\"isArchived\":false", with: "\"isArchived\":true")
        try archived.write(to: card, atomically: true, encoding: .utf8)
        _ = await index.refreshIndexFully()
        try await metadata.publish(index: store, generation: 3, preferences: policy, shareTranscripts: true, now: now)
        try await share.synchronize(index: store, generation: 3, preferences: policy)
        try await receiver.pull()
        _ = try await peer.indexRemote(enabled: true)
        let archivedSummary = try await peer.remoteSummary(sessionID: id, provider: .grok, device: credential.device, now: now)
        let remainingBodies = try await receiver.visibleRecords(owner: credential.device, collection: "transcript")
        XCTAssertNil(archivedSummary)
        XCTAssertTrue(remainingBodies.isEmpty)

        await sender.stop()
        await receiver.stop()
    }

    private final class TranscriptFixtureClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var now: Date { lock.withLock { date } }
        func advance() { lock.withLock { date = date.addingTimeInterval(61) } }
    }

    func testRepresentativeAndPathRevalidationThroughRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let sender = engine(root, "host-sender", vault: DeviceSyncTestVault())
        let receiver = engine(root, "host-receiver", vault: DeviceSyncTestVault())
        let draft = try await sender.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await sender.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await sender.announcePairing()
        let check = try await receiver.join(code: code, name: "Host receiver")
        _ = try await sender.approvePairing(code: code, matchingCheck: check)
        try await receiver.completeJoin()
        try await sender.ensureCollections(["session", "transcript", "request"])
        try await receiver.pull()

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let legacyID = "aabbccdd-0000-4000-8000-000000000042"
        let clock = TranscriptFixtureClock(now)
        let home = root.resolvingSymlinksInPath().appendingPathComponent("source")
        let old = home.appendingPathComponent(".cursor/projects/example/agent-transcripts/\(legacyID)/\(legacyID).jsonl")
        let card = home.appendingPathComponent(".grok/agent-host-daemon/sessions/\(legacyID)/meta.json")
        for url in [old, card] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try #"{"role":"assistant","message":{"content":[{"type":"text","text":"legacy excerpt"}]}}"#
            .write(to: old, atomically: true, encoding: .utf8)
        try """
        {"schemaVersion":1,"sessionId":"\(legacyID)","origin":"host-native","createdAtMs":1799999900000,
        "title":"Archived duplicate","isArchived":true,"latestRootBlobIdHex":"abcd"}
        """.write(to: card, atomically: true, encoding: .utf8)
        let database = root.appendingPathComponent("representatives.sqlite")
        let index = try SessionIndexStore(url: database)
        let reader = SessionReviewIndex(databaseURL: database)
        let host = try CursorSessionAdapter().extractMetadata(fileURL: card)
        let legacy = SessionSummary(provider: .cursor, sessionID: legacyID, title: "Current legacy row",
                                    lastActiveAt: now.addingTimeInterval(-1), sourcePath: old.path)
        _ = try await index.upsertSession(host)
        _ = try await index.upsertSession(legacy)
        let share = DeviceSyncTranscriptService(engine: sender, homeDirectory: home.path, clock: { clock.now },
                                               sessionReader: reader, prepushBudget: .zero)
        let metadata = DeviceSyncSessionService(engine: sender, homeDirectory: home.path)
        let policy = DeviceSyncPreferences(excludedDirectories: ["~/.cursor/projects/blocked"], syncSessions: true,
                                           shareTranscripts: true, prepushTranscripts: true)
        for generation in [UInt64(1), 2] {
            try await metadata.publish(index: index, generation: generation, preferences: policy, shareTranscripts: true, now: now)
            try await share.synchronize(index: index, generation: generation, preferences: policy)
            try await receiver.pull()
            let records = try await receiver.visibleRecords(owner: credential.device, collection: "transcript")
            XCTAssertEqual(records.count, 1, "The older archived duplicate must not retract the representative.")
        }
        // Publish a host body through an allowed export, then move the same export.
        let hostExport = home.appendingPathComponent(".grok/agent-host-daemon/projects/open/agent-transcripts/\(legacyID)/\(legacyID).jsonl")
        let excludedExport = home.appendingPathComponent(".grok/agent-host-daemon/projects/blocked/agent-transcripts/\(legacyID)/\(legacyID).jsonl")
        try FileManager.default.createDirectory(at: hostExport.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: excludedExport.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: old).write(to: hostExport)
        let activeCard = try String(contentsOf: card, encoding: .utf8)
            .replacingOccurrences(of: "\"isArchived\":true", with: "\"isArchived\":false")
            .replacingOccurrences(of: "1799999900000", with: "1800000000000")
        try activeCard.write(to: card, atomically: true, encoding: .utf8)
        _ = try await index.upsertSession(CursorSessionAdapter().extractMetadata(fileURL: card))
        let hostPolicy = DeviceSyncPreferences(excludedDirectories: ["~/.grok/agent-host-daemon/projects/blocked"],
                                               syncSessions: true, shareTranscripts: true, prepushTranscripts: true)
        try await share.synchronize(index: index, generation: 3, preferences: hostPolicy)
        try await FileManager.default.moveItem(at: hostExport, to: excludedExport)
        try await share.synchronize(index: index, generation: 4, preferences: hostPolicy)
        try await receiver.pull()
        let afterMove = try await receiver.visibleRecords(owner: credential.device, collection: "transcript")
        XCTAssertTrue(afterMove.isEmpty, "A published body moved into an excluded folder must be retracted.")
        let restoredID = "aabbccdd-0000-4000-8000-000000000044"
        let missingCard = home.appendingPathComponent(".grok/agent-host-daemon/sessions/\(restoredID)/meta.json")
        let fallback = home.appendingPathComponent(".cursor/projects/example/agent-transcripts/\(restoredID)/\(restoredID).jsonl")
        for url in [missingCard, fallback] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try activeCard.replacingOccurrences(of: legacyID, with: restoredID)
            .replacingOccurrences(of: "host-native", with: "migrated-from-renderer-cas")
            .write(to: missingCard, atomically: true, encoding: .utf8)
        let missingRow = try CursorSessionAdapter().extractMetadata(fileURL: missingCard)
        _ = try await index.upsertSession(missingRow)
        func drain(_ generation: UInt64) async throws {
            for _ in 0..<10 {
                try await share.synchronize(index: index, generation: generation, preferences: hostPolicy)
                if await !share.hasPendingPublication() { return }
            }
            XCTFail("Zero-budget prepush did not advance its cursor")
        }
        try await drain(5)
        try #"{"role":"assistant","message":{"content":[{"type":"text","text":"fallback A"}]}}"#
            .write(to: fallback, atomically: true, encoding: .utf8)
        // Leave the metadata row untouched when the fallback is restored.
        try await drain(6)
        try await receiver.pull()
        let fallbackRecords = try await receiver.visibleRecords(owner: credential.device, collection: "transcript")
        XCTAssertEqual(fallbackRecords.count, 1)
        let stamp = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: fallback.path)[.modificationDate] as? Date)
        let file = try FileHandle(forWritingTo: fallback)
        try file.write(contentsOf: Data(#"{"role":"assistant","message":{"content":[{"type":"text","text":"fallback B"}]}}"#.utf8))
        try file.close()
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: fallback.path)
        clock.advance()
        try await drain(6)
        try await receiver.pull()
        let restoredReader = DeviceSyncTranscriptService(engine: receiver, homeDirectory: home.path, clock: { clock.now })
        let updated = await restoredReader.remoteTranscript(sessionID: restoredID, device: credential.device, waitUpTo: .zero, provider: .cursor)
        guard case let .available(transcript) = updated else { return XCTFail("The fallback body was lost") }
        XCTAssertEqual(transcript.messages.map(\.text), ["fallback B"])

        await sender.stop()
        await receiver.stop()
    }

    func testUncachedTranscriptWakesBothLoopsWithoutWaitingForIdleMaintenance() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = engine(root, "first", vault: DeviceSyncTestVault())
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Second")
        let secondID = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        try await first.ensureCollections([SyncTranscript.collection, SyncTranscript.requestCollection])
        _ = try await first.start()
        _ = try await second.start()

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let index = try SessionIndexStore(url: root.appendingPathComponent("transcript-wakeup.sqlite3"))
        let source = SessionSummary(provider: .codex, sessionID: "example", lastActiveAt: now,
                                    sourcePath: "/Users/example/session.jsonl")
        _ = try await index.upsertSession(source)
        let read = DeviceSyncTranscriptService(engine: first, homeDirectory: "/Users/example", clock: { now })
        let share = DeviceSyncTranscriptService(engine: second, homeDirectory: "/Users/example", clock: { now }, load: { row in
            let text = row.lastActiveAt == now ? "Example transcript" : "Updated transcript"
            return TranscriptWindow(messages: [.init(seq: 0, role: .user, text: text, timestamp: nil)],
                textTruncated: [false], textBytes: [text.utf8.count], totalMessageCount: 1,
                nextFrom: nil, reasons: [], bytesRead: Int64(text.utf8.count), fileBytes: Int64(text.utf8.count))
        })
        func startLoop(_ service: DeviceSyncTranscriptService, index: SessionIndexStore?,
                       preferences: DeviceSyncPreferences) async throws -> Task<Void, Error> {
            let ready = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let task = Task {
                defer { ready.continuation.finish() }
                for await event in await service.synchronizationEvents(idleInterval: .seconds(60)) {
                    try await service.synchronize(index: index, generation: 1, preferences: preferences, event: event)
                    ready.continuation.yield(())
                }
            }
            var iterator = ready.stream.makeAsyncIterator()
            if await iterator.next() == nil { try await task.value }
            return task
        }
        let reader = try await startLoop(read, index: nil, preferences: .default)
        defer { reader.cancel() }
        let responder = try await startLoop(share, index: index, preferences: .init(shareTranscripts: true))
        defer { responder.cancel() }
        let before = try await first.visibleRecords(owner: secondID, collection: SyncTranscript.collection)
        XCTAssertTrue(before.isEmpty)
        let start = ContinuousClock.now
        let result = await read.remoteTranscript(sessionID: source.sessionID, device: secondID, waitUpTo: .seconds(4))
        let elapsed = start.duration(to: .now)
        // No pre-push. Reopening after a metadata update must replace the
        // first response even though its retention period has not elapsed.
        let advanced = SessionSummary(provider: .codex, sessionID: source.sessionID,
                                      lastActiveAt: now.addingTimeInterval(10), sourcePath: source.sourcePath)
        _ = try await index.upsertSession(advanced)
        let updated = await read.remoteTranscript(sessionID: source.sessionID, device: secondID,
                                                  waitUpTo: .seconds(5), summary: advanced)
        guard case let .available(newBody) = updated else { return XCTFail("No updated transcript arrived") }
        XCTAssertEqual(newBody.messages.map(\.text), ["Updated transcript"])
        reader.cancel()
        responder.cancel()
        _ = await reader.result
        _ = await responder.result
        await first.stop()
        await second.stop()
        guard case let .available(body) = result else { return XCTFail("No transcript arrived within the on-demand wait") }
        XCTAssertEqual(body.messages.map(\.text), ["Example transcript"])
        print("Uncached loopback transcript: \(elapsed)")
    }

    func testLargeIndexPrepushBuffersOnlySharedWindowAndYieldsAfterOneRowAtZeroBudget() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let device = engine(root, "bounded-prepush", vault: DeviceSyncTestVault())
        let draft = try await device.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await device.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        try await device.ensureCollections(["transcript", "request"])

        actor Reads {
            var ids: [String] = []
            func record(_ id: String) { ids.append(id) }
        }
        let reads = Reads()
        let database = root.appendingPathComponent("bounded-index.sqlite3")
        let index = try SessionIndexStore(url: database)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for start in stride(from: 0, to: 20_000, by: 500) {
            let batch: [SessionIndexStore.IndexBatchEntry] = (start..<start + 500).map { number in
                let id = "fixture-\(number)"
                let path = "/Users/example/sessions/\(id).jsonl"
                let activity = number < 300 ? now.addingTimeInterval(-Double(number)) : now.addingTimeInterval(-100 * 86_400)
                let row = SessionSummary(provider: .codex, sessionID: id, lastActiveAt: activity, sourcePath: path)
                return .init(summary: row, pathHash: id, path: path, provider: .codex,
                             mtimeNanos: 1, size: 1, excerpts: nil)
            }
            try await index.applyIndexBatch(batch)
        }

        let service = DeviceSyncTranscriptService(engine: device, homeDirectory: "/Users/example", clock: { now },
            load: { row in await reads.record(row.sessionID); return nil },
            sessionReader: SessionReviewIndex(databaseURL: database), prepushBudget: .zero)
        let policy = DeviceSyncPreferences(shareTranscripts: true, prepushTranscripts: true)
        let timer = ContinuousClock()
        let start = timer.now
        try await service.synchronize(index: index, generation: 1, preferences: policy)
        let elapsed = start.duration(to: timer.now)
        let buffered = await service.prepushBufferedCandidates
        let first = await reads.ids
        print("Prepush 20000/300 first tick: \(elapsed), \(buffered) buffered summaries, \(first.count) body reads")
        XCTAssertLessThanOrEqual(buffered, 300)
        let prepared = await service.prepushPreparedCandidates
        XCTAssertEqual(prepared, 300)
        XCTAssertEqual(first, ["fixture-0"])

        try await service.synchronize(index: index, generation: 2, preferences: policy)
        let second = await reads.ids
        XCTAssertEqual(second, ["fixture-0", "fixture-1"], "The next tick must resume without starting over.")
        let afterGeneration = await service.prepushBufferedCandidates
        XCTAssertLessThanOrEqual(afterGeneration, 300)
        let preparedAfterGeneration = await service.prepushPreparedCandidates
        XCTAssertEqual(preparedAfterGeneration, prepared, "Resume from the buffered page rather than loading it again.")
        let budgetReads = Reads()
        let budgeted = DeviceSyncTranscriptService(engine: device, homeDirectory: "/Users/example", clock: { now },
            load: { row in await budgetReads.record(row.sessionID); return nil },
            sessionReader: SessionReviewIndex(databaseURL: database), prepushBudget: .nanoseconds(1))
        try await budgeted.synchronize(index: index, generation: 1, preferences: policy)
        let afterPreparation = await budgetReads.ids
        XCTAssertEqual(afterPreparation, [], "The index read used the slice; defer body work to the next tick.")
        let pending = await budgeted.hasPendingPublication()
        XCTAssertTrue(pending)
        try await budgeted.synchronize(index: index, generation: 1, preferences: policy)
        let afterResume = await budgetReads.ids
        XCTAssertEqual(afterResume, ["fixture-0"])
        // Move another 250 rows into the window to exercise a genuine
        // second SQL page, without creating files or invoking the body loader.
        for number in 300..<550 {
            let id = "fixture-\(number)"
            _ = try await index.upsertSession(.init(provider: .codex, sessionID: id,
                lastActiveAt: now.addingTimeInterval(-Double(number)),
                sourcePath: "/Users/example/sessions/\(id).jsonl"))
        }
        let paged = DeviceSyncTranscriptService(engine: device, homeDirectory: "/Users/example", clock: { now },
                                               sessionReader: SessionReviewIndex(databaseURL: database))
        let excluded = DeviceSyncPreferences(excludedDirectories: ["/Users/example"],
                                             shareTranscripts: true, prepushTranscripts: true)
        for _ in 0..<8 {
            try await paged.synchronize(index: index, generation: 3, preferences: excluded)
            let retained = await paged.prepushBufferedCandidates
            XCTAssertLessThanOrEqual(retained, 500)
            if await !paged.hasPendingPublication() { break }
        }
        let acrossPages = await paged.prepushPreparedCandidates
        XCTAssertEqual(acrossPages, 550)
        await device.stop()
    }

    func testTranscriptPrepush500LogsChecksOnlyFiveChangedLogs() async throws {
        actor Reads {
            var files = 0
            var bytes = 0

            func load(_ row: SessionSummary) throws -> TranscriptWindow? {
                let data = try Data(contentsOf: URL(fileURLWithPath: row.sourcePath))
                files += 1
                bytes += data.count
                let lines = data.split(separator: 0x0A)
                let text = String(decoding: lines.last ?? Data(), as: UTF8.self)
                return TranscriptWindow(messages: [.init(seq: 0, role: .user, text: text, timestamp: nil)],
                    textTruncated: [false], textBytes: [text.utf8.count], totalMessageCount: 1,
                    nextFrom: nil, reasons: [], bytesRead: Int64(data.count), fileBytes: Int64(data.count))
            }

            func take() -> (files: Int, bytes: Int) {
                defer { files = 0; bytes = 0 }
                return (files, bytes)
            }
        }

        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let device = engine(root, "first", vault: DeviceSyncTestVault())
        let draft = try await device.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await device.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        try await device.ensureCollections(["transcript", "request"])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let index = try SessionIndexStore(url: root.appendingPathComponent("benchmark-sessions.sqlite3"))
        let measurement = Reads()
        let load: DeviceSyncTranscriptService.Loader = { try await measurement.load($0) }
        // Every excerpt exceeds this tiny publication budget. This exercises
        // the old reparse path for a session whose body never entered the writer.
        let service = DeviceSyncTranscriptService(engine: device, homeDirectory: root.path,
                                                  byteBudget: 64, clock: { now }, load: load)
        let policy = DeviceSyncPreferences(shareTranscripts: true, prepushTranscripts: true)
        let sample = Data(String(repeating: "{\"text\":\"" + String(repeating: "x", count: 246) + "\"}\n", count: 4_096).utf8)
        for number in 0..<500 {
            let path = root.appendingPathComponent("log-\(number).jsonl")
            try sample.write(to: path)
            _ = try await index.upsertSession(.init(provider: .codex, sessionID: "session-\(number)",
                lastActiveAt: now.addingTimeInterval(-Double(number)), sourcePath: path.path))
        }
        var warmTicks = 0
        repeat {
            try await service.synchronize(index: index, generation: 1, preferences: policy)
            warmTicks += 1
            if warmTicks >= 100 { return XCTFail("Backfill never finished") }
        } while await service.hasPendingPublication()
        let warm = await measurement.take()
        XCTAssertEqual(warm.files, 500)
        XCTAssertEqual(warm.bytes, 500 * sample.count)

        let changed = sample + Data("{\"text\":\"edited\"}\n".utf8)
        for number in 0..<5 {
            try changed.write(to: root.appendingPathComponent("log-\(number).jsonl"))
        }
        let timer = ContinuousClock()
        let floor = now.addingTimeInterval(-Double(SyncSession.retainedSeconds))
        func legacyCycle(_ offset: Int) async throws -> Int {
            let page = try await index.summaryPage(since: floor, excludingProviderVariantPrefix: "auto-review:",
                                                   offset: offset, limit: 8)
            for row in page.summaries {
                if let window = try await load(row) {
                    let active = try XCTUnwrap(row.lastActiveAt.flatMap(SyncQuota.seconds))
                    let body = SyncTranscript.Body(key: .init(provider: row.provider, id: row.sessionID),
                                                   active: active, window: window)
                    XCTAssertGreaterThan(try body.wire.encoded().count, 64)
                }
            }
            return offset + page.summaries.count
        }
        let legacyStart = timer.now
        var offset = try await legacyCycle(0)
        let legacyCycleTime = legacyStart.duration(to: timer.now)
        let legacyTick = await measurement.take()
        XCTAssertEqual(legacyTick.files, 8)
        while offset < 500 { offset = try await legacyCycle(offset) }
        let legacyPassTime = legacyStart.duration(to: timer.now)
        let legacyRest = await measurement.take()

        let start = timer.now
        try await service.synchronize(index: index, generation: 2, preferences: policy)
        let elapsed = start.duration(to: timer.now)
        let incremental = await measurement.take()
        XCTAssertEqual(incremental.files, 5)
        XCTAssertEqual(incremental.bytes, 5 * changed.count)

        let idleStart = timer.now
        try await service.synchronize(index: index, generation: 2, preferences: policy)
        let idleTime = idleStart.duration(to: timer.now)
        let idle = await measurement.take()
        XCTAssertEqual(idle.bytes, 0)
        XCTAssertEqual(idle.files, 0)
        print("Transcript prepush 500/5: legacy tick \(legacyCycleTime), \(legacyTick.bytes) bytes; legacy pass \(legacyPassTime), \(legacyTick.bytes + legacyRest.bytes) bytes; revised tick \(elapsed), \(incremental.bytes) bytes; idle \(idleTime), \(idle.bytes) bytes")
        await device.stop()
    }

    func testUsageIncrementalPublicationBenchmark100kThroughLoopbackRelay() async throws {
        guard ProcessInfo.processInfo.environment["VIBEBAR_SYNC_USAGE_BENCHMARK"] == "1" else {
            throw XCTSkip("Set VIBEBAR_SYNC_USAGE_BENCHMARK=1 to run the 100,000-event benchmark")
        }
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let device = engine(root, "first", vault: DeviceSyncTestVault())
        let draft = try await device.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await device.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ledger = try UsageEventLedger(url: root.appendingPathComponent("benchmark-ledger.sqlite3"))
        let home = root.appendingPathComponent("first").path
        func publisher() -> SyncUsagePublisher {
            .init(ledger: ledger, engine: device, homeDirectory: home, clock: { now })
        }
        func event(_ number: Int, _ date: Date, tokens: Int = 43) -> PricedUsageEvent {
            let parsed = CostUsageScanCache.ParsedEvent(date: date, model: "gpt-5",
                input: tokens, output: 9, cache: 0, sessionId: "benchmark", harness: .codex,
                projectPath: "/example/work", nativeIdentity: UsageNativeIdentity("response", "benchmark-\(number)"))
            return .init(event: parsed, costMicros: 4)
        }
        let start = now.addingTimeInterval(-29 * 86_400)
        for part in 0..<100 {
            let pieces = (part * 1000..<(part + 1) * 1000).map { number in
                event(number, start.addingTimeInterval(Double(number * 25)))
            }
            try await ledger.ingest(.init(tool: .codex, filePath: root.appendingPathComponent("fixture-\(part)").path,
                                          mtime: now, size: 500, events: pieces, usageParserVersion: 1))
        }
        let before = try await ledger.summary(.init(range: DateInterval(start: start, end: now), devices: .local))
        XCTAssertEqual(before.requests, 100_000)
        let warm = publisher()
        try await warm.publish()

        try await ledger.ingest(.init(tool: .codex, filePath: root.appendingPathComponent("mutations-A").path, mtime: now,
            size: 1, events: [event(100_000, now.addingTimeInterval(-3 * 86_400))], usageParserVersion: 1))
        let timer = ContinuousClock()
        let baselineStart = timer.now
        let eachRunScansAllHours = publisher()
        try await eachRunScansAllHours.publish()
        let baseline = baselineStart.duration(to: timer.now)
        let baselineState = try await device.usagePublicationState()
        XCTAssertTrue(baselineState.complete)

        try await ledger.ingest(.init(tool: .codex, filePath: root.appendingPathComponent("mutations-B").path, mtime: now,
            size: 1, events: [event(100_001, now.addingTimeInterval(-4 * 86_400))], usageParserVersion: 1))
        let incrementalStart = timer.now
        try await eachRunScansAllHours.publish()
        let incremental = incrementalStart.duration(to: timer.now)
        let after = try await device.usagePublicationState()
        let touched = Set(after.receipts.keys).filter { after.receipts[$0]?.digest != baselineState.receipts[$0]?.digest }
        XCTAssertEqual(touched.count, 1)
        XCTAssertLessThan(incremental, baseline)
        print("Usage publication, 100k seeded events: full pass \(baseline), one changed hour \(incremental)")
        await device.stop()
    }

    private func incompleteUsageResetGroup(readers: Int) async throws
        -> (LocalDeviceSyncRelay, DeviceSyncEngine, [DeviceSyncEngine], String) {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        let host = engine(root, "host", vault: DeviceSyncTestVault())
        let draft = try await host.prepareBootstrap()
        try await host.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin,
                                 recoverySaved: true, collections: ["device", "usage"])

        func join(_ name: String, kind: SyncDeviceKind) async throws -> (DeviceSyncEngine, String) {
            let peer = engine(root, name, vault: DeviceSyncTestVault())
            let code = try await host.announcePairing()
            let check = try await peer.join(code: code, name: name, kind: kind)
            let id = try await host.approvePairing(code: code, matchingCheck: check)
            try await peer.completeJoin()
            return (peer, id)
        }

        var observers: [DeviceSyncEngine] = []
        for index in 0..<readers {
            let (observer, _) = try await join("Observer \(index)", kind: .full)
            observers.append(observer)
        }
        let (source, id) = try await join("Source", kind: .source)
        let payload = usage(8)
        try await source.submit(collection: "usage", changes: [
            .init(identifier: try XCTUnwrap(payload["id"]?.text), payload: payload)
        ])
        // Readers must first drain the complete head. A single drain of
        // both commits sees only the in-progress reset.
        for reader in [host] + observers {
            try await reader.pull()
        }
        try await source.submit(collection: "usage", changes: [], reset: true, complete: false)
        for reader in [host] + observers {
            try await reader.pull()
            let scope = SyncScope(workspace: relay.workspace, collection: "usage", owner: id)
            let verified = try await reader.store.head(scope, phase: .staged)
            let visible = try await reader.visibleRecords(owner: id, collection: "usage")
            XCTAssertEqual(verified?.complete, false)
            XCTAssertEqual(visible, [payload])
        }
        return (relay, host, observers, id)
    }

    func testRevokeClearsRevokerVisibleUsageAtIncompleteLast() async throws {
        let (relay, host, _, source) = try await incompleteUsageResetGroup(readers: 0)
        defer { relay.kill() }
        let revision = await host.collectionRevision("usage")
        try await host.revoke(device: source)
        let visible = try await host.visibleRecords(owner: source, collection: "usage")
        let nextRevision = await host.collectionRevision("usage")
        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(nextRevision, revision + 1)
    }

    func testRevocationPullNotifiesUsageSubscriberAndClearsDerivedRows() async throws {
        let (relay, host, observers, source) = try await incompleteUsageResetGroup(readers: 1)
        defer { relay.kill() }
        let reader = try XCTUnwrap(observers.first)
        let now = Date(timeIntervalSince1970: 1_796_698_801)
        _ = try await reader.indexVisibleUsage(identityBatch: [], floors: [:], now: now)
        let db = try await reader.store.db()
        let countRemoteRows = {
            try db.all("SELECT COUNT(*) FROM usage_remote_events WHERE device=?", [.text(source)]).first?.first?.int
        }
        XCTAssertEqual(try countRemoteRows(), 1)

        let notified = expectation(description: "Usage subscriber reindexed revoked stream")
        let stream = await reader.collectionChanges(in: ["usage"])
        let subscriber = Task {
            var iterator = stream.makeAsyncIterator()
            guard await iterator.next() != nil else { return false }
            defer { notified.fulfill() }
            let (_, changed) = try await reader.indexVisibleUsage(identityBatch: nil, floors: [:], now: now)
            return changed
        }
        defer { subscriber.cancel() }
        try await host.revoke(device: source)
        try await reader.pull()
        await fulfillment(of: [notified], timeout: 2)
        subscriber.cancel()
        let reindexed = try await subscriber.value
        let visible = try await reader.visibleRecords(owner: source, collection: "usage")
        XCTAssertTrue(reindexed)
        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(try countRemoteRows(), 0)
        XCTAssertTrue(try db.all("SELECT head FROM usage_index_heads WHERE owner=?", [.text(source)]).isEmpty)
    }

    func testRealRelayPairingWritesRestartRevocationAndRecovery() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let firstVault = DeviceSyncTestVault()
        let first = engine(root, "first", vault: firstVault)
        let second = engine(root, "second", vault: DeviceSyncTestVault())
        let sourceVault = DeviceSyncTestVault()
        var source = engine(root, "source", vault: sourceVault)
        let rescue = engine(root, "rescue", vault: DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true,
                                  collections: ["device", "usage", "future-collection"])

        let secondCode = try await first.announcePairing()
        let secondCheck = try await second.join(code: secondCode, name: "Second")
        let pendingSecond = try await first.pairingRequest(code: secondCode)
        XCTAssertEqual(pendingSecond.check, secondCheck)
        XCTAssertEqual(pendingSecond.kind, .full)
        let secondID = try await first.approvePairing(code: secondCode, matchingCheck: secondCheck)
        try await second.completeJoin()

        let sourceCode = try await first.announcePairing()
        let sourceCheck = try await source.join(code: sourceCode, name: "Source", kind: .source)
        let sourceID = try await first.approvePairing(code: sourceCode, matchingCheck: sourceCheck)
        try await source.completeJoin()

        let identifier = "-/codex/2026-12-08T03/0"
        try await source.submit(collection: "usage", changes: [.init(identifier: identifier, payload: usage(3))])
        try await source.sendHeartbeat(heartbeat())
        try await second.pull()
        let initial = try await second.visibleRecords(owner: sourceID, collection: "usage")
        XCTAssertEqual(initial, [usage(3)])
        let states = await second.snapshot
        XCTAssertEqual(states.devices[sourceID], .current)
        await second.stop()
        _ = try await second.start(automaticPull: false)
        let baseline = await second.snapshot
        XCTAssertEqual(baseline.devices[sourceID], .current)
        let sourceVisible = try await source.visibleRecords(owner: sourceID, collection: "usage")
        XCTAssertTrue(sourceVisible.isEmpty)

        try await source.submit(collection: "usage", changes: [.init(identifier: identifier, payload: usage(4))])
        try await second.pull()
        let replaced = try await second.visibleRecords(owner: sourceID, collection: "usage")
        XCTAssertEqual(replaced, [usage(4)])
        try await source.submit(collection: "usage", changes: [.init(identifier: identifier, payload: nil)])
        try await second.pull()
        let deleted = try await second.visibleRecords(owner: sourceID, collection: "usage")
        XCTAssertTrue(deleted.isEmpty)

        try await first.submit(collection: "future-collection",
                               changes: [.init(identifier: "future", payload: .object(["future": .int(7)]))])
        try await second.pull()
        let future = try await second.visibleRecords(owner: credential.device, collection: "future-collection")
        XCTAssertTrue(future.isEmpty)

        let sameIdentity = engine(root, "first", vault: firstVault)
        do {
            _ = try await sameIdentity.start(automaticPull: false)
            XCTFail("A second engine opened the same identity")
        } catch SyncStoreError.identityInUse {
            let snapshot = await sameIdentity.snapshot
            XCTAssertEqual(snapshot.local, .incomplete)
        }

        let cloned = engine(root, "cloned-source", vault: sourceVault)
        let loadedSource = await source.context
        let sourceContext = try XCTUnwrap(loadedSource)
        try await cloned.store.install(try XCTUnwrap(sourceContext.pin),
            metadata: [("configuration", sourceContext.configuration.wire)])
        _ = try await cloned.start(automaticPull: false)
        do {
            try await cloned.submit(collection: "usage", changes: [.init(identifier: identifier, payload: usage(99))])
            XCTFail("The copied identity replaced an existing head")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "identity_in_use")
        }
        let clonedState = await cloned.snapshot
        XCTAssertEqual(clonedState.local, .identityInUse)
        await cloned.stop()

        relay.kill()
        do {
            try await source.submit(collection: "usage", changes: [.init(identifier: identifier, payload: usage(8))])
            XCTFail("A stopped Relay acknowledged a commit")
        } catch SyncRelayError.unavailable {}
        await source.stop()
        try relay.start()
        try await first.revoke(device: secondID)
        source = engine(root, "source", vault: sourceVault)
        _ = try await source.start(automaticPull: false)
        try await first.pull()
        let afterRestart = try await first.visibleRecords(owner: sourceID, collection: "usage")
        XCTAssertEqual(afterRestart, [usage(8)])
        let revocation = await first.snapshot
        XCTAssertEqual(revocation.devices[secondID], .revoked)
        do {
            try await second.pull()
            XCTFail("Revoked device retained its bearer")
        } catch SyncRelayError.unauthorized {}
        let rejected = await second.snapshot.local
        XCTAssertEqual(rejected.rawValue, "rejected")

        try await source.submit(collection: "usage", changes: [], reset: true, complete: false)
        try await first.pull()
        let duringReset = try await first.visibleRecords(owner: sourceID, collection: "usage")
        XCTAssertEqual(duringReset, [usage(8)])
        try await source.submit(collection: "usage", changes: [.init(identifier: identifier, payload: usage(9))])
        try await source.rotateToken()

        let recovered = try await rescue.prepareRecovery(code: draft.recoveryCode, workspace: relay.workspace, origin: relay.origin)
        XCTAssertEqual(Set(recovered.activeDevices.keys), Set([credential.device, sourceID]))
        try await rescue.completeRecovery(recovered, keeping: [sourceID])
        let visibleAfterRecovery = try await rescue.visibleRecords(owner: sourceID, collection: "usage")
        XCTAssertEqual(visibleAfterRecovery, [usage(9)])
        try await source.pull()
        _ = try await rescue.start()
        try await source.submit(collection: "usage", changes: [.init(identifier: identifier, payload: usage(10))])
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        var afterRecoveryWrite: [SyncJSON] = []
        while clock.now < deadline {
            afterRecoveryWrite = try await rescue.visibleRecords(owner: sourceID, collection: "usage")
            if afterRecoveryWrite == [usage(10)] { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(afterRecoveryWrite, [usage(10)])
        await source.stop()
        await first.stop()
        await second.stop()
        await rescue.stop()
    }

    func testLoopbackPolicySurvivesCancellationAtResponseHeaders() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let original = engine(root, "first", vault: DeviceSyncTestVault())
        let draft = try await original.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await original.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        await original.stop()
        let client = try SyncRelayClient(origin: relay.origin)
        let workspace = relay.workspace
        for status in [401, 403] {
            if status == 403 { try await relay.setSuspended(true) }
            let token = status == 401 ? Data(count: 32) : credential.token
            let request = Task {
                try await SyncRelayClient.$afterResponseHeaders.withValue({ code in
                    XCTAssertEqual(code, status)
                    withUnsafeCurrentTask { $0?.cancel() }
                }) {
                    try await client.changes(workspace, token: token, after: "0", wait: 0)
                }
            }
            do {
                _ = try await request.value
                XCTFail("Expected policy response")
            } catch {
                XCTAssertTrue(request.isCancelled)
                XCTAssertEqual(error as? SyncRelayError, status == 401 ? .unauthorized : .workspaceSuspended)
            }
        }
    }

    func testSilentLoopbackLongPollHitsResourceTimeout() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let original = engine(root, "first", vault: DeviceSyncTestVault())
        let draft = try await original.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await original.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        await original.stop()
        let client = try SyncRelayClient(origin: relay.origin, transport: SyncRelayClient.liveTransport(resourceTimeout: 1))
        let page = try await client.changes(relay.workspace, token: credential.token, after: "0", wait: 0)
        XCTAssertTrue(page.drained)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await client.changes(relay.workspace, token: credential.token, after: page.next)
            XCTFail("The idle 25-second poll should have timed out")
        } catch { XCTAssertEqual(error as? SyncRelayError, .unavailable) }
        let elapsed = start.duration(to: clock.now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(500))
        XCTAssertLessThan(elapsed, .seconds(5))
    }

    func testOfflineStartupResumesAgainstRestartedRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let vault = DeviceSyncTestVault()
        let original = engine(root, "first", vault: vault)
        let draft = try await original.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await original.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        await original.stop()

        relay.kill()
        let restarted = engine(root, "first", vault: vault)
        let offline = try await restarted.start()
        XCTAssertEqual(offline, .relayUnreachable)
        try relay.start()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while await restarted.snapshot.local == .relayUnreachable && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let online = await restarted.snapshot.local
        XCTAssertEqual(online, .unknown)
        await restarted.stop()
    }

    func testLeaveWithLockedVaultThenRejoinWithoutRevokingPeer() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let owner = engine(root, "owner", vault: DeviceSyncTestVault())
        let vault = DeviceSyncTestVault()
        let peer = engine(root, "peer", vault: vault)
        let draft = try await owner.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await owner.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)

        let code = try await owner.announcePairing()
        let check = try await peer.join(code: code, name: "Original peer")
        let oldID = try await owner.approvePairing(code: code, matchingCheck: check)
        try await peer.completeJoin()
        _ = try await peer.start()
        let before = await peer.context
        let oldAccount = try XCTUnwrap(before?.configuration.account)
        let oldToken = try XCTUnwrap(before?.identity.token)
        try await peer.submit(collection: "usage",
                              changes: [.init(identifier: "-/codex/2026-12-08T03/0", payload: usage(44))])

        vault.setLocked(true)
        let left = try await peer.leave()
        XCTAssertEqual(left, .keyRemovalDeferred)
        XCTAssertEqual(vault.accounts, [oldAccount])
        let local = await peer.snapshot.local
        let retained = try await peer.visibleRecords(owner: oldID, collection: "usage")
        XCTAssertEqual(local, .notConfigured)
        XCTAssertTrue(retained.isEmpty)
        await peer.stop()

        // Leaving is local. The Relay still accepts the obsolete device
        // until an owner explicitly revokes it.
        let client = try SyncRelayClient(origin: relay.origin, attempts: 1)
        _ = try await client.changes(relay.workspace, token: oldToken, after: "0", wait: 0)

        vault.setLocked(false)
        let restarted = engine(root, "peer", vault: vault)
        let unconfigured = try await restarted.start(automaticPull: false)
        XCTAssertEqual(unconfigured, .notConfigured)
        XCTAssertTrue(vault.accounts.isEmpty)
        let nextCode = try await owner.announcePairing()
        let nextCheck = try await restarted.join(code: nextCode, name: "Replacement peer")
        let newID = try await owner.approvePairing(code: nextCode, matchingCheck: nextCheck)
        try await restarted.completeJoin()
        XCTAssertNotEqual(oldID, newID)
        XCTAssertEqual(vault.accounts.count, 1)
        let ownerContext = await owner.context
        XCTAssertEqual(ownerContext?.pin?.latest?.devices[oldID]?.active, true)
        XCTAssertEqual(ownerContext?.pin?.latest?.devices[newID]?.active, true)
        let removed = try await restarted.leave()
        XCTAssertEqual(removed, .completed)
        XCTAssertTrue(vault.accounts.isEmpty)
        await owner.stop()
    }

    func testExclusiveOperationsWaitAndCancelInOrder() async throws {
        let root = try temporaryRoot()
        let engine = engine(root, "first", vault: DeviceSyncTestVault())
        let (entered, enteredSignal) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseSignal) = AsyncStream.makeStream(of: Void.self)
        let first = Task {
            try await engine.exclusive {
                enteredSignal.yield(())
                for await _ in release { break }
                return 1
            }
        }
        var enteredIterator = entered.makeAsyncIterator()
        _ = await enteredIterator.next()
        let second = Task { try await engine.exclusive { 2 } }
        let canceled = Task { try await engine.exclusive { 3 } }
        try await Task.sleep(for: .milliseconds(30))
        canceled.cancel()
        releaseSignal.yield(())
        let firstValue = try await first.value
        let secondValue = try await second.value
        XCTAssertEqual(firstValue, 1)
        XCTAssertEqual(secondValue, 2)
        do {
            _ = try await canceled.value
            XCTFail("A canceled operation ran")
        } catch is CancellationError {}
    }

    func testStoreFilesAreOwnerOnly() async throws {
        let root = try temporaryRoot()
        let directory = root.appendingPathComponent(".vibebar/sync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let store = SyncStore(homeDirectory: root.path)
        try await store.setMetadata("test", .bool(true))
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try mode(directory), 0o700)
        for file in ["sync.sqlite3", "sync.sqlite3-wal", "sync.sqlite3-shm"] {
            XCTAssertEqual(try mode(directory.appendingPathComponent(file)), 0o600, file)
        }
        await store.close()
    }

    func testDeviceTimestampIsPreservedAsOptionalDisplayData() throws {
        let value = heartbeat().merging(.object(["roster": .int(1), "interval": .int(600), "heads": .object([:]),
                                                  "at": .int(1_796_698_800)]))
        XCTAssertEqual(try SyncUsage.validateDevice(value)["at"], .int(1_796_698_800))
    }

    func testUnknownSchemaAndConfiguredMissingKeys() async throws {
        let root = try temporaryRoot()
        let sync = root.appendingPathComponent(".vibebar/sync", isDirectory: true)
        try FileManager.default.createDirectory(at: sync, withIntermediateDirectories: true)
        let path = sync.appendingPathComponent("sync.sqlite3")
        do {
            let db = try SyncDatabase(url: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            try db.exec("CREATE TABLE future (id INT); PRAGMA user_version=99")
        }
        let before = try Data(contentsOf: path)
        do {
            try await SyncStore(homeDirectory: root.path).open()
            XCTFail("Opened an unknown schema")
        } catch SyncStoreError.schema(99) {}
        XCTAssertEqual(try Data(contentsOf: path), before)

        let identity = SyncIdentityStore(backend: DeviceSyncTestVault().backend)
        let absent = await identity.availability(account: nil)
        let inaccessible = await identity.availability(account: UUID().uuidString)
        XCTAssertEqual(absent, .notConfigured)
        XCTAssertEqual(inaccessible, .keysUnavailable)
        let unavailable = engine(root, "unavailable", vault: DeviceSyncTestVault())
        let config = try DeviceSyncEngine.Configuration(account: UUID().uuidString.lowercased(),
            workspace: UUID().uuidString.lowercased(), device: UUID().uuidString.lowercased(),
            origin: SyncRelayOrigin("https://relay.example.invalid"), kind: .full, phase: .member, genesis: nil)
        try await unavailable.store.setMetadata("configuration", config.wire)
        do {
            _ = try await unavailable.prepareBootstrap()
            XCTFail("A configured identity with missing keys generated a replacement")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "keys_unavailable")
        }
        let unavailableState = await unavailable.snapshot
        XCTAssertEqual(unavailableState.local, .keysUnavailable)
        await unavailable.stop()
    }
}

/// The host's "disabled" switch a test flips while the engine runs.
private final class ViewerSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func set(_ value: Bool) { lock.lock(); on = value; lock.unlock() }
}
