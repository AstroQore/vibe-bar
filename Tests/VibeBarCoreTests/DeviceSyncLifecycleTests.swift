import Foundation
import XCTest
@testable import VibeBarCore

private final class ManualDeviceSyncTime: @unchecked Sendable {
    private struct Sleeper {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var elapsed: Duration = .zero
    private var sleepers: [UUID: Sleeper] = [:]
    private var history: [Duration] = []

    var now: Duration { lock.withLock { elapsed } }
    var wall: Int64 { 1_900_000_000 + now.components.seconds }
    var waits: [Duration] { lock.withLock { history } }

    var timing: SyncPollTiming {
        SyncPollTiming(now: { self.now }, wallSeconds: { self.wall },
                       sleep: { try await self.sleep($0) }, jitter: { 1 }, slow: { false })
    }

    func advance(_ duration: Duration) {
        let ready = lock.withLock {
            elapsed += duration
            let ready = sleepers.filter { $0.value.deadline <= elapsed }
            for id in ready.keys { sleepers[id] = nil }
            return ready.values.map(\.continuation)
        }
        for waiter in ready { waiter.resume() }
    }

    private func sleep(_ delay: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let canceled = lock.withLock {
                    if Task.isCancelled { return true }
                    history.append(delay)
                    sleepers[id] = Sleeper(deadline: elapsed + delay, continuation: continuation)
                    return false
                }
                if canceled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let sleeper = self.lock.withLock { self.sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }
}

private actor InMemoryDeviceSyncRelay {
    let now: @Sendable () -> Int64
    private var feed: [SyncJSON] = []
    var status = 200
    var retryAfter: String?
    private(set) var requests = 0
    private(set) var longPolls = 0
    private(set) var immediateRequests = 0
    private var heldImmediate: AsyncStream<Void>?

    private let pageSize: Int?
    private var sealedJoin: SyncJSON?
    private var sealedAccept: SyncJSON?
    private var admittedDevice: String?
    private var joiningTokenHash: String?
    private var latestRoster: SyncRoster?
    private var failingCursor: Int?
    private var drainFromCursor: Int?
    private(set) var joinCursors: [Int] = []
    private(set) var deliveredPositions: [Int] = []
    private(set) var acceptRequests = 0

    var endCursor: Int { feed.count }
    private(set) var admissionCursor: Int?

    init(now: @escaping @Sendable () -> Int64, pageSize: Int? = nil) {
        self.now = now
        self.pageSize = pageSize
    }

    func interruptJoin(at cursor: Int) { failingCursor = cursor }
    func drainJoiningFeed(from cursor: Int) { drainFromCursor = cursor }

    private func append(_ kind: SyncFeedPage.Kind, _ object: SyncJSON) {
        feed.append(.object(["type": .string(kind.rawValue), "sequence": .int(Int64(feed.count + 1)),
                             "ordinal": .int(0), "object": object]))
    }

    private func publish(_ body: SyncJSON, admission: Bool = false) throws -> [SyncJSONKey: SyncJSON] {
        let roster = try SyncRoster(XCTUnwrap(body["roster"]))
        if pageSize != nil {
            latestRoster = roster
            append(.roster, roster.wire)
            if admission { admissionCursor = endCursor }
            for packet in body["key_packets"]?.items ?? [] { append(.keyPacket, packet) }
        }
        return ["version": .int(roster.version), "hash": .string(roster.hash)]
    }

    private func page(from start: Int, request: URLRequest) throws -> SyncRelayClient.Response {
        let bearer = request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count)
        let tokenHash = try bearer.map { try SyncCrypto.tokenHash(SyncCrypto.binary(.string(String($0)), 32)) }
        let joining = tokenHash != nil && tokenHash == joiningTokenHash
        let device = joining ? admittedDevice : latestRoster?.devices.values.first { $0.kind == .full && $0.id != admittedDevice }?.id
        if joining {
            joinCursors.append(start)
            sealedAccept = nil
            if failingCursor == start {
                failingCursor = nil
                return .init(status: 503, body: Data())
            }
        }
        let end = joining && start == drainFromCursor ? feed.count : min(start + (pageSize ?? feed.count), feed.count)
        var changes: [SyncJSON] = []
        for index in start..<end {
            let change = feed[index]
            guard pageSize != nil else {
                changes.append(change)
                continue
            }
            let object = change["object"]
            switch change["type"]?.text {
            case "key_packet":
                guard object?["recipient"]?.text == device else { continue }
            case "head", "record":
                if joining {
                    guard let device, let name = object?["collection"]?.text,
                          latestRoster?.devices[device]?.reads(name) == true else { continue }
                }
            default: break
            }
            changes.append(change)
            if joining { deliveredPositions.append(index) }
        }
        return try reply(.object(["changes": .array(changes), "drained": .bool(end == feed.count),
                                  "next_after": .string(String(end))]))
    }

