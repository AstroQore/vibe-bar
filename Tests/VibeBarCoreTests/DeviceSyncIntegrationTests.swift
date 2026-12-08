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
            import sys
            from vibebar_relay.app import RelayHTTPServer
            from vibebar_relay.config import RelayIdentity
            from vibebar_relay.store import RelayStore
            store = RelayStore("relay.sqlite3")
            path = pathlib.Path("workspace")
            if not path.exists():
                path.write_text(store.create_workspace("Synthetic Device Sync"))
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
        let ready = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            .split(whereSeparator: \.isWhitespace)
        guard ready.count == 2, let port = Int(ready[0]) else { throw SyncProtocolError("relay_start_failed") }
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

    private func engine(_ root: URL, _ name: String, vault: DeviceSyncTestVault) -> DeviceSyncEngine {
        DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                         vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1)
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
        XCTAssertEqual(receiptState.receipts.count, 1)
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

        // The same native response on this Mac wins, even if the other Mac reruns its parser.
        try await secondLedger.ingest(batch(tokens: 11, revision: 2))
        try await b.mergeVisibleUsage()
        let copied = try await secondLedger.summary(filter)
        XCTAssertEqual(copied, aLocal)
        try await secondLedger.ingest(batch(tokens: 19, revision: 3))
        try await b.mergeVisibleUsage()
        let localCopy = try await secondLedger.summary(filter)
        let suppressed = try await secondLedger.summary(onlyA)
        XCTAssertEqual(localCopy.realTotalTokens, 23)
        XCTAssertEqual(suppressed.requests, 0)
        try await secondLedger.eraseAll()

        try await firstLedger.ingest(batch(tokens: 31, revision: 3))
        try await a.publish(preferences: .init(excludedDirectories: ["/example/private"]))
        try await second.pull()
        try await b.mergeVisibleUsage()
        let updated = try await secondLedger.requestPage(onlyA, pageSize: 5)
        XCTAssertEqual(updated.rows.first?.totalTokens, 35)
        XCTAssertNil(updated.rows.first?.syncedProjectPath)
        try await firstLedger.rollupAndPrune(now: now.addingTimeInterval(32 * 86_400), retentionDays: 0)
        let detail = try await firstLedger.usageSyncPage(from: filter.range.start, to: filter.range.end, pageSize: 5)
        XCTAssertTrue(detail.events.isEmpty)
        try await a.publish(preferences: .default)
        try await second.pull()
        try await b.mergeVisibleUsage()
        let archive = try await secondLedger.requestPage(onlyA, pageSize: 5)
        XCTAssertEqual(archive.rows.first?.syncedProjectPath, "/example/private/work")
        XCTAssertEqual(archive.rows.first?.totalTokens, 35)
        try await a.publish(preferences: .init(excludedDirectories: ["/example/private"]))
        try await second.pull()
        try await b.mergeVisibleUsage()
        let privateArchive = try await secondLedger.requestPage(onlyA, pageSize: 5)
        XCTAssertNil(privateArchive.rows.first?.syncedProjectPath)
        XCTAssertEqual(privateArchive.rows.first?.totalTokens, 35)
        let record = try await first.usagePublicationState()
        let id = try XCTUnwrap(record.receipts.keys.first)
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
        XCTAssertEqual(baseline.devices[sourceID], .unknown)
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
            XCTAssertEqual(snapshot.local, .identityInUse)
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