    func respond(status: Int, retryAfter: String? = nil) {
        self.status = status
        self.retryAfter = retryAfter
    }

    func holdNextImmediatePage(_ gate: AsyncStream<Void>) { heldImmediate = gate }

    func send(_ request: URLRequest) async throws -> SyncRelayClient.Response {
        switch request.url?.lastPathComponent {
        case "roster":
            let body = try SyncJSON.parse(XCTUnwrap(request.httpBody))
            return try reply(.object(publish(body)))
        case "approvals":
            let body = try SyncJSON.parse(XCTUnwrap(request.httpBody))
            sealedAccept = try XCTUnwrap(body["accept"])
            admittedDevice = try XCTUnwrap(body["device"]?.text)
            joiningTokenHash = try XCTUnwrap(body["token"]?.text)
            var receipt = try publish(body, admission: true)
            receipt["device"] = body["device"]
            return try reply(.object(receipt))
        case "join" where pageSize != nil && request.httpMethod == "PUT":
            sealedJoin = try SyncJSON.parse(XCTUnwrap(request.httpBody))
            return try .init(status: 201, body: SyncJSON.object(["accepted": .bool(true)]).encoded())
        case "join" where pageSize != nil:
            return try reply(XCTUnwrap(sealedJoin))
        case "accept" where pageSize != nil:
            acceptRequests += 1
            return try reply(XCTUnwrap(sealedAccept))
        case "commits":
            let body = try SyncJSON.parse(XCTUnwrap(request.httpBody))
            let head = try SyncHead(XCTUnwrap(body["head"]))
            let number = Int64(feed.count + 1)
            let objects = [head.wire] + (body["records"]?.items ?? [])
            feed.append(contentsOf: objects.enumerated().map { ordinal, object in
                .object(["type": .string(ordinal == 0 ? "head" : "record"),
                         "sequence": .int(number), "ordinal": .int(Int64(ordinal)), "object": object])
            })
            return try reply(.object(["head": .int(head.number), "hash": .string(head.checkpoint.hash), "duplicate": .bool(false)]))
        case "pairings":
            return try reply(.object(["expires": .int(now() + 600)]))
        case "changes":
            requests += 1
            if status != 200 { return SyncRelayClient.Response(status: status, body: Data(), retryAfter: retryAfter) }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let start = Int(query.first { $0.name == "after" }?.value ?? "") ?? 0
            let wait = query.first { $0.name == "wait" }?.value ?? "0"
            if wait != "0" {
                longPolls += 1
                if start >= feed.count { try await Task.sleep(for: .seconds(120)) }
            } else {
                immediateRequests += 1
            }
            let snapshot = try page(from: start, request: request)
            if wait == "0", let gate = heldImmediate {
                heldImmediate = nil
                for await _ in gate { break }
            }
            return snapshot
        default:
            throw URLError(.badURL)
        }
    }

    private func reply(_ value: SyncJSON) throws -> SyncRelayClient.Response {
        try SyncRelayClient.Response(status: 200, body: value.encoded())
    }
}

private actor DeviceSyncControllerDouble: DeviceSyncControlling {
    func start(automaticPull: Bool) async throws -> SyncDeviceState { .rejected }
    func stop() async {}
    func leave() async throws -> SyncLeaveResult { .completed }
    func poke() async {}
    func pull() async throws {}

    func states() async -> AsyncStream<SyncDeviceSnapshot> {
        AsyncStream { continuation in
            continuation.yield(SyncDeviceSnapshot(local: .rejected))
            continuation.finish()
        }
    }

    func devices() async -> [SyncDeviceInfo] {
        [SyncDeviceInfo(id: "synthetic", name: "Example", isLocal: true, state: .rejected)]
    }
}

final class DeviceSyncLifecycleTests: XCTestCase {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func engine(_ root: URL, vault: DeviceSyncTestVault, relay: InMemoryDeviceSyncRelay, time: ManualDeviceSyncTime,
                        events: AsyncStream<SyncSystemEvent>? = nil) -> DeviceSyncEngine {
        let signal: (@Sendable () -> AsyncStream<SyncSystemEvent>)? = events.map { stream in { @Sendable in stream } }
        return DeviceSyncEngine(store: SyncStore(homeDirectory: root.path), vault: SyncIdentityStore(backend: vault.backend),
                                allowLoopback: false, attempts: 1, transport: { try await relay.send($0) },
                                timing: time.timing, systemEvents: signal)
    }

    private func bootstrap(_ engine: DeviceSyncEngine, collections: Set<String> = ["device", "usage"]) async throws -> String {
        let draft = try await engine.prepareBootstrap()
        let id = UUID().uuidString.lowercased()
        let credential = SyncFirstDeviceCredential(workspace: UUID().uuidString.lowercased(), device: id, token: Data(count: 32))
        try await engine.bootstrap(draft, credential: credential, origin: SyncRelayOrigin("https://relay.example.invalid"),
                                   recoverySaved: true, collections: collections)
        return id
    }

    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while clock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not arrive", file: file, line: line)
        throw SyncProtocolError("test_timeout")
    }

    private func heartbeat(at: Int64, sleep: Bool) -> SyncJSON {
        .object(["name": .string("Example device"), "platform": .string("macos"), "app_version": .string("2.0"),
                 "time_zone": .string("UTC"), "sources": .object(["usage": .string("locked")]),
                 "sleep": .bool(sleep), "at": .int(at)])
    }

    func testVaultUnlockRecoversInSameEngineWithoutPoke() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let initial = engine(root, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(initial)
        await initial.stop()
        let accounts = vault.accounts
        vault.setLocked(true)
        let resumed = engine(root, vault: vault, relay: relay, time: time)
        let unavailable = try await resumed.start()
        XCTAssertEqual(unavailable, .keysUnavailable)
        try await eventually { !time.waits.isEmpty }
        vault.setLocked(false)
        time.advance(.seconds(1))
        try await eventually { await resumed.snapshot.local == .unknown }
        XCTAssertEqual(vault.accounts, accounts)
        await resumed.stop()
    }

    func testDeferredLeaveCleanupRunsAfterUnlockWithoutContactingRelay() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let engine = engine(root, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(engine)
        let initialRequests = await relay.requests
        vault.setLocked(true)
        let result = try await engine.leave()
        XCTAssertEqual(result, .keyRemovalDeferred)
        try await eventually { time.waits.contains(.seconds(30)) }
        vault.setLocked(false)
        time.advance(.seconds(30))
        try await eventually { vault.accounts.isEmpty }
        let snapshot = await engine.snapshot
        let laterRequests = await relay.requests
        XCTAssertEqual(snapshot.local, .notConfigured)
        XCTAssertEqual(laterRequests, initialRequests)
        await engine.stop()
    }

    func testPresenceBaselineAgesAndWakeEstablishesNewBaseline() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let original = engine(root, vault: vault, relay: relay, time: time)
        let id = try await bootstrap(original)
        try await original.sendHeartbeat(heartbeat(at: 4_000_000_000, sleep: true))
        try await original.pull()
        let recent = await original.snapshot
        XCTAssertEqual(recent.local, .current)
        await original.stop()
        let engine = engine(root, vault: vault, relay: relay, time: time, events: events)
        let baseline = try await engine.start(automaticPull: false)
        XCTAssertEqual(baseline, .unknown)

        time.advance(.seconds(1_200))
        try await engine.pull()
        let atBoundary = await engine.snapshot.local
        XCTAssertEqual(atBoundary, .unknown)
        time.advance(.seconds(1))
        try await engine.pull()
        let afterBoundary = await engine.snapshot.local
        XCTAssertEqual(afterBoundary, .asleep)
        try await engine.sendHeartbeat(heartbeat(at: 1, sleep: false))
        try await engine.pull()
        let rows = await engine.devices()
        XCTAssertEqual(rows, [SyncDeviceInfo(id: id, name: "Example device", platform: "macos", version: "2.0",
                                             at: 1, sources: ["usage": .locked], isLocal: true, state: .current, timeZone: "UTC",
                                             role: .full)])
        time.advance(.seconds(1_201))
        try await engine.pull()
        let stale = await engine.snapshot.local
        XCTAssertEqual(stale, .stale)

        _ = try await engine.start()
        try await eventually { await relay.longPolls > 0 }
        let beforeSleep = await relay.requests
        signals.yield(.willSleep)
        try await eventually { await engine.snapshot.local == .unknown }
        signals.yield(.didWake)
        try await eventually { await relay.requests > beforeSleep }
        let afterWake = await engine.snapshot.local
        XCTAssertEqual(afterWake, .unknown)
        await engine.stop()
    }

    func testRejectedPreventsNetworkRetriesUntilTenMinutesEvenAfterRestart() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let original = engine(root, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(original)
        await original.stop()
        await relay.respond(status: 401)
        let rejected = engine(root, vault: vault, relay: relay, time: time)
        let state = try await rejected.start()
        XCTAssertEqual(state, .rejected)
        try await eventually { time.waits.contains(.seconds(600)) }
        let attempts = await relay.requests
        time.advance(.seconds(599))
        await rejected.poke()
        try await eventually { time.waits.contains(.seconds(1)) }
        let beforeTen = await relay.requests
        XCTAssertEqual(beforeTen, attempts)
        do {
            try await rejected.pull()
            XCTFail("Manual pull bypassed the rejection cooldown")
        } catch SyncRelayError.unauthorized {}
        await rejected.stop()

        let resumed = engine(root, vault: vault, relay: relay, time: time)
        let stillRejected = try await resumed.start()
        XCTAssertEqual(stillRejected, .rejected)
        let afterRestart = await relay.requests
        XCTAssertEqual(afterRestart, attempts)
        await relay.respond(status: 200)
        try await eventually { time.waits.contains(.seconds(2)) }
        time.advance(.seconds(2))
        try await eventually { await resumed.snapshot.local == .unknown }
        await resumed.stop()
    }

    func testBackoffPokeAndLongerRetryAfter() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let original = engine(root, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(original)
        await original.stop()
        await relay.respond(status: 503)
        let resumed = engine(root, vault: vault, relay: relay, time: time)
        let state = try await resumed.start()
        XCTAssertEqual(state, .relayUnreachable)
        try await eventually { time.waits.contains(.seconds(1)) }
        time.advance(.seconds(1))
        try await eventually { time.waits.contains(.seconds(2)) }
        time.advance(.seconds(2))
        try await eventually { time.waits.contains(.seconds(4)) }

        await relay.respond(status: 429, retryAfter: "900")
        await resumed.poke()
        try await eventually { time.waits.contains(.seconds(900)) }
        let attempts = await relay.requests
        time.advance(.seconds(899))
        await resumed.poke()
        try await eventually { time.waits.suffix(1).first == .seconds(1) }
        let stillWaiting = await relay.requests
        XCTAssertEqual(stillWaiting, attempts)
        await relay.respond(status: 200)
        time.advance(.seconds(1))
        try await eventually { await resumed.snapshot.local == .unknown }
        await resumed.stop()

        var schedule = SyncRetrySchedule()
        for _ in 0..<20 { schedule.deferFailure(at: .zero, jitter: 1.2) }
        XCTAssertEqual(schedule.wait(at: .zero), .seconds(300))
        schedule = SyncRetrySchedule()
        schedule.deferFailure(at: .zero, jitter: 0.8)
        XCTAssertEqual(schedule.wait(at: .zero), .seconds(0.8))
    }

    func testNetworkRecoveryInterruptsBackoffAndLongPollDoesNotHoldPermit() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let original = engine(root, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(original)
        await original.stop()
        await relay.respond(status: 503)
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let resumed = engine(root, vault: vault, relay: relay, time: time, events: events)
        _ = try await resumed.start()
        try await eventually { time.waits.contains(.seconds(1)) }
        signals.yield(.network(false))
        await relay.respond(status: 200)
        signals.yield(.network(true))
        try await eventually { await relay.longPolls > 0 }
        XCTAssertEqual(time.now, .zero)

        // The simulated long poll cannot complete on its own in this test.
        let attempts = await relay.requests
        let operation = Task { try await resumed.pull() }
        try await eventually { await relay.requests > attempts }
        try await operation.value

        let (gate, unhold) = AsyncStream.makeStream(of: Void.self)
        await relay.holdNextImmediatePage(gate)
        let immediate = await relay.immediateRequests
        let interrupted = Task { try await resumed.pull() }
        try await eventually { await relay.immediateRequests > immediate }
        signals.yield(.network(false))
        try await eventually { await resumed.snapshot.local == .relayUnreachable }
        signals.yield(.network(true))
        unhold.yield(())
        try await interrupted.value
        let afterReconnect = await relay.immediateRequests
        XCTAssertGreaterThanOrEqual(afterReconnect, immediate + 2)
        await resumed.stop()
    }

    func testExpiredInvitationAndApprovalMetadataAreRemoved() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let engine = engine(root, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(engine)
        let expiredCode = try await engine.announcePairing()
        let expired = try SyncCrypto.b64(SyncInvitation(text: expiredCode).pairingID)
        try await engine.store.setMetadata("approval:" + expired, .bool(true))
        time.advance(.seconds(300))
        let freshCode = try await engine.announcePairing()
        let fresh = try SyncCrypto.b64(SyncInvitation(text: freshCode).pairingID)
        time.advance(.seconds(301))
        try await engine.pull()
        let result = await engine.context?.identity.invitations
        let approval = try await engine.store.metadata("approval:" + expired)
        XCTAssertEqual(result?.count, 1)
        XCTAssertTrue(result?[fresh] == freshCode)
        XCTAssertNil(result?[expired])
        XCTAssertNil(approval)
        await engine.stop()
    }

    func testAnUnfinishedEnrollmentDoesNotRefuseTheNextAttempt() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        // This relay answers neither a join nor a recovery.
        let engine = engine(root, vault: vault, relay: InMemoryDeviceSyncRelay(now: { time.wall }), time: time)
        func code() throws -> String {
            try SyncInvitation(workspace: UUID().uuidString.lowercased(), pairingID: SyncCrypto.random(16),
                               secret: SyncCrypto.random(16), genesis: SyncCrypto.b64(SyncCrypto.random(32)),
                               origin: SyncRelayOrigin("https://relay.example.invalid")).text()
        }
        func joinFails(_ code: String) async throws {
            do { _ = try await engine.join(code: code, name: "Example"); XCTFail("The relay does not answer") }
            catch { XCTAssertEqual(error as? SyncRelayError, .unavailable) }
        }
        let first = try code()
        try await joinFails(first)
        let number = try await engine.pendingJoinVerification()
        try await joinFails(first)
        let resumed = try await engine.pendingJoinVerification()
        XCTAssertEqual(number, resumed, "the same code resumes the same join")
        try await joinFails(code())
        let fresh = try await engine.pendingJoinVerification()
        XCTAssertNotEqual(number, fresh, "another code starts over")

        let key = try SyncRecoveryKey(seed: SyncCrypto.random(32)).text
        for host in ["mistyped", "relay"] {
            do {
                _ = try await engine.prepareRecovery(code: key, workspace: UUID().uuidString.lowercased(),
                                                     origin: SyncRelayOrigin("https://\(host).example.invalid"))
                XCTFail("The relay has no such workspace")
            } catch {
                XCTAssertNotEqual((error as? SyncProtocolError)?.code, "already_configured")
            }
        }
        _ = try await bootstrap(engine)

        // A member is never discarded.
        do { _ = try await engine.join(code: code(), name: "Example"); XCTFail("Already a member") }
        catch { XCTAssertEqual((error as? SyncProtocolError)?.code, "already_configured") }
        let state = await engine.context?.configuration.phase
        XCTAssertEqual(state, .member)
        await engine.stop()
    }

    func testUIControllerCanBeSubstitutedWithoutWireTypes() async throws {
        let controller: any DeviceSyncControlling = DeviceSyncControllerDouble()
        let state = try await controller.start()
        XCTAssertEqual(state, .rejected)
        let devices = await controller.devices()
        XCTAssertEqual(devices.first?.name, "Example")
        var stream = await controller.states().makeAsyncIterator()
        let snapshot = await stream.next()
        XCTAssertEqual(snapshot?.local, .rejected)
        let result = try await controller.leave()
        XCTAssertEqual(result, .completed)

        let root = try root()
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let concrete = engine(root, vault: DeviceSyncTestVault(), relay: relay, time: time)
        _ = try await bootstrap(concrete)
        let injected: any DeviceSyncControlling = concrete
        let liveState = try await injected.start(automaticPull: false)
        let requests = await relay.requests
        XCTAssertEqual(liveState, .unknown)
        XCTAssertGreaterThan(requests, 0)
        await injected.stop()
    }
}

extension DeviceSyncLifecycleTests {
    private struct JoinFixture {
        let owner: DeviceSyncEngine
        let ownerID: String
        let joiner: DeviceSyncEngine
        let joinerID: String
        let joinerHome: URL
        let vault: DeviceSyncTestVault
        let relay: InMemoryDeviceSyncRelay
        let time: ManualDeviceSyncTime
    }

    private func approvedJoin(grants: [String: SyncGrant]? = nil) async throws -> JoinFixture {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall }, pageSize: 1)
        let owner = engine(root.appendingPathComponent("owner"), vault: DeviceSyncTestVault(), relay: relay, time: time)
        let ownerID = try await bootstrap(owner, collections: ["device", "quota"])
        try await owner.sendHeartbeat(heartbeat(at: time.wall, sleep: false))
        try await owner.submit(collection: "quota", changes: [
            .init(identifier: "synthetic", payload: .object(["schema": .int(1), "kind": .string("quota_snapshot")]))
        ])
        let code = try await owner.announcePairing()
        let joinerHome = root.appendingPathComponent("joiner")
        let vault = DeviceSyncTestVault()
        let joiner = engine(joinerHome, vault: vault, relay: relay, time: time)
        let check = try await joiner.join(code: code, name: "Joining device", kind: grants == nil ? .full : .source)
        let joinerID = try await owner.approvePairing(code: code, matchingCheck: check, sourceGrants: grants)
        return JoinFixture(owner: owner, ownerID: ownerID, joiner: joiner, joinerID: joinerID,
                           joinerHome: joinerHome, vault: vault, relay: relay, time: time)
    }

    private func interrupt(_ fixture: JoinFixture, at cursor: Int) async throws {
        await fixture.relay.interruptJoin(at: cursor)
        do {
            try await fixture.joiner.completeJoin()
            XCTFail("Expected the feed to fail at cursor \(cursor)")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .unavailable)
        }
        let storedCursor = try await fixture.joiner.store.cursor()
        XCTAssertEqual(storedCursor, String(cursor))
        fixture.time.advance(.seconds(301))
    }

    private func assertVisible(_ fixture: JoinFixture, on engine: DeviceSyncEngine,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let member = await engine.membership()
        XCTAssertEqual(member?.device, fixture.joinerID, file: file, line: line)
        for name in ["device", "quota"] {
            let records = try await engine.visibleRecords(owner: fixture.ownerID, collection: name)
            XCTAssertEqual(records.count, 1, name, file: file, line: line)
        }
    }

    private func assertSinglePass(_ fixture: JoinFixture, retryAt: Int? = nil,
                                  file: StaticString = #filePath, line: UInt = #line) async {
        let end = await fixture.relay.endCursor
        var expected = Array(0...end)
        if let retryAt { expected.insert(retryAt, at: retryAt) }
        let cursors = await fixture.relay.joinCursors
        let delivered = await fixture.relay.deliveredPositions
        let accepts = await fixture.relay.acceptRequests
        XCTAssertEqual(cursors, expected, file: file, line: line)
        XCTAssertEqual(delivered.count, Set(delivered).count, file: file, line: line)
        XCTAssertEqual(accepts, 1, file: file, line: line)
    }

    func testJoinDownloadsHistoryOnce() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        await assertSinglePass(fixture)
    }

    func testJoinResumesWithinSameEngineAfterPartialRoster() async throws {
        let fixture = try await approvedJoin()
        try await interrupt(fixture, at: 2)
        let member = await fixture.joiner.membership()
        XCTAssertNil(member)
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        await assertSinglePass(fixture, retryAt: 2)
    }

    func testJoinResumesWithinSameEngineAfterEntireRoster() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        let cursor = try XCTUnwrap(admission)
        try await interrupt(fixture, at: cursor)
        let accept = try await fixture.joiner.store.metadata("accept")
        XCTAssertEqual(accept?["roster"]?.number, 2)
        let genesis = try await fixture.joiner.store.metadata("configuration")?["genesis"]?.text
        let pin = try await fixture.joiner.store.pin(genesis: XCTUnwrap(genesis))
        XCTAssertEqual(pin.latest?.version, 2)
        let staged = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        XCTAssertTrue(staged.isEmpty)
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        await assertSinglePass(fixture, retryAt: cursor)
    }

    func testJoinRestartsFromDiskAndAutomaticallyNotifiesForStagedHistory() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        let cursor = try XCTUnwrap(admission)
        try await interrupt(fixture, at: cursor)
        await fixture.joiner.stop()
        let restarted = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        let notified = await watchJoinCollections(on: restarted)
        _ = try await restarted.start(automaticPull: false)
        try await assertVisible(fixture, on: restarted)
        await fulfillment(of: notified, timeout: 2)
        await assertSinglePass(fixture, retryAt: cursor)
    }

    func testJoinRejectsDeviceRevokedAfterAdmissionPage() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        try await interrupt(fixture, at: XCTUnwrap(admission))
        try await fixture.owner.revoke(device: fixture.joinerID)
        // This transport lets an in-flight reader see the revocation roster,
        // exercising the client's verification even when the token was accepted.
        do {
            try await fixture.joiner.completeJoin()
            XCTFail("A revoked device installed membership")
        } catch {
            XCTAssertEqual((error as? SyncProtocolError)?.code, "wrong_device")
        }
        let member = await fixture.joiner.membership()
        let staged = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        XCTAssertNil(member)
        XCTAssertTrue(staged.isEmpty)
    }

    func testJoinDrainsAgainWhenNewReadGrantRewindsCursor() async throws {
        let fixture = try await approvedJoin(grants: ["device": .readWrite])
        let end = await fixture.relay.endCursor
        // Earlier pages excluded quota. Serve the grant roster and key packet
        // on a drained page so the join must honor the store's rewind.
        try await interrupt(fixture, at: end - 1)
        let current = try await fixture.owner.member()
        let previous = try XCTUnwrap(current.pin?.latest)
        let devices = try XCTUnwrap(previous.wire["devices"]?.items).map { entry in
            entry["id"]?.text == fixture.joinerID
                ? entry.setting("grants", .object(["device": .string("rw"), "quota": .string("r")]))
                : entry
        }
        let roster = try SyncRoster.signed(
            DeviceSyncEngine.successor(previous, signer: current.device).setting("devices", .array(devices)),
            by: current.identity.signing)
        let publication = try DeviceSyncEngine.publication(roster, previous: previous, keys: current.identity.keys)
        try await fixture.owner.publishRoster(publication, expected: roster, current: current)
        await fixture.relay.drainJoiningFeed(from: end)
        await fixture.relay.interruptJoin(at: 0)
        do {
            try await fixture.joiner.completeJoin()
            XCTFail("Expected the permission rewind to hit the simulated outage")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .unavailable)
        }
        let member = await fixture.joiner.membership()
        let cursor = try await fixture.joiner.store.cursor()
        XCTAssertNil(member)
        XCTAssertEqual(cursor, "0")
        fixture.time.advance(.seconds(301))
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
    }

    private func watchJoinCollections(on engine: DeviceSyncEngine) async -> [XCTestExpectation] {
        var notifications: [XCTestExpectation] = []
        for name in ["device", "quota"] {
            let notification = expectation(description: "\(name) observer")
            let stream = await engine.collectionChanges(in: [name])
            let task = Task {
                var iterator = stream.makeAsyncIterator()
                if await iterator.next() != nil { notification.fulfill() }
            }
            addTeardownBlock { task.cancel() }
            notifications.append(notification)
        }
        return notifications
    }

    func testJoinNotifiesEachCollectionOnceAfterSuccessfulDrain() async throws {
        let fixture = try await approvedJoin()
        let notified = await watchJoinCollections(on: fixture.joiner)
        try await fixture.joiner.completeJoin()
        await fulfillment(of: notified, timeout: 2)
        try await assertVisible(fixture, on: fixture.joiner)
        for name in ["device", "quota"] {
            let revision = await fixture.joiner.collectionRevision(name)
            XCTAssertEqual(revision, 1)
        }
    }

    func testJoinRetriesAfterInstallWhenFinalDrainFails() async throws {
        let fixture = try await approvedJoin()
        let end = await fixture.relay.endCursor
        try await interrupt(fixture, at: end)
        let member = await fixture.joiner.membership()
        let accept = try await fixture.joiner.store.metadata("accept")
        let revision = await fixture.joiner.collectionRevision("quota")
        XCTAssertEqual(member?.device, fixture.joinerID)
        XCTAssertNil(accept)
        XCTAssertEqual(revision, 0)
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        await assertSinglePass(fixture, retryAt: end)
    }

    func testInstalledJoinRestartsAndDeliversPendingNotifications() async throws {
        let fixture = try await approvedJoin()
        let end = await fixture.relay.endCursor
        try await interrupt(fixture, at: end)
        await fixture.joiner.stop()
        let restarted = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        let notified = await watchJoinCollections(on: restarted)
        try await restarted.completeJoin()
        try await assertVisible(fixture, on: restarted)
        await fulfillment(of: notified, timeout: 2)
        await assertSinglePass(fixture, retryAt: end)
    }
}
