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
    private var wallOffset: Int64 = 0
    private var sleepers: [UUID: Sleeper] = [:]
    private var history: [Duration] = []
    var now: Duration { lock.withLock { elapsed } }
    var wall: Int64 { lock.withLock { 1_900_000_000 + elapsed.components.seconds + wallOffset } }
    var waits: [Duration] { lock.withLock { history } }

    var timing: SyncPollTiming {
        SyncPollTiming(now: { self.now }, wallSeconds: { self.wall },
                       sleep: { try await self.sleep($0) }, jitter: { 1 }, slow: { false })
    }

    func shiftWall(by seconds: Int64) { lock.withLock { wallOffset += seconds } }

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
    private var nextResponse: SyncRelayClient.Response?
    private var blockCommit = false
    private var quotaResponses: [SyncRelayClient.Response] = []
    private var loseQuotaReceipt = false
    private var commitReceipts: [Data: SyncRelayClient.Response] = [:]
    private(set) var commits: [(collection: String, bytes: Data)] = []

    func respondToQuota(_ responses: [SyncRelayClient.Response]) { quotaResponses = responses }
    func loseNextQuotaReceipt() { loseQuotaReceipt = true }
    private(set) var commitBlocked = false
    private(set) var immediateTimeout: TimeInterval?
    private(set) var longTimeout: TimeInterval?
    private var cancellationResponse: SyncRelayClient.Response?

    func failNextFeed(_ response: SyncRelayClient.Response) { nextResponse = response }
    func stallNextCommit() { blockCommit = true }
    func replyOnCancellation(_ response: SyncRelayClient.Response) { cancellationResponse = response }

    var status = 200
    var retryAfter: String?
    private(set) var requests = 0
    private(set) var longPolls = 0
    private(set) var immediateRequests = 0
    private var heldLongPoll: AsyncStream<Void>?
    private var heldImmediate: AsyncStream<Void>?

    private let pageSize: Int?
    private var sealedJoin: SyncJSON?
    private var sealedAccept: SyncJSON?
    private var admittedDevice: String?
    private var joiningTokenHash: String?
    private var latestRoster: SyncRoster?
    private var failingCursor: Int?
    private var httpErrorCursor: Int?
    private var waitingCursor: Int?
    private var joinPasses = 0
    private var quotaWithheldPasses = 0
    private var withholdQuotaHeads = false
    private var firstWithheldQuotaPosition = 0
    private var acceptStatus = 200
    private var joinNextOverrides: [Int: Int] = [:]
    private var beforeJoinPage: [Int: @Sendable () -> Void] = [:]
    private var drainFromCursor: Int?
    private var joinPageOverrides: [Int: SyncJSON] = [:]
    private var invalidationsRemaining = 0
    private var failAfterFinalPageActions = false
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
    func failJoinHTTP(at cursor: Int) { httpErrorCursor = cursor }
    func drainJoiningFeed(from cursor: Int?) { drainFromCursor = cursor }

    func overrideJoinPage(at cursor: Int, next: Int, drained: Bool) {
        joinPageOverrides[cursor] = .object(["changes": .array([]), "drained": .bool(drained),
                                            "next_after": .string(String(next))])
    }

    func withholdQuotaRecords(forPasses passes: Int, includingHeads: Bool = false, startingAt position: Int = 0) {
        quotaWithheldPasses = passes
        withholdQuotaHeads = includingHeads
        firstWithheldQuotaPosition = position
    }

    func poisonJoiningKeyPacket() throws {
        let index = try XCTUnwrap(feed.firstIndex {
            $0["type"]?.text == "key_packet" && $0["object"]?["recipient"]?.text == admittedDevice
        })
        let packet = try XCTUnwrap(feed[index]["object"])
        overrideJoinObject(at: index, kind: .keyPacket, object: packet.setting("generation", .int(99)))
    }

    func clearJoinPageOverrides() {
        joinPageOverrides.removeAll()
        joinNextOverrides.removeAll()
    }

    func replaceJoinNext(at cursor: Int, with next: Int) { joinNextOverrides[cursor] = next }
    func beforeJoinPage(at cursor: Int, _ action: @escaping @Sendable () -> Void) { beforeJoinPage[cursor] = action }
    func waitForCancellation(at cursor: Int) { waitingCursor = cursor }
    func respondToAccept(status: Int) { acceptStatus = status }

    func overrideJoinObject(at cursor: Int, kind: SyncFeedPage.Kind, object: SyncJSON) {
        joinPageOverrides[cursor] = .object(["changes": .array([
            .object(["type": .string(kind.rawValue), "sequence": .int(1), "ordinal": .int(0), "object": object])
        ]), "drained": .bool(false), "next_after": .string(String(cursor + 1))])
    }


    func configureRefreshInvalidation(count: Int, failAfter: Bool) {
        invalidationsRemaining = count
        failAfterFinalPageActions = failAfter
    }

    func invalidateNextRefresh() -> Bool {
        guard invalidationsRemaining > 0 else { return false }
        invalidationsRemaining -= 1
        return true
    }

    func replaceAcceptHash(invitation: SyncInvitation) throws {
        let accept = try SyncPairing.open(XCTUnwrap(sealedAccept), slot: .accept, invitation: invitation)
        let changed = accept.setting("roster_hash", .string(SyncCrypto.b64(Data(repeating: 17, count: 32))))
        sealedAccept = try SyncPairing.seal(changed, slot: .accept, invitation: invitation)
    }

    func expectedJoiningPositions() -> [Int] {
        feed.indices.filter { isVisibleToJoiner(feed[$0]) }
    }

    private func isVisibleToJoiner(_ change: SyncJSON) -> Bool {
        let object = change["object"]
        switch change["type"]?.text {
        case "key_packet": return object?["recipient"]?.text == admittedDevice
        case "head", "record":
            guard let device = admittedDevice, let name = object?["collection"]?.text else { return false }
            return latestRoster?.devices[device]?.reads(name) == true
        default: return true
        }
    }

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

    private func page(from start: Int, request: URLRequest) async throws -> SyncRelayClient.Response {
        let bearer = request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count)
        let tokenHash = try bearer.map { try SyncCrypto.tokenHash(SyncCrypto.binary(.string(String($0)), 32)) }
        let joining = tokenHash != nil && tokenHash == joiningTokenHash
        let device = joining ? admittedDevice : latestRoster?.devices.values.first { $0.kind == .full && $0.id != admittedDevice }?.id
        if joining {
            joinCursors.append(start)
            if start == 0 { joinPasses += 1 }
            beforeJoinPage.removeValue(forKey: start)?()
            if waitingCursor == start {
                waitingCursor = nil
                try await Task.sleep(for: .seconds(120))
            }
            sealedAccept = nil
            if httpErrorCursor == start {
                httpErrorCursor = nil
                return .init(status: 503, body: Data())
            }
            if failingCursor == start {
                failingCursor = nil
                throw URLError(.networkConnectionLost)
            }
            guard start <= feed.count else { return .init(status: 400, body: Data()) }
            if let override = joinPageOverrides[start] { return try reply(override) }
            if start == feed.count, invalidationsRemaining == 0, failAfterFinalPageActions {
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
            if joining {
                guard isVisibleToJoiner(change) else { continue }
                if joinPasses <= quotaWithheldPasses, index >= firstWithheldQuotaPosition,
                   change["object"]?["collection"]?.text == "quota" {
                    let kind = change["type"]?.text
                    if kind == "record" || (withholdQuotaHeads && kind == "head") { continue }
                }
            } else if change["type"]?.text == "key_packet" {
                guard change["object"]?["recipient"]?.text == device else { continue }
            }
            changes.append(change)
            if joining { deliveredPositions.append(index) }
        }
        return try reply(.object(["changes": .array(changes), "drained": .bool(end == feed.count),
                                  "next_after": .string(String(joining ? (joinNextOverrides[start] ?? end) : end))]))
    }

    func respond(status: Int, retryAfter: String? = nil) {
        self.status = status
        self.retryAfter = retryAfter
    }

    func holdNextLongPoll(_ gate: AsyncStream<Void>) { heldLongPoll = gate }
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
            if acceptStatus == 410 { return .init(status: 410, body: Data(#"{"error":"pairing_expired"}"#.utf8)) }
            if acceptStatus != 200 { return .init(status: acceptStatus, body: Data()) }
            return try reply(XCTUnwrap(sealedAccept))
        case "commits":
            if blockCommit {
                blockCommit = false
                commitBlocked = true
                defer { commitBlocked = false }
                try await Task.sleep(for: .seconds(120))
            }
            let bytes = try XCTUnwrap(request.httpBody)
            let body = try SyncJSON.parse(bytes)
            let head = try SyncHead(XCTUnwrap(body["head"]))
            commits.append((head.scope.collection, bytes))
            if let receipt = commitReceipts[bytes] { return receipt }
            if head.scope.collection == "quota", !quotaResponses.isEmpty { return quotaResponses.removeFirst() }
            let number = Int64(feed.count + 1)
            let objects = [head.wire] + (body["records"]?.items ?? [])
            feed.append(contentsOf: objects.enumerated().map { ordinal, object in
                .object(["type": .string(ordinal == 0 ? "head" : "record"),
                         "sequence": .int(number), "ordinal": .int(Int64(ordinal)), "object": object])
            })
            let receipt = try reply(.object(["head": .int(head.number), "hash": .string(head.checkpoint.hash), "duplicate": .bool(false)]))
            commitReceipts[bytes] = receipt
            if head.scope.collection == "quota", loseQuotaReceipt {
                loseQuotaReceipt = false
                throw URLError(.networkConnectionLost)
            }
            return receipt
        case "pairings":
            return try reply(.object(["expires": .int(now() + 600)]))
        case "changes":
            requests += 1
            if let nextResponse {
                self.nextResponse = nil
                return nextResponse
            }
            if status != 200 { return SyncRelayClient.Response(status: status, body: Data(), retryAfter: retryAfter) }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let start = Int(query.first { $0.name == "after" }?.value ?? "") ?? 0
            let wait = query.first { $0.name == "wait" }?.value ?? "0"
            if wait != "0" {
                longPolls += 1
                longTimeout = request.timeoutInterval
                if let gate = heldLongPoll {
                    heldLongPoll = nil
                    for await _ in gate { break }
                }
                if let cancellationResponse {
                    self.cancellationResponse = nil
                    do { try await Task.sleep(for: .seconds(120)) }
                    catch { return cancellationResponse }
                }
                if start >= feed.count { try await Task.sleep(for: .seconds(120)) }
            } else {
                immediateTimeout = request.timeoutInterval
                immediateRequests += 1
            }
            let snapshot = try await page(from: start, request: request)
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
        XCTAssertEqual(recent.local, .asleep)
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
        signals.yield(.willSleep)
        try await eventually { await engine.snapshot.local == .unknown }

        // Freeze the wake drain, then the long poll that echoes our new heartbeat.
        // A request count alone cannot tell which response has already been applied.
        let (drain, releaseDrain) = AsyncStream.makeStream(of: Void.self)
        let (echo, releaseEcho) = AsyncStream.makeStream(of: Void.self)
        defer { releaseDrain.finish(); releaseEcho.finish() }
        await relay.holdNextImmediatePage(drain)
        await relay.holdNextLongPoll(echo)
        let immediate = await relay.immediateRequests
        let polls = await relay.longPolls
        signals.yield(.didWake)
        try await eventually { await relay.immediateRequests > immediate }
        let afterWake = await engine.snapshot.local
        XCTAssertEqual(afterWake, .unknown)

        releaseDrain.finish()
        try await eventually { await relay.longPolls > polls }
        let newBaseline = await engine.snapshot.local
        XCTAssertEqual(newBaseline, .unknown)
        releaseEcho.finish()
        try await eventually { await engine.snapshot.local == .current }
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

    func testExtendedOutageKeepsJitterAndResumesWithinOneMinute() async throws {
        for jitter in [0.8, 1.0, 1.2] {
            var schedule = SyncRetrySchedule()
            var now = Duration.zero
            for _ in 0..<300 {
                schedule.deferFailure(at: now, jitter: jitter, error: .unavailable)
                let delay = schedule.wait(at: now)
                XCTAssertGreaterThan(delay, .zero)
                XCTAssertLessThanOrEqual(delay, .seconds(60))
                now += delay
            }
            XCTAssertEqual(schedule.softUntil, now)
            schedule.deferFailure(at: now, jitter: jitter, error: .unavailable)
            XCTAssertEqual(schedule.wait(at: now), .seconds(50 * jitter))
            schedule.recovered(at: now)
            XCTAssertEqual(schedule.failures, 0)
        }
    }

    func testSatisfiedPathChangeInterruptsOfflineStartupBackoff() async throws {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let original = engine(root, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(original)
        await original.stop()
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let resumed = engine(root, vault: vault, relay: relay, time: time, events: events)
        await relay.respond(status: 503)
        _ = try await resumed.start()
        try await eventually { time.waits.contains(.seconds(1)) }
        signals.yield(.network(true))
        try await eventually { time.waits.contains(.seconds(2)) }
        let attempts = await relay.requests
        for _ in 0..<20 { signals.yield(.network(true)) }
        for _ in 0..<20 { await resumed.poke() }
        try await Task.sleep(for: .milliseconds(50))
        let afterBurst = await relay.requests
        XCTAssertEqual(afterBurst, attempts)
        await relay.respond(status: 200)
        time.advance(.seconds(2))
        try await eventually { await relay.longPolls > 0 }
        await resumed.stop()
    }

    func testOneShot408ReturnsOffline() async throws {
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let client = engine(try root(), vault: DeviceSyncTestVault(), relay: relay, time: time)
        _ = try await bootstrap(client)
        await relay.respond(status: 408)
        let state = try await client.start(automaticPull: false)
        XCTAssertEqual(state, .relayUnreachable)
        XCTAssertTrue(time.waits.isEmpty)
        await client.stop()
    }

    func testStartupFeedErrorsRecoverWithoutRestart() async throws {
        for status in [403, 404, 500, 502, 503, 200, 408, 507, 302] {
            let time = ManualDeviceSyncTime()
            let relay = InMemoryDeviceSyncRelay(now: { time.wall })
            let vault = DeviceSyncTestVault()
            let home = try root()
            let original = engine(home, vault: vault, relay: relay, time: time)
            _ = try await bootstrap(original)
            await original.stop()
            let resumed = engine(home, vault: vault, relay: relay, time: time)
            let body = status == 507 ? #"{"error":"storage_pressure"}"# : "<html>Proxy</html>"
            await relay.failNextFeed(.init(status: status, body: Data(body.utf8)))
            let state = try await resumed.start()
            XCTAssertEqual(state, .relayUnreachable, "HTTP \(status)")
            try await eventually { !time.waits.isEmpty }
            let wait = try XCTUnwrap(time.waits.first)
            XCTAssertGreaterThan(wait, .zero)
            XCTAssertLessThanOrEqual(wait, .seconds(60))
            time.advance(wait)
            try await eventually { await relay.longPolls > 0 }
            let recovered = await resumed.snapshot.local
            XCTAssertEqual(recovered, .unknown)
            await resumed.stop()
        }
    }

    func testLocalLockRetriesWithoutRelayAndRecoversAfterOwnerStops() async throws {
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let vault = DeviceSyncTestVault()
        let home = try root()
        let owner = engine(home, vault: vault, relay: relay, time: time)
        _ = try await bootstrap(owner)
        let before = await relay.requests
        let other = engine(home, vault: vault, relay: relay, time: time)
        let state = try await other.start()
        XCTAssertEqual(state, .incomplete)
        XCTAssertEqual(DeviceSyncIssue(state)?.remedy, DeviceSyncIssue.Remedy.none)
        XCTAssertEqual(DeviceSyncFailure(SyncStoreError.identityInUse), .storage)
        for (index, delay) in [1, 2, 4, 8, 60, 60].enumerated() {
            try await eventually { time.waits.count > index }
            XCTAssertEqual(time.waits[index], .seconds(delay))
            let attempts = await relay.requests
            XCTAssertEqual(attempts, before)
            let terminated = await other.pollingTerminated
            XCTAssertFalse(terminated)
            if index == 5 { await owner.stop() }
            time.advance(.seconds(delay))
        }
        try await eventually { await relay.longPolls > 0 }
        await other.stop()
    }

    func testSQLiteRestoreWaitsWithoutEnteringRecovery() async throws {
        let time = ManualDeviceSyncTime()
        let store = SyncStore(directory: try root(), extras: .init(prepare: { _ in throw SyncStoreError.sqlite(5) }))
        let client = DeviceSyncEngine(store: store, vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                      transport: { _ in throw URLError(.badURL) }, timing: time.timing)
        let state = try await client.start()
        XCTAssertEqual(state, .incomplete)
        try await eventually { time.waits.contains(.seconds(1)) }
        await client.stop()
    }

    func testTerminalFailureClassification() {
        XCTAssertFalse(DeviceSyncEngine.terminalFailure(SyncStoreError.identityInUse))
        for code in ["identity_in_use", "roster_fork", "revoked", "not_configured", "wrong_device"] {
            XCTAssertTrue(DeviceSyncEngine.terminalFailure(SyncProtocolError(code)))
        }
        XCTAssertTrue(DeviceSyncEngine.terminalFailure(SyncStoreError.schema(99)))
        XCTAssertTrue(DeviceSyncEngine.terminalFailure(SyncStoreError.disabled))
        XCTAssertFalse(DeviceSyncEngine.terminalFailure(SyncStoreError.sqlite(5)))
        XCTAssertFalse(DeviceSyncEngine.terminalFailure(SyncProtocolError("keys_unavailable")))
    }

    func testHealthyPathBurstPreservesPresenceAndLongPollAndIdleTimeouts() async throws {
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let client = engine(try root(), vault: DeviceSyncTestVault(), relay: relay, time: time, events: events)
        _ = try await bootstrap(client)
        try await client.sendHeartbeat(heartbeat(at: time.wall, sleep: false))
        try await client.start()
        try await eventually { await relay.longPolls > 0 }
        let before = await relay.requests
        let snapshot = await client.snapshot
        let immediate = await relay.immediateTimeout
        let long = await relay.longTimeout
        XCTAssertEqual(immediate, 15)
        XCTAssertEqual(long, 35)
        for _ in 0..<30 { signals.yield(.network(true)) }
        try await Task.sleep(for: .milliseconds(100))
        let after = await relay.requests
        let current = await client.snapshot
        XCTAssertEqual(before, after)
        XCTAssertEqual(snapshot, current)
        await client.stop()
    }

    func testWakeCancelsStalledSleepHeartbeat() async throws {
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let client = engine(try root(), vault: DeviceSyncTestVault(), relay: relay, time: time, events: events)
        _ = try await bootstrap(client)
        try await client.sendHeartbeat(heartbeat(at: time.wall, sleep: false))
        try await client.start()
        try await eventually { await relay.longPolls > 0 }
        let beforeSleep = await relay.endCursor
        await relay.stallNextCommit()
        signals.yield(.willSleep)
        try await eventually { await relay.commitBlocked }
        let before = await relay.requests
        signals.yield(.didWake)
        try await eventually { await relay.requests > before }
        // An uncertain envelope must be settled before its awake successor.
        try await eventually { await relay.endCursor == beforeSleep + 4 }
        try await eventually { await client.snapshot.local == .current }
        await client.stop()
    }

    func testWakeDuringSleepReceiptImmediatelyPublishesAwake() async throws {
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let client = engine(try root(), vault: DeviceSyncTestVault(), relay: relay, time: time, events: events)
        _ = try await bootstrap(client)
        try await client.sendHeartbeat(heartbeat(at: time.wall, sleep: false))
        let before = await relay.endCursor
        try await DeviceSyncEngine.$afterHeartbeatReceipt.withValue({
            guard await relay.endCursor == before + 2 else { return }
            signals.yield(.didWake)
            try? await Task.sleep(for: .seconds(120))
        }) {
            try await client.start()
            try await eventually { await relay.longPolls > 0 }
            signals.yield(.willSleep)
            try await eventually { await relay.endCursor == before + 4 }
            await client.stop()
        }
    }

    func testNetworkRecoveryAtTrailingEdgeAndDuplicateSatisfiedDoesNotBypassBackoff() async throws {
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let client = engine(try root(), vault: DeviceSyncTestVault(), relay: relay, time: time, events: events)
        _ = try await bootstrap(client)
        await relay.respond(status: 503)
        try await client.start()
        for delay in [1, 2, 4] {
            try await eventually { time.waits.last == .seconds(delay) }
            time.advance(.seconds(delay))
        }
        try await eventually { time.waits.last == .seconds(8) }
        signals.yield(.didWake)
        try await eventually { time.waits.last == .seconds(16) }
        time.advance(.seconds(1))
        signals.yield(.network(true))
        try await eventually { time.waits.last == .seconds(1) }
        time.advance(.seconds(1))
        try await eventually { time.waits.last == .seconds(32) }
        let attempts = await relay.requests
        time.advance(.seconds(3))
        signals.yield(.network(true))
        try await Task.sleep(for: .milliseconds(50))
        let after = await relay.requests
        XCTAssertEqual(after, attempts)
        await client.stop()
    }

    func testInterruptedLongPollKeepsPolicyResponse() async throws {
        for (status, seconds) in [(401, 600), (429, 900), (503, 900), (403, 15)] {
            let time = ManualDeviceSyncTime()
            let relay = InMemoryDeviceSyncRelay(now: { time.wall })
            let client = engine(try root(), vault: DeviceSyncTestVault(), relay: relay, time: time)
            _ = try await bootstrap(client)
            let body = Data(#"{"error":"workspace_suspended"}"#.utf8)
            await relay.replyOnCancellation(.init(status: status, body: body, retryAfter: "900"))
            try await client.start()
            try await eventually { await relay.longPolls > 0 }
            let before = await relay.requests
            await client.poke()
            try await eventually { time.waits.contains(.seconds(seconds)) }
            time.advance(.seconds(seconds - 1))
            await client.poke()
            try await eventually { time.waits.last == .seconds(1) }
            let after = await relay.requests
            XCTAssertEqual(after, before)
            time.advance(.seconds(1))
            try await eventually { await relay.requests > before }
            await client.stop()
        }
    }

    func testLinkFailuresShareOneMinuteCeiling() {
        for error in [SyncRelayError.forbidden, .notFound, .invalidResponse, .httpStatus(408),
                      .httpStatus(502), .storagePressure, .unavailable] {
            var schedule = SyncRetrySchedule()
            for _ in 0..<20 { schedule.deferFailure(at: .zero, jitter: 1.2, error: error) }
            XCTAssertEqual(schedule.wait(at: .zero), .seconds(60))
        }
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
    func testPeerPresenceAtStartupUsesHeartbeatAgeAndSleep() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        await fixture.joiner.stop()
        let cases: [(offset: Int64, sleep: Bool, expected: SyncDeviceState)] = [
            (-180, false, .current),
            (-1_500, false, .stale),
            (600, false, .unknown),
            (61, true, .unknown),
            (60, false, .current),
            (-180, true, .asleep)
        ]
        for sample in cases {
            try await fixture.owner.sendHeartbeat(heartbeat(at: fixture.time.wall + sample.offset, sleep: sample.sleep))
            let reader = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
            _ = try await reader.start(automaticPull: false)
            let state = await reader.snapshot.devices[fixture.ownerID]
            XCTAssertEqual(state, sample.expected, "heartbeat offset \(sample.offset), sleep \(sample.sleep)")
            if sample.sleep {
                try await fixture.owner.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false))
                try await reader.pull()
                let awake = await reader.snapshot.devices[fixture.ownerID]
                XCTAssertEqual(awake, .current)
            }
            await reader.stop()
        }
        await fixture.owner.stop()
    }

    func testDiskRestoreKeepsPeerPresenceUnknownUntilFeedDrain() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        let cases: [(age: Int64, sleep: Bool, expected: SyncDeviceState)] = [
            (180, false, .current),
            (1_500, false, .stale),
            (180, true, .asleep)
        ]
        var reader = fixture.joiner
        for sample in cases {
            try await fixture.owner.sendHeartbeat(heartbeat(at: fixture.time.wall - sample.age, sleep: sample.sleep))
            try await reader.pull()
            await reader.stop()

            reader = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
            let requests = await fixture.relay.requests
            try await reader.restoreFromDisk()
            let restored = await reader.devices().first { $0.id == fixture.ownerID }
            let requestsAfterRestore = await fixture.relay.requests
            XCTAssertEqual(restored?.at, fixture.time.wall - sample.age)
            XCTAssertEqual(restored?.state, .unknown)
            XCTAssertEqual(requestsAfterRestore, requests)

            try await reader.start(automaticPull: false)
            let synced = await reader.snapshot.devices[fixture.ownerID]
            XCTAssertEqual(synced, sample.expected)
        }
        await reader.stop()
        await fixture.owner.stop()
    }

    func testExpiredPeerHeadStaysStaleAfterWakeAndReconnectDespiteWallRollback() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        await fixture.joiner.stop()
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let reader = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time, events: events)
        try await reader.start()
        try await eventually { await fixture.relay.longPolls > 0 }

        fixture.time.advance(.seconds(1_500))
        try await reader.pull()
        let expired = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(expired, .stale)
        fixture.time.shiftWall(by: -1_200)

        signals.yield(.willSleep)
        try await eventually { await reader.snapshot.devices[fixture.ownerID] == .unknown }
        signals.yield(.didWake)
        try await eventually { await reader.snapshot.devices[fixture.ownerID] == .stale }

        signals.yield(.network(true))
        let (gate, unhold) = AsyncStream.makeStream(of: Void.self)
        await fixture.relay.holdNextImmediatePage(gate)
        let immediate = await fixture.relay.immediateRequests
        let interrupted = Task { try await reader.pull() }
        defer { unhold.finish() }
        try await eventually { await fixture.relay.immediateRequests > immediate }
        signals.yield(.network(false))
        try await eventually { await reader.snapshot.local == .relayUnreachable }
        signals.yield(.network(true))
        unhold.yield(())
        try await interrupted.value
        try await eventually { await reader.snapshot.devices[fixture.ownerID] == .stale }

        try await fixture.owner.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false))
        try await reader.pull()
        let advanced = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(advanced, .current)
        await reader.stop()
        await fixture.owner.stop()
    }

    func testPeerPresenceCapsAdvertisedIntervalAtOneHour() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        let payload = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "device")
        let advertised = try XCTUnwrap(payload.first).setting("interval", .int(86_400))
            .setting("at", .int(fixture.time.wall - 7_200))
        try await fixture.owner.submit(collection: "device", changes: [.init(identifier: "device", payload: advertised)])
        await fixture.joiner.stop()
        let reader = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        try await reader.start(automaticPull: false)
        let atBoundary = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(atBoundary, .current)
        fixture.time.advance(.seconds(1))
        try await reader.pull()
        let expired = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(expired, .stale)
        await reader.stop()
        await fixture.owner.stop()
    }

    func testAdvancingPeerHeadUsesMonotonicTimeAndNewSleepFlag() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        let reader = fixture.joiner
        try await fixture.owner.sendHeartbeat(heartbeat(at: 1, sleep: true))
        try await reader.pull()
        let asleep = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(asleep, .asleep)

        try await fixture.owner.sendHeartbeat(heartbeat(at: 1, sleep: false))
        try await reader.pull()
        let awake = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(awake, .current)
        fixture.time.shiftWall(by: 20_000)
        try await reader.pull()
        let afterWallJump = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(afterWallJump, .current)
        fixture.time.advance(.seconds(1_201))
        try await reader.pull()
        let expired = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(expired, .stale)
        await reader.stop()
        await fixture.owner.stop()
    }

    func testPeerPresenceWithoutTimestampStartsUnknown() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        let payload = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "device")
        let undated = try XCTUnwrap(payload.first).setting("at", nil).setting("sleep", .bool(true))
        try await fixture.owner.submit(collection: "device", changes: [.init(identifier: "device", payload: undated)])
        await fixture.joiner.stop()
        let reader = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        try await reader.start(automaticPull: false)
        let peer = await reader.devices().first { $0.id == fixture.ownerID }
        XCTAssertNotNil(peer)
        XCTAssertNil(peer?.at)
        XCTAssertEqual(peer?.state, .unknown)
        await reader.stop()
        await fixture.owner.stop()
    }

    private static func setQuotaStreamState(_ state: String, owner: String, store: isolated SyncStore) throws {
        try store.db().run("UPDATE streams SET state=? WHERE collection='quota' AND owner=?", [.text(state), .text(owner)])
    }

    func testFreshPeerHeartbeatYieldsToRevokedConflictAndIncomplete() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()

        // Keep the verified heartbeat and vary the state of an independent stream.
        for (stream, expected) in [("conflict", SyncDeviceState.conflict), ("incomplete", .incomplete)] {
            try await Self.setQuotaStreamState(stream, owner: fixture.ownerID, store: fixture.joiner.store)
            await fixture.joiner.stop()
            try await fixture.joiner.start(automaticPull: false)
            let peer = await fixture.joiner.devices().first { $0.id == fixture.ownerID }
            XCTAssertEqual(peer?.at, fixture.time.wall)
            XCTAssertEqual(peer?.state, expected)
        }

        try await fixture.joiner.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false))
        try await fixture.owner.revoke(device: fixture.joinerID)
        await fixture.owner.stop()
        try await fixture.owner.start(automaticPull: false)
        let revoked = await fixture.owner.devices().first { $0.id == fixture.joinerID }
        XCTAssertEqual(revoked?.at, fixture.time.wall)
        XCTAssertEqual(revoked?.state, .revoked)
        await fixture.joiner.stop()
        await fixture.owner.stop()
    }

    func testPeerPresenceReseedsOnWakeAndExpiresAtHeartbeatDeadline() async throws {
        let fixture = try await approvedJoin()
        try await fixture.joiner.completeJoin()
        await fixture.joiner.stop()
        let (events, signals) = AsyncStream.makeStream(of: SyncSystemEvent.self)
        let reader = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time, events: events)
        _ = try await reader.start()
        try await eventually { await fixture.relay.longPolls > 0 }

        signals.yield(.willSleep)
        try await eventually { await reader.snapshot.devices[fixture.ownerID] == .unknown }
        fixture.time.advance(.seconds(1_500))
        try await fixture.owner.sendHeartbeat(heartbeat(at: fixture.time.wall - 180, sleep: false))
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        await fixture.relay.holdNextImmediatePage(gate)
        let immediate = await fixture.relay.immediateRequests
        signals.yield(.didWake)
        try await eventually { await fixture.relay.immediateRequests > immediate }
        let beforeDrain = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(beforeDrain, .unknown)
        release.finish()
        try await eventually { await reader.snapshot.devices[fixture.ownerID] == .current }

        fixture.time.advance(.seconds(1_020))
        try await reader.pull()
        let atBoundary = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(atBoundary, .current)
        fixture.time.advance(.seconds(1))
        try await reader.pull()
        let expired = await reader.snapshot.devices[fixture.ownerID]
        XCTAssertEqual(expired, .stale)
        await reader.stop()
        await fixture.owner.stop()
    }

    private struct JoinFixture {
        let owner: DeviceSyncEngine
        let ownerID: String
        let joiner: DeviceSyncEngine
        let joinerID: String
        let invitation: SyncInvitation
        let joinerHome: URL
        let vault: DeviceSyncTestVault
        let relay: InMemoryDeviceSyncRelay
        let time: ManualDeviceSyncTime
    }

    private func approvedJoin(grants: [String: SyncGrant]? = nil, includeEmptyCollection: Bool = false,
                              extraCollections: Set<String> = []) async throws -> JoinFixture {
        let root = try root()
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall }, pageSize: 1)
        let owner = engine(root.appendingPathComponent("owner"), vault: DeviceSyncTestVault(), relay: relay, time: time)
        let collections: Set<String> = includeEmptyCollection ? ["device", "quota", "session"] : ["device", "quota"]
        let ownerID = try await bootstrap(owner, collections: collections.union(extraCollections))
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
                           invitation: try SyncInvitation(text: code), joinerHome: joinerHome,
                           vault: vault, relay: relay, time: time)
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
        let expectedPositions = await fixture.relay.expectedJoiningPositions()
        XCTAssertEqual(cursors, expected, file: file, line: line)
        XCTAssertEqual(delivered, expectedPositions, file: file, line: line)
        XCTAssertEqual(accepts, 1, file: file, line: line)
    }

    func testExpiredPairingStopsAutomaticJoin() async throws {
        let fixture = try await approvedJoin()
        await fixture.relay.respondToAccept(status: 410)
        do {
            try await fixture.joiner.start()
            XCTFail("Expired invitation resumed")
        } catch SyncRelayError.pairingExpired {}
        let stopped = await fixture.joiner.pollingTerminated
        XCTAssertTrue(stopped)
        let attempts = await fixture.relay.acceptRequests
        XCTAssertEqual(attempts, 1)
        await fixture.joiner.stop()
        await fixture.owner.stop()
    }

    func testCopiedIdentityRestartsReadOnlyAndObservesRevocation() async throws {
        let f = try await approvedJoin()
        try await f.joiner.completeJoin()
        try await f.joiner.store.setMetadata("identity_in_use", .bool(true))
        await f.joiner.stop()
        let client = engine(f.joinerHome, vault: f.vault, relay: f.relay, time: f.time)
        let state = try await client.start()
        XCTAssertEqual(state, .identityInUse)
        try await assertVisible(f, on: client)
        do {
            try await client.sendHeartbeat(heartbeat(at: f.time.wall, sleep: false))
            XCTFail("Copied identity wrote a heartbeat")
        } catch let error as SyncProtocolError { XCTAssertEqual(error.code, "identity_in_use") }
        try await f.owner.revoke(device: f.joinerID)
        try await client.pull()
        let revoked = await client.snapshot.local
        XCTAssertEqual(revoked, .revoked)
        await client.stop()
        await f.owner.stop()
    }

    func testVerifiedRosterForkStopsPollingAndPublication() async throws {
        let time = ManualDeviceSyncTime()
        let relay = InMemoryDeviceSyncRelay(now: { time.wall })
        let client = engine(try root(), vault: DeviceSyncTestVault(), relay: relay, time: time)
        _ = try await bootstrap(client)
        try await client.start()
        try await eventually { await relay.longPolls > 0 }
        do {
            try await client.exclusive { throw SyncProtocolError("roster_fork") }
        } catch let error as SyncProtocolError { XCTAssertEqual(error.code, "roster_fork") }
        let stopped = await client.pollingTerminated
        XCTAssertTrue(stopped)
        let before = await relay.endCursor
        do {
            try await client.sendHeartbeat(heartbeat(at: time.wall, sleep: false))
            XCTFail("Published after roster fork")
        } catch let error as SyncProtocolError { XCTAssertEqual(error.code, "roster_fork") }
        let after = await relay.endCursor
        XCTAssertEqual(after, before)
        await client.stop()
    }

    func testLocalStreamConflictDoesNotStopFeed() async throws {
        let f = try await approvedJoin()
        try await f.owner.pull()
        try await Self.setQuotaStreamState("conflict", owner: f.ownerID, store: f.owner.store)
        try await f.owner.pull()
        let state = await f.owner.snapshot.local
        XCTAssertEqual(state, .conflict)
        try await f.owner.start()
        try await eventually { await f.relay.longPolls > 0 }
        await f.owner.stop()
        await f.joiner.stop()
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
        for name in ["device", "quota"] {
            let revision = await restarted.collectionRevision(name)
            XCTAssertEqual(revision, 1)
        }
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
        let requestsBeforeRetry = await fixture.relay.joinCursors.count
        let deliveriesBeforeRetry = await fixture.relay.deliveredPositions.count
        await fixture.relay.drainJoiningFeed(from: nil)
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        let finalCursor = await fixture.relay.endCursor
        let requests = await fixture.relay.joinCursors
        let deliveries = await fixture.relay.deliveredPositions
        let expected = await fixture.relay.expectedJoiningPositions()
        XCTAssertEqual(Array(requests.dropFirst(requestsBeforeRetry)), Array(0...finalCursor))
        XCTAssertEqual(Array(deliveries.dropFirst(deliveriesBeforeRetry)), expected)
    }

    private func watchJoinCollections(on engine: DeviceSyncEngine,
                                      names: [String] = ["device", "quota"]) async -> [XCTestExpectation] {
        var notifications: [XCTestExpectation] = []
        for name in names {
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

extension DeviceSyncLifecycleTests {
    private func assertJoinError(_ engine: DeviceSyncEngine, _ code: String,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await engine.completeJoin()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? SyncProtocolError)?.code, code, file: file, line: line)
        }
    }

    private static func stagedRecordCount(_ store: isolated SyncStore) throws -> Int64? {
        try store.db().all("SELECT count(*) FROM records WHERE phase = 0").first?.first?.int
    }

    private func assertResetAndRetry(_ fixture: JoinFixture, lastRequested: Int, jumpedTo: Int? = nil,
                                     code: String, restart: Bool = false) async throws {
        await assertJoinError(fixture.joiner, code)
        let cursors = await fixture.relay.joinCursors
        let cursor = try await fixture.joiner.store.cursor()
        let pin = try await fixture.joiner.store.pin(genesis: fixture.invitation.genesis)
        let accept = try await fixture.joiner.store.metadata("accept")
        let member = await fixture.joiner.membership()
        let visible = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        XCTAssertEqual(cursors, Array(0...lastRequested) + (jumpedTo.map { [$0] } ?? []), "A bad feed is not replayed within this call")
        XCTAssertEqual(cursor, "0")
        XCTAssertEqual(pin.latest?.version, 1, "Keep the verified prefix while resetting the cursor")
        let staged = try await Self.stagedRecordCount(fixture.joiner.store)
        XCTAssertEqual(staged, 0)
        XCTAssertNotNil(accept)
        XCTAssertNil(member)
        XCTAssertTrue(visible.isEmpty)

        await fixture.relay.clearJoinPageOverrides()
        let joiner: DeviceSyncEngine
        if restart {
            await fixture.joiner.stop()
            joiner = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        } else {
            joiner = fixture.joiner
        }
        try await joiner.completeJoin()
        try await assertVisible(fixture, on: joiner)
        let retried = await fixture.relay.joinCursors
        let accepts = await fixture.relay.acceptRequests
        let end = await fixture.relay.endCursor
        XCTAssertEqual(Array(retried.dropFirst(cursors.count)), Array(0...end))
        XCTAssertEqual(accepts, 1)
    }

    func testJoinRecoversFromTruncatedChain() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        let beforeAdmission = try XCTUnwrap(admission) - 1
        let end = await fixture.relay.endCursor
        await fixture.relay.overrideJoinPage(at: beforeAdmission, next: end, drained: true)
        try await assertResetAndRetry(fixture, lastRequested: beforeAdmission, code: "truncated_chain", restart: true)
    }

    func testJoinRecoversWhenCursorSkipsRosterAndBreaksChain() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        let beforeAdmission = try XCTUnwrap(admission) - 1
        // Skip the admission roster and its packets, landing on a valid successor.
        let end = await fixture.relay.endCursor
        let current = try await fixture.owner.member()
        let previous = try XCTUnwrap(current.pin?.latest)
        let roster = try SyncRoster.signed(DeviceSyncEngine.successor(previous, signer: current.device),
                                           by: current.identity.signing)
        let publication = try DeviceSyncEngine.publication(roster, previous: previous, keys: current.identity.keys)
        try await fixture.owner.publishRoster(publication, expected: roster, current: current)
        await fixture.relay.overrideJoinPage(at: beforeAdmission, next: end, drained: false)
        try await assertResetAndRetry(fixture, lastRequested: beforeAdmission, jumpedTo: end, code: "broken_chain")
    }

    func testJoinRecoversFromNonDrainedStalledCursor() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        let beforeAdmission = try XCTUnwrap(admission) - 1
        await fixture.relay.overrideJoinPage(at: beforeAdmission, next: beforeAdmission, drained: false)
        try await assertResetAndRetry(fixture, lastRequested: beforeAdmission, code: "feed_not_drained")
    }

    func testJoinRejectsAdmissionHashMismatchAfterStaging() async throws {
        let fixture = try await approvedJoin()
        try await fixture.relay.replaceAcceptHash(invitation: fixture.invitation)
        await assertJoinError(fixture.joiner, "wrong_roster")
        let end = await fixture.relay.endCursor
        let cursor = try await fixture.joiner.store.cursor()
        let pin = try await fixture.joiner.store.pin(genesis: fixture.invitation.genesis)
        let member = await fixture.joiner.membership()
        let visible = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        XCTAssertEqual(cursor, "0")
        XCTAssertEqual(pin.latest?.version, 2)
        let staged = try await Self.stagedRecordCount(fixture.joiner.store)
        XCTAssertEqual(staged, 0)
        XCTAssertNil(member)
        XCTAssertTrue(visible.isEmpty)
        let cursors = await fixture.relay.joinCursors
        XCTAssertEqual(cursors, Array(0..<end))

    }

    func testJoinReturnsSuccessfullyWhenFinalDrainDiscoversRevocation() async throws {
        let fixture = try await approvedJoin()
        let end = await fixture.relay.endCursor
        try await interrupt(fixture, at: end)
        try await fixture.owner.revoke(device: fixture.joinerID)
        try await fixture.joiner.completeJoin()
        let state = await fixture.joiner.snapshot.local
        XCTAssertEqual(state, .revoked)
        for name in ["device", "quota"] {
            let visible = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: name)
            XCTAssertTrue(visible.isEmpty)
        }
        let pending = try await fixture.joiner.store.metadata(DeviceSyncEngine.joinDrainCollections)
        XCTAssertNil(pending)
    }

    func testResumedJoinNotifiesReadableCollectionWithoutVisibleHeadOnce() async throws {
        let fixture = try await approvedJoin(includeEmptyCollection: true)
        let admission = await fixture.relay.admissionCursor
        try await interrupt(fixture, at: XCTUnwrap(admission))
        let notified = await watchJoinCollections(on: fixture.joiner, names: ["session"])
        try await fixture.joiner.completeJoin()
        await fulfillment(of: notified, timeout: 2)
        let heads = try await fixture.joiner.store.visibleHeads(collection: "session")
        let revision = await fixture.joiner.collectionRevision("session")
        XCTAssertTrue(heads.isEmpty)
        XCTAssertEqual(revision, 1)
    }

    private func completeJoinInvalidatingRefreshes(_ fixture: JoinFixture, count: Int = 1,
                                                   failAfter: Bool = false) async throws {
        let engine = fixture.joiner
        let relay = fixture.relay
        await relay.configureRefreshInvalidation(count: count, failAfter: failAfter)
        try await DeviceSyncEngine.$beforePresenceRefresh.withValue({
            if await relay.invalidateNextRefresh() { await engine.poke() }
        }) {
            try await engine.completeJoin()
        }
    }

    func testJoinNotifiesOnceEvenWhilePresenceRefreshKeepsFailing() async throws {
        let fixture = try await approvedJoin()
        let engine = fixture.joiner
        let notified = await watchJoinCollections(on: engine)
        do {
            try await completeJoinInvalidatingRefreshes(fixture, count: 3, failAfter: true)
            XCTFail("All presence refreshes were invalidated")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .unavailable)
        }
        await fulfillment(of: notified, timeout: 2)
        let end = await fixture.relay.endCursor
        let cursors = await fixture.relay.joinCursors
        XCTAssertEqual(cursors, Array(0...end) + [end, end, end])
        let receipt = try await engine.store.metadata(DeviceSyncEngine.joinDrainCollections)
        XCTAssertEqual(receipt, .array([]))
        try await assertVisible(fixture, on: engine)
        for name in ["device", "quota"] {
            let revision = await engine.collectionRevision(name)
            XCTAssertEqual(revision, 1)
        }
    }

    private static func blockJoinMarkerDelete(_ store: isolated SyncStore) throws {
        try store.db().exec("""
            CREATE TEMP TRIGGER fail_join_marker_delete BEFORE DELETE ON metadata
            WHEN OLD.key = 'join_drain_collections'
            BEGIN SELECT RAISE(FAIL, 'test join marker cleanup failure'); END;
            """)
    }

    private static func allowJoinMarkerDelete(_ store: isolated SyncStore) throws {
        try store.db().exec("DROP TRIGGER fail_join_marker_delete")
    }

    func testJoinDoesNotReplayNotificationAfterMarkerCleanupFails() async throws {
        let fixture = try await approvedJoin()
        let engine = fixture.joiner
        let notified = await watchJoinCollections(on: engine)
        try await Self.blockJoinMarkerDelete(engine.store)
        for _ in 0..<2 {
            do {
                try await engine.completeJoin()
                XCTFail("The trigger must refuse the cleanup")
            } catch {
                XCTAssertNotNil(error as? SyncStoreError)
            }
            let receipt = try await engine.store.metadata(DeviceSyncEngine.joinDrainCollections)
            XCTAssertEqual(receipt, .array([]))
            let revision = await engine.collectionRevision("quota")
            XCTAssertEqual(revision, 1)
        }
        await fulfillment(of: notified, timeout: 2)
        try await Self.allowJoinMarkerDelete(engine.store)
        try await engine.completeJoin()
        let revision = await engine.collectionRevision("quota")
        XCTAssertEqual(revision, 1)
    }

    func testJoinResetKeepsRevocationWhenRelayReplaysOnlyThroughAdmission() async throws {
        let fixture = try await approvedJoin()
        try await fixture.owner.revoke(device: fixture.joinerID)
        let end = await fixture.relay.endCursor
        await fixture.relay.overrideJoinPage(at: end - 1, next: end - 1, drained: false)
        await assertJoinError(fixture.joiner, "feed_not_drained")
        let pin = try await fixture.joiner.store.pin(genesis: fixture.invitation.genesis)
        let cursor = try await fixture.joiner.store.cursor()
        XCTAssertEqual(cursor, "0")
        XCTAssertEqual(pin.latest?.version, 3)
        XCTAssertEqual(pin.latest?.devices[fixture.joinerID]?.active, false)

        await fixture.joiner.stop()
        let restarted = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        await fixture.relay.clearJoinPageOverrides()
        let admission = await fixture.relay.admissionCursor
        let admissionCursor = try XCTUnwrap(admission)
        await fixture.relay.overrideJoinPage(at: admissionCursor, next: admissionCursor, drained: true)
        await assertJoinError(restarted, "wrong_device")
        let member = await restarted.membership()
        let visible = try await restarted.visibleRecords(owner: fixture.ownerID, collection: "quota")
        XCTAssertNil(member)
        XCTAssertTrue(visible.isEmpty)
    }

    func testJoinRecoversAfterRelayRejectsOutOfRangeCursorWithRetainedRosterChain() async throws {
        let fixture = try await approvedJoin()
        let final = await fixture.relay.endCursor
        await fixture.relay.overrideJoinPage(at: final - 1, next: final + 100, drained: false)
        do {
            try await fixture.joiner.completeJoin()
            XCTFail("Expected the honest Relay to reject the bad checkpoint")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .invalidRequest)
        }
        let before = await fixture.relay.joinCursors
        XCTAssertEqual(before, Array(0..<final) + [final + 100])
        let pin = try await fixture.joiner.store.pin(genesis: fixture.invitation.genesis)
        let cursor = try await fixture.joiner.store.cursor()
        XCTAssertEqual(pin.history.count, 2)
        XCTAssertEqual(cursor, "0")
        await fixture.relay.clearJoinPageOverrides()
        await fixture.joiner.stop()
        let restarted = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        try await restarted.completeJoin()
        let after = await fixture.relay.joinCursors
        XCTAssertEqual(Array(after.dropFirst(before.count)), Array(0...final))
        try await assertVisible(fixture, on: restarted)
    }

    func testJoinClearsCheckpointForEveryHTTPFailureEvenWhenMappedToUnavailable() async throws {
        let fixture = try await approvedJoin()
        for _ in 0..<4 {
            let end = await fixture.relay.endCursor
            await fixture.relay.failJoinHTTP(at: end - 1)
            do {
                try await fixture.joiner.completeJoin()
                XCTFail("Expected a Relay HTTP error")
            } catch {
                XCTAssertEqual(error as? SyncRelayError, .unavailable)
            }
            let cursor = try await fixture.joiner.store.cursor()
            XCTAssertEqual(cursor, "0")
            fixture.time.advance(.seconds(301))
        }
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
    }

    private static func seedJoiningStore(_ store: isolated SyncStore) throws -> [Data] {
        let db = try store.db()
        try db.exec("""
            INSERT INTO streams VALUES ('usage','synthetic',X'05',X'02',X'03','current',1);
            INSERT INTO streams(collection,owner,candidate) VALUES ('usage','staged-only',X'05');
            INSERT INTO records VALUES (0,'usage','synthetic',0,X'01',1,1,X'01',X'02',NULL,2);
            INSERT INTO records VALUES (1,'usage','synthetic',0,X'01',1,1,X'01',X'02',X'03',0);
            INSERT INTO writers VALUES ('usage',X'01');
            INSERT INTO outbox VALUES ('usage',X'01',X'02');
            INSERT INTO packets VALUES ('usage',1,'synthetic',X'01');
            """)
        try store.setMetadata("unrelated", .bool(true))
        return try db.all("SELECT body FROM rosters ORDER BY version").compactMap { $0.first?.bytes }
    }

    private static func checkResetJoiningStore(_ store: isolated SyncStore, rosters: [Data]) throws -> [Int64] {
        let db = try store.db()
        XCTAssertEqual(try db.all("SELECT body FROM rosters ORDER BY version").compactMap { $0.first?.bytes }, rosters)
        XCTAssertEqual(try store.metadata("unrelated"), .bool(true))
        XCTAssertNotNil(try store.metadata("accept"))
        XCTAssertNotNil(try store.metadata("join"))
        XCTAssertEqual(try store.cursor(), "0")
        return try db.all("""
            SELECT (SELECT count(*) FROM records WHERE phase=0), (SELECT count(*) FROM packets),
              (SELECT count(*) FROM records WHERE phase=1 AND payload=X'03'),
              (SELECT count(*) FROM writers WHERE head=X'01'),
              (SELECT count(*) FROM outbox WHERE body=X'01' AND plaintext=X'02'),
              (SELECT count(*) FROM streams WHERE visible=X'03' AND verified=X'02' AND candidate=X'02' AND dirty=0),
              (SELECT count(*) FROM streams WHERE owner='staged-only')
            """).first?.compactMap(\.int) ?? []
    }

    func testJoinResetPreservesVisibleRecordsWritersOutboxMetadataAndRoster() async throws {
        let fixture = try await approvedJoin()
        try await interrupt(fixture, at: 1)
        let rosters = try await Self.seedJoiningStore(fixture.joiner.store)
        await fixture.relay.overrideJoinPage(at: 1, next: 1, drained: false)
        await assertJoinError(fixture.joiner, "feed_not_drained")
        let counts = try await Self.checkResetJoiningStore(fixture.joiner.store, rosters: rosters)
        XCTAssertEqual(counts, [0, 0, 1, 1, 1, 1, 0])
    }

    func testJoinNotifiesOnceWhenPresenceRefreshIsInvalidated() async throws {
        let fixture = try await approvedJoin()
        let engine = fixture.joiner
        let notified = await watchJoinCollections(on: engine)
        try await completeJoinInvalidatingRefreshes(fixture)
        await fulfillment(of: notified, timeout: 2)
        let end = await fixture.relay.endCursor
        let cursors = await fixture.relay.joinCursors
        XCTAssertEqual(cursors, Array(0...end) + [end], "Presence invalidation forces another drain")
        for name in ["device", "quota"] {
            let revision = await engine.collectionRevision(name)
            XCTAssertEqual(revision, 1)
        }
    }

    func testOrdinaryMemberCannotCompleteJoin() async throws {
        let fixture = try await approvedJoin()
        let requests = await fixture.relay.requests
        await assertJoinError(fixture.owner, "not_configured")
        let after = await fixture.relay.requests
        XCTAssertEqual(requests, after)
    }
}

extension DeviceSyncLifecycleTests {
    private func recoverFromBadFinalJoinCursor(restart: Bool) async throws {
        let fixture = try await approvedJoin()
        let end = await fixture.relay.endCursor
        await fixture.relay.replaceJoinNext(at: end - 1, with: end + 100)
        do {
            try await fixture.joiner.completeJoin()
            XCTFail("Expected Relay to reject the installed checkpoint")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .invalidRequest)
        }
        let cursor = try await fixture.joiner.store.cursor()
        let member = await fixture.joiner.membership()
        let floors = try await fixture.joiner.store.metadata("floors")
        XCTAssertEqual(cursor, "0")
        XCTAssertEqual(member?.device, fixture.joinerID)
        XCTAssertNotNil(floors)

        await fixture.relay.clearJoinPageOverrides()
        let joiner: DeviceSyncEngine
        if restart {
            await fixture.joiner.stop()
            joiner = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        } else {
            joiner = fixture.joiner
        }
        try await joiner.completeJoin()
        try await assertVisible(fixture, on: joiner)
        let cursors = await fixture.relay.joinCursors
        XCTAssertEqual(cursors, Array(0..<end) + [end + 100] + Array(0..<end))
        let retainedFloors = try await joiner.store.metadata("floors")
        XCTAssertEqual(retainedFloors, floors)
    }

    func testFirstDrainRecoversFromBadFinalJoinCursor() async throws {
        try await recoverFromBadFinalJoinCursor(restart: false)
    }

    func testFirstDrainRecoversFromBadFinalJoinCursorAfterRestart() async throws {
        try await recoverFromBadFinalJoinCursor(restart: true)
    }

    func testFirstDrainRecoversWhenJoinFeedSkippedKeyPackets() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        let end = await fixture.relay.endCursor
        await fixture.relay.overrideJoinPage(at: try XCTUnwrap(admission), next: end, drained: true)
        await assertJoinError(fixture.joiner, "keys_unavailable")
        let cursor = try await fixture.joiner.store.cursor()
        let configuration = try await fixture.joiner.store.metadata("configuration")
        XCTAssertEqual(cursor, "0")
        XCTAssertEqual(configuration?["phase"], .string("member"))
        await fixture.relay.clearJoinPageOverrides()
        fixture.time.advance(.seconds(301))
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
    }

    func testFirstDrainDoesNotRewindWhenVaultWriteFails() async throws {
        let fixture = try await approvedJoin()
        let end = await fixture.relay.endCursor
        let vault = fixture.vault
        await fixture.relay.beforeJoinPage(at: end) { vault.setLocked(true) }
        await assertJoinError(fixture.joiner, "keys_unavailable")
        let cursor = try await fixture.joiner.store.cursor()
        XCTAssertEqual(cursor, String(end))
        vault.setLocked(false)
        fixture.time.advance(.seconds(301))
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
    }

    private static func addCursorDeleteTrigger(_ store: isolated SyncStore, statement: String) throws {
        try store.db().exec("""
            CREATE TEMP TRIGGER join_cursor_cleanup_probe BEFORE DELETE ON metadata
            WHEN OLD.key = 'cursor'
            BEGIN \(statement); END;
            """)
    }

    func testJoinDiscardFailurePreservesUnauthorizedAndItsBackoff() async throws {
        let fixture = try await approvedJoin()
        try await interrupt(fixture, at: 1)
        try await Self.addCursorDeleteTrigger(fixture.joiner.store, statement: "SELECT RAISE(FAIL, 'cleanup failed')")
        await fixture.relay.respond(status: 401)
        do {
            try await fixture.joiner.completeJoin()
            XCTFail("Expected unauthorized")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .unauthorized)
        }
        let state = await fixture.joiner.snapshot.local
        let until = try await fixture.joiner.store.metadata("rejected_until")
        let cursor = try await fixture.joiner.store.cursor()
        XCTAssertEqual(state, .rejected)
        XCTAssertNotNil(until)
        XCTAssertEqual(cursor, "1")
    }

    func testWaitingForApprovalDoesNotDiscardEmptyJoinProgress() async throws {
        let fixture = try await approvedJoin()
        let store = await fixture.joiner.store
        try await store.setMetadata("cursor", .string("0"))
        try await Self.addCursorDeleteTrigger(store, statement:
            "INSERT INTO metadata VALUES ('cleanup_probe', X'74727565')")
        await fixture.relay.respondToAccept(status: 404)
        do {
            try await fixture.joiner.completeJoin()
            XCTFail("Expected the missing accept slot")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .notFound)
        }
        let probe = try await store.metadata("cleanup_probe")
        XCTAssertNil(probe)
    }

    func testJoinRejectsOversizedCursorByUTF8ByteCount() throws {
        func page(_ cursor: String) throws -> SyncFeedPage {
            try SyncFeedPage(.object(["next_after": .string(cursor), "drained": .bool(true), "changes": .array([])]))
        }
        let withinLimit = String(repeating: "é", count: 64)
        XCTAssertEqual(try page(withinLimit).next, withinLimit)
        XCTAssertThrowsError(try page(withinLimit + "0")) {
            XCTAssertEqual($0 as? SyncRelayError, .invalidResponse)
        }
    }

    func testJoinRetriesMalformedDataButPreservesRosterValidationError() async throws {
        let fixture = try await approvedJoin()
        for kind in [SyncFeedPage.Kind.head, .record, .keyPacket] {
            await fixture.relay.overrideJoinObject(at: 1, kind: kind, object: .object([:]))
            await assertJoinError(fixture.joiner, "feed_not_drained")
            let cursor = try await fixture.joiner.store.cursor()
            XCTAssertEqual(cursor, "0")
        }
        let pin = try await fixture.joiner.store.pin(genesis: fixture.invitation.genesis)
        let genesis = try XCTUnwrap(pin.latest)
        let otherWorkspace = UUID().uuidString.lowercased()
        await fixture.relay.overrideJoinObject(at: 1, kind: .roster,
            object: genesis.wire.setting("workspace", .string(otherWorkspace)))
        await assertJoinError(fixture.joiner, "wrong_workspace")
        await fixture.relay.clearJoinPageOverrides()
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
    }

    func testCancellationDuringJoinPreservesCheckpointAndStagedRecords() async throws {
        let fixture = try await approvedJoin()
        let admission = await fixture.relay.admissionCursor
        let boundary = try XCTUnwrap(admission)
        await fixture.relay.waitForCancellation(at: boundary)
        let joining = Task { try await fixture.joiner.completeJoin() }
        defer { joining.cancel() }
        try await eventually { await fixture.relay.joinCursors.last == boundary }
        let stagedBefore = try await Self.stagedRecordCount(fixture.joiner.store)
        joining.cancel()
        do {
            try await joining.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let cursor = try await fixture.joiner.store.cursor()
        let stagedAfter = try await Self.stagedRecordCount(fixture.joiner.store)
        XCTAssertEqual(cursor, String(boundary))
        XCTAssertEqual(stagedBefore, 2)
        XCTAssertEqual(stagedAfter, stagedBefore)
    }

    func testJoinReplaysThreeRetainedRostersAndPinsNewSuccessor() async throws {
        let fixture = try await approvedJoin()
        func publishSuccessor(after previous: SyncRoster) async throws -> SyncRoster {
            let current = try await fixture.owner.member()
            let roster = try SyncRoster.signed(DeviceSyncEngine.successor(previous, signer: current.device),
                                               by: current.identity.signing)
            let publication = try DeviceSyncEngine.publication(roster, previous: previous, keys: current.identity.keys)
            try await fixture.owner.publishRoster(publication, expected: roster, current: current)
            return roster
        }
        let current = try await fixture.owner.member()
        let admission = try XCTUnwrap(current.pin?.latest)
        let third = try await publishSuccessor(after: admission)
        let end = await fixture.relay.endCursor
        // Serve version 3 without draining, and reject the next page.
        await fixture.relay.overrideJoinObject(at: end - 1, kind: .roster, object: third.wire)
        await fixture.relay.overrideJoinPage(at: end, next: end, drained: false)
        await assertJoinError(fixture.joiner, "feed_not_drained")
        let pin = try await fixture.joiner.store.pin(genesis: fixture.invitation.genesis)
        XCTAssertEqual(pin.history.count, 3)
        _ = try await publishSuccessor(after: third)
        await fixture.relay.clearJoinPageOverrides()
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        let latest = try await fixture.joiner.store.pin(genesis: fixture.invitation.genesis)
        XCTAssertEqual(latest.latest?.version, 4)
    }

    func testMacStartupFailureForRevokedPendingJoinKeepsJoiningStage() async throws {
        let fixture = try await approvedJoin()
        try await fixture.owner.revoke(device: fixture.joinerID)
        var presentation = DeviceSyncPresentation()
        do {
            _ = try await fixture.joiner.start(automaticPull: false)
            XCTFail("Expected startup to reject the revoked applicant")
        } catch {
            XCTAssertEqual((error as? SyncProtocolError)?.code, "wrong_device")
            presentation.recordStartupFailure(error, status: await fixture.joiner.snapshot,
                                              verification: try await fixture.joiner.pendingJoinVerification())
        }
        XCTAssertEqual(DeviceSyncStage(presentation, privacyMode: false), .joining)
        XCTAssertFalse(presentation.isMember)
        XCTAssertEqual(presentation.error, .invalidInput)
    }
}

extension DeviceSyncLifecycleTests {
    private func assertOneJoinReplay(_ fixture: JoinFixture,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        let cursors = await fixture.relay.joinCursors
        let starts = cursors.indices.filter { cursors[$0] == 0 }
        XCTAssertEqual(starts.count, 2, file: file, line: line)
        if let replay = starts.dropFirst().first {
            let end = await fixture.relay.endCursor
            XCTAssertEqual(Array(cursors[replay...]), Array(0..<end), file: file, line: line)
        }
    }

    func testJoinReplayDiscardsKeyPacketForUnknownGeneration() async throws {
        let fixture = try await approvedJoin()
        try await fixture.relay.poisonJoiningKeyPacket()
        await assertJoinError(fixture.joiner, "keys_unavailable")
        let cursor = try await fixture.joiner.store.cursor()
        XCTAssertEqual(cursor, "0")
        let replayed = try await fixture.joiner.store.metadata("join_drain_replayed")
        XCTAssertEqual(replayed, .bool(true))

        await fixture.relay.clearJoinPageOverrides()
        fixture.time.advance(.seconds(301))
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        await assertOneJoinReplay(fixture)
        let marker = try await fixture.joiner.store.metadata("join_drain_replayed")
        XCTAssertNil(marker)
    }

    private static func rejectJoinReplayWrite(_ store: isolated SyncStore) throws {
        try store.db().exec("""
            CREATE TEMP TRIGGER reject_join_replay BEFORE INSERT ON metadata
            WHEN NEW.key = 'join_drain_replayed'
            BEGIN SELECT RAISE(FAIL, 'verified incomplete head must not replay'); END;
            """)
    }

    func testJoinDownloadsOnceWhenVerifiedUsageHeadIsSignedIncomplete() async throws {
        let fixture = try await approvedJoin(extraCollections: ["usage"])
        let id = "-/codex/2030-01-02T03/0"
        let payload = SyncJSON.object([
            "schema": .int(1), "kind": .string("usage_hour"), "id": .string(id),
            "harness": .string("codex"), "hour": .string("2030-01-02T03:00:00Z"),
            "parser": .int(1), "via": .null, "events": .array([
                .object(["id": .null, "t": .int(1_893_553_200), "m": .string("example"),
                         "s": .string("example-session"), "in": .int(1), "out": .int(0),
                         "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])
            ])
        ])
        try await fixture.owner.submit(collection: "usage", changes: [.init(identifier: id, payload: payload)], complete: false)
        try await fixture.owner.sendHeartbeat(heartbeat(at: fixture.time.wall + 1, sleep: false))
        try await Self.rejectJoinReplayWrite(fixture.joiner.store)

        try await fixture.joiner.completeJoin()
        await assertSinglePass(fixture)
        let store = await fixture.joiner.store
        let scope = SyncScope(workspace: fixture.invitation.workspace, collection: "usage", owner: fixture.ownerID)
        let verified = try await store.head(scope, phase: .staged)
        let candidates = try await store.checkpoints(candidate: true)
        let states = try await store.streamStates()
        let replayed = try await store.metadata("join_drain_replayed")
        XCTAssertEqual(verified?.complete, false)
        XCTAssertEqual(verified?.count, 1)
        XCTAssertEqual(verified?.checkpoint, candidates[fixture.ownerID]?["usage"])
        XCTAssertEqual(states[fixture.ownerID]?["usage"], "incomplete")
        XCTAssertNil(replayed)
    }

    func testIncompleteReadableJoinStreamReplaysOnceAndRecovers() async throws {
        let fixture = try await approvedJoin()
        await fixture.relay.withholdQuotaRecords(forPasses: 1, includingHeads: true)
        try await fixture.joiner.completeJoin()
        try await assertVisible(fixture, on: fixture.joiner)
        await assertOneJoinReplay(fixture)
    }

    func testJoinReplaysWhenHeartbeatAdvertisesAnOmittedHead() async throws {
        let fixture = try await approvedJoin()
        let start = await fixture.relay.endCursor
        // Keep the admitted quota checkpoint in the feed. Only the visible
        // heartbeat will say that a newer, entirely omitted update exists.
        try await fixture.owner.submit(collection: "quota", changes: [
            .init(identifier: "synthetic", payload: .object([
                "schema": .int(1), "kind": .string("quota_snapshot"), "revision": .int(2)
            ]))
        ])
        try await fixture.owner.sendHeartbeat(heartbeat(at: fixture.time.wall + 1, sleep: false))
        await fixture.relay.withholdQuotaRecords(forPasses: 1, includingHeads: true, startingAt: start)
        try await fixture.joiner.completeJoin()
        await assertOneJoinReplay(fixture)
        let visible = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        XCTAssertEqual(visible.first?["revision"], .int(2))
    }

    func testJoinReplayBudgetSurvivesRestartAndAnotherBadPacketDoesNotClear() async throws {
        let fixture = try await approvedJoin()
        try await fixture.relay.poisonJoiningKeyPacket()
        await assertJoinError(fixture.joiner, "keys_unavailable")

        await fixture.joiner.stop()
        fixture.time.advance(.seconds(301))
        let restarted = engine(fixture.joinerHome, vault: fixture.vault, relay: fixture.relay, time: fixture.time)
        await assertJoinError(restarted, "keys_unavailable")
        let cursor = try await restarted.store.cursor()
        let packets = try await restarted.store.packets(recipient: fixture.joinerID)
        XCTAssertNotEqual(cursor, "0")
        XCTAssertTrue(packets.contains { $0.index.generation == 99 })
        let cursors = await fixture.relay.joinCursors
        XCTAssertEqual(cursors.filter { $0 == 0 }.count, 2)

        _ = try await restarted.leave()
        let marker = try await restarted.store.metadata("join_drain_replayed")
        XCTAssertNil(marker)
    }

    private struct ReplaySnapshot: Equatable {
        let verified: [String: [String: SyncCheckpoint]]
        let visibleQuotaHeads: [String: Data]
        let rosters: [Data]
        let arrival: [Int64]
        let floors: SyncJSON?
        let configuration: SyncJSON?
    }

    private static func replaySnapshot(_ store: isolated SyncStore) throws -> ReplaySnapshot {
        let db = try store.db()
        return ReplaySnapshot(
            verified: try store.checkpoints(),
            visibleQuotaHeads: try store.visibleHeads(collection: "quota"),
            rosters: try db.all("SELECT body FROM rosters ORDER BY version").compactMap { $0.first?.bytes },
            arrival: try db.all("SELECT received FROM sync_range_times ORDER BY collection").compactMap { $0.first?.int },
            floors: try store.metadata("floors"),
            configuration: try store.metadata("configuration"))
    }

    private static func checkReplayStorage(_ store: isolated SyncStore, afterReplay: Bool) throws {
        let db = try store.db()
        for table in ["records", "buckets"] {
            let count = try db.all("SELECT count(*) FROM \(table) WHERE phase = 0").first?.first?.int
            if afterReplay { XCTAssertEqual(count, 0, table) }
            else { XCTAssertGreaterThan(count ?? 0, 0, table) }
        }
    }

    func testJoinReplayPreservesVerifiedAndVisibleDataAndClearsStagedDigests() async throws {
        let fixture = try await approvedJoin()
        let joiner = fixture.joiner
        try await joiner.completeJoin()
        try await assertVisible(fixture, on: joiner)
        await assertSinglePass(fixture)
        let before = try await Self.replaySnapshot(joiner.store)
        let visible = try await joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        let account = try XCTUnwrap(before.configuration?["account"]?.text)
        let keys = try await joiner.vault.read(account).keys
        XCTAssertFalse(keys.isEmpty)
        XCTAssertFalse(before.arrival.isEmpty)
        try await Self.checkReplayStorage(joiner.store, afterReplay: false)

        // A successful data drain can precede the final presence refresh. Put
        // the engine back at that boundary and reject its next feed cursor.
        try await joiner.store.setMetadata(DeviceSyncEngine.joinDrainCollections, .array([]))
        let end = await fixture.relay.endCursor
        try await joiner.store.setMetadata("cursor", .string(String(end + 1)))
        do {
            try await joiner.completeJoin()
            XCTFail("Expected Relay to reject the cursor")
        } catch {
            XCTAssertEqual(error as? SyncRelayError, .invalidRequest)
        }

        let after = try await Self.replaySnapshot(joiner.store)
        let retained = try await joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        let retainedKeys = try await joiner.vault.read(account).keys
        XCTAssertEqual(retained, visible)
        XCTAssertEqual(retainedKeys, keys)
        XCTAssertEqual(after, before)
        try await Self.checkReplayStorage(joiner.store, afterReplay: true)
        let packets = try await joiner.store.packets(recipient: fixture.joinerID)
        XCTAssertTrue(packets.isEmpty)
    }

    func testJoinTransferLimitReplaysAtMostOnceAndKeepsVisibleRecords() async throws {
        let fixture = try await approvedJoin()
        // Like a read cap, withhold quota bodies while continuing to serve
        // heads, key packets and the device collection on every pass.
        await fixture.relay.withholdQuotaRecords(forPasses: .max)
        try await fixture.joiner.completeJoin()
        await assertOneJoinReplay(fixture)
        let presence = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "device")
        let quota = try await fixture.joiner.visibleRecords(owner: fixture.ownerID, collection: "quota")
        let states = try await fixture.joiner.store.streamStates()
        let replayMarker = try await fixture.joiner.store.metadata("join_drain_replayed")
        XCTAssertEqual(presence.count, 1)
        XCTAssertTrue(quota.isEmpty)
        XCTAssertEqual(states[fixture.ownerID]?["quota"], "incomplete")
        XCTAssertNil(replayMarker)
    }
}

extension DeviceSyncLifecycleTests {
    private struct QuotaWithdrawalFixture {
        let home: URL
        let time = ManualDeviceSyncTime()
        let vault = DeviceSyncTestVault()
        let relay: InMemoryDeviceSyncRelay
        var settings: URL { home.appendingPathComponent("settings.json") }

        init(home: URL) {
            self.home = home
            let time = self.time
            relay = InMemoryDeviceSyncRelay(now: { time.wall })
        }

        func engine(privacyPaused: @escaping @Sendable () -> Bool = { false }) -> DeviceSyncEngine {
            let settings = settings
            return DeviceSyncEngine(store: SyncStore(homeDirectory: home.path),
                vault: SyncIdentityStore(backend: vault.backend), attempts: 1, transport: { try await relay.send($0) },
                timing: time.timing, privacyPaused: privacyPaused, quotaPublicationPolicy: { DeviceSyncPreferences.publicationPolicy(from: settings) })
        }

        func setConsent(_ value: QuotaAmountsConsent?, quotaEnabled: Bool = true) throws {
            var object: [String: Any] = ["syncQuota": quotaEnabled]
            object["quotaAmountsConsent"] = value?.rawValue
            try JSONSerialization.data(withJSONObject: ["deviceSync": object]).write(to: settings, options: .atomic)
        }

        func localQuota(withShares: Bool = false) -> DeviceSyncLocalQuota {
            let now = Date(timeIntervalSince1970: Double(time.wall))
            let account = AccountIdentity(id: "fixture", tool: .kiro, source: .cliDetected)
            let bucket = QuotaBucket(id: "kiro.credits", title: "Credits", shortLabel: "Credits", usedPercent: 50,
                groupTitle: "7345678.91 / 14691357.82 covered",
                shares: withShares ? [.init(label: "Other", usedPercent: 50)] : nil,
                amount: .init(used: 3_672_839.4561725, limit: 7_345_678.912345, unit: .credits, observedAt: now))
            return .init(identity: account, snapshot: .init(accountId: account.id, tool: .kiro, buckets: [bucket], queriedAt: now))
        }

        func publish(_ engine: DeviceSyncEngine) async throws {
            try await DeviceSyncQuotaService(engine: engine).publish(local: [localQuota()], enabled: true,
                now: Date(timeIntervalSince1970: Double(time.wall)))
        }
    }

    private func quotaFixture() async throws -> (QuotaWithdrawalFixture, DeviceSyncEngine) {
        let fixture = QuotaWithdrawalFixture(home: try root())
        let engine = fixture.engine()
        _ = try await bootstrap(engine, collections: ["device", "quota"])
        return (fixture, engine)
    }

    private func quotaPending(_ engine: DeviceSyncEngine) async throws -> SyncStore.Pending? {
        try await engine.store.pending("quota").first
    }

    private func quotaPublished(_ engine: DeviceSyncEngine) async throws -> SyncJSON {
        let rows = try await engine.publishedRecords(collection: "quota")
        return try XCTUnwrap(rows.first { $0["kind"] == .string("quota_snapshot") })
    }

    private func quotaMoney(_ row: SyncJSON) -> SyncJSON? {
        row["accounts"]?.items?.first?["buckets"]?.items?.first?["money"]
    }

    func testQuotaConsentDefaultsAndLegacyRewriteWithdrawsWithoutIdentityReadiness() async throws {
        let (fixture, engine) = try await quotaFixture()
        try await fixture.publish(engine)
        let fresh = try await quotaPublished(engine)
        XCTAssertNil(quotaMoney(fresh))
        try fixture.setConsent(nil)
        fixture.time.advance(.seconds(61))
        try await fixture.publish(engine)
        let legacy = try await quotaPublished(engine)
        XCTAssertNil(quotaMoney(legacy))

        try fixture.setConsent(.agreed)
        fixture.time.advance(.seconds(61))
        try await fixture.publish(engine)
        let agreed = try await quotaPublished(engine)
        XCTAssertNotNil(quotaMoney(agreed))
        let snapshot = try XCTUnwrap(SyncQuota.Record(agreed, now: fixture.time.wall)?.entries.first)
            .snapshot(source: .init(deviceID: "fixture", isRemote: true))
        let mcp = String(decoding: try JSONEncoder().encode(MCPQuotaAccountDTO(synced: snapshot)), as: UTF8.self)
        XCTAssertFalse(mcp.contains("7345678912345"))
        XCTAssertFalse(mcp.contains("7345678.91"))
        XCTAssertEqual(agreed["accounts"]?.items?.first?["account"], legacy["accounts"]?.items?.first?["account"])

        // An older build overwrites deviceSync without the consent key. No
        // quota service or identity loading is needed for the withdrawal.
        try fixture.setConsent(nil)
        try await engine.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false))
        let withdrawn = try await quotaPublished(engine)
        XCTAssertNil(quotaMoney(withdrawn))
        XCTAssertEqual(withdrawn["accounts"]?.items?.first?["account"], agreed["accounts"]?.items?.first?["account"])
        let commits = await fixture.relay.commits
        XCTAssertEqual(commits.suffix(2).map(\.collection), ["quota", "device"])
        await engine.stop()
    }

    func testQuotaConsentDeclineAtomicallyReplacesUnsentEnvelopeAtSameHead() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        let local = fixture.localQuota()
        let now = fixture.time.wall
        let entry = try XCTUnwrap(SyncQuota.entry(local, scalar: Data(repeating: 1, count: 32),
            device: "fixture", now: now, includeAmounts: true))
        let record = SyncQuota.Record(publishedAt: now, entries: [entry])
        let work = DeviceSyncEngine.plaintext([.init(identifier: "quota", payload: try record.fittedWire())],
            reset: false, complete: true).setting("transport_attempted", .bool(false))
        let pending = try await engine.makeCommit("quota", work: work)
        try await engine.store.save(pending)

        try fixture.setConsent(.declined)
        let row = try await quotaPublished(engine) // Its writer read flushes first.
        XCTAssertNil(quotaMoney(row))
        let commits = await fixture.relay.commits.filter { $0.collection == "quota" }
        XCTAssertEqual(commits.count, 1)
        let replacement = try XCTUnwrap(commits.first?.bytes)
        XCTAssertNotEqual(replacement, pending.body)
        let old = try SyncJSON.parse(pending.body)["head"]
        let new = try SyncJSON.parse(replacement)["head"]
        XCTAssertEqual(new?["head"], old?["head"])
        XCTAssertEqual(new?["previous"], old?["previous"])
        await engine.stop()
    }

    func testQuotaUnknownReceiptReplaysExactlyThenWithdrawsAfterOfflineRestart() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        await fixture.relay.loseNextQuotaReceipt()
        do {
            try await fixture.publish(engine)
            XCTFail("Expected the original acknowledgement to be lost")
        } catch { XCTAssertFalse(String(describing: error).contains("7345678912345")) }
        let saved = try await quotaPending(engine)
        let original = try XCTUnwrap(saved)
        // Old rows without the marker must be handled as already attempted.
        let oldWork = try SyncJSON.parse(original.plaintext).setting("transport_attempted", nil)
        try await engine.store.updatePending(original, plaintext: oldWork.encoded())
        try fixture.setConsent(.declined)
        await engine.stop()

        let restarted = fixture.engine()
        await fixture.relay.respond(status: 503)
        _ = try await restarted.start(automaticPull: false)
        let whileOffline = try await quotaPending(restarted)
        XCTAssertEqual(whileOffline?.body, original.body)
        await restarted.stop()

        await fixture.relay.respond(status: 200)
        let resumed = fixture.engine()
        _ = try await resumed.start(automaticPull: false)
        let row = try await quotaPublished(resumed)
        XCTAssertNil(quotaMoney(row))
        let attempts = await fixture.relay.commits.filter { $0.collection == "quota" }.map(\.bytes)
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(attempts.first, original.body)
        XCTAssertEqual(attempts.dropFirst().first, original.body)
        XCTAssertNotEqual(attempts.last, original.body)
        await resumed.stop()
    }

    func testQuotaDefiniteRefusalsDiscardTheOriginalAndRebuildWithoutAmounts() async throws {
        for (status, code) in [(409, "stale_generation"), (409, "roster_conflict"), (507, "storage_pressure")] {
            let (fixture, engine) = try await quotaFixture()
            try fixture.setConsent(.agreed)
            await fixture.relay.respondToQuota([.init(status: 507, body: Data())])
            do {
                try await fixture.publish(engine)
                XCTFail("A bare 507 cannot acknowledge an envelope")
            } catch { XCTAssertEqual(error as? SyncRelayError, .httpStatus(507)) }
            let saved = try await quotaPending(engine)
            let original = try XCTUnwrap(saved)
            try fixture.setConsent(.declined)
            await fixture.relay.respondToQuota([.init(status: status, body: Data("{\"error\":\"\(code)\"}".utf8))])
            try await engine.withdrawQuotaAmounts()
            let row = try await quotaPublished(engine)
            XCTAssertNil(quotaMoney(row), code)
            let attempts = await fixture.relay.commits.filter { $0.collection == "quota" }.map(\.bytes)
            XCTAssertEqual(attempts.count, 3, code)
            XCTAssertEqual(attempts.dropFirst().first, original.body, code)
            XCTAssertNotEqual(attempts.last, original.body, code)
            await engine.stop()
        }
    }

    func testQuotaWithdrawalSurvivesLostCleanReceiptAndBlocksOtherCollections() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        try await fixture.publish(engine)
        try fixture.setConsent(.declined)
        await fixture.relay.loseNextQuotaReceipt()
        do {
            try await engine.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false))
            XCTFail("Presence must wait behind the withdrawal")
        } catch {}
        let queued = try await quotaPending(engine)
        let clean = try XCTUnwrap(queued)
        XCTAssertNil(quotaMoney(try XCTUnwrap(SyncJSON.parse(clean.plaintext)["changes"]?.items?.first?["payload"])))
        let before = await fixture.relay.commits
        XCTAssertEqual(before.map(\.collection), ["quota", "quota"])
        await engine.stop()

        let resumed = fixture.engine()
        try await resumed.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false))
        let after = await fixture.relay.commits
        XCTAssertEqual(after.map(\.collection), ["quota", "quota", "quota", "device"])
        XCTAssertEqual(after.dropFirst(2).first?.bytes, clean.body)
        let amount = try await quotaMoney(quotaPublished(resumed))
        XCTAssertNil(amount)
        await resumed.stop()
    }

    func testQuotaOneShotWithdrawalWhilePausedClosesStoreAndPublishesOnlyQuota() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        try await fixture.publish(engine)
        await engine.stop()
        try await engine.withdrawQuotaAmounts(force: false)
        let paused = await fixture.relay.commits
        XCTAssertEqual(paused.map(\.collection), ["quota"])

        try fixture.setConsent(.declined)
        try await engine.withdrawQuotaAmounts()
        let after = await fixture.relay.commits
        XCTAssertEqual(after.map(\.collection), ["quota", "quota"])
        let context = await engine.context
        XCTAssertNil(context)
        let row = try await quotaPublished(engine)
        XCTAssertNil(quotaMoney(row))
        await engine.stop()
    }

    func testQuotaConcurrentCloseAndPublishSettlesBeforePresence() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        await fixture.relay.stallNextCommit()
        let publishing = Task { try await fixture.publish(engine) }
        try await eventually { await fixture.relay.commitBlocked }
        let stored = try await quotaPending(engine)
        let original = try XCTUnwrap(stored)
        try fixture.setConsent(.declined)
        let presence = Task { try await engine.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false)) }
        publishing.cancel()
        do { try await publishing.value; XCTFail("Expected cancellation") }
        catch { XCTAssertFalse(String(describing: error).contains("7345678912345")) }
        try await presence.value
        let commits = await fixture.relay.commits
        XCTAssertEqual(commits.map(\.collection), ["quota", "quota", "device"])
        XCTAssertEqual(commits.first?.bytes, original.body)
        XCTAssertFalse(commits.contains { String(decoding: $0.bytes, as: UTF8.self).contains("7345678912345") })
        let row = try await quotaPublished(engine)
        XCTAssertNil(quotaMoney(row))
        await engine.stop()
    }
    func testQuotaClaudeWebSourceKeepsEmailTagAndDoesNotRetagHistory() async throws {
        let (fixture, engine) = try await quotaFixture()
        let identity = AccountIdentity(id: "fixture-claude", tool: .claude, source: .oauthCLI)
        let now = Date(timeIntervalSince1970: Double(fixture.time.wall))
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Wk", usedPercent: 20)
        var quota = AccountQuota(accountId: identity.id, tool: .claude, buckets: [bucket], queriedAt: now)
        let email = "fixture@example.invalid"
        let service = DeviceSyncQuotaService(engine: engine)
        try await service.publish(local: [.init(identity: identity, snapshot: quota, portableEmail: email)],
                                  enabled: true, now: now)
        let old = try await quotaPublished(engine)
        quota.bindAmountProviderID("fixture-organization")
        let local = DeviceSyncLocalQuota(identity: identity, snapshot: quota, portableEmail: email)
        fixture.time.advance(.seconds(1))
        try await service.publish(local: [local], enabled: true, now: now.addingTimeInterval(1))
        let replaced = try await quotaPublished(engine)
        let accounts = try XCTUnwrap(replaced["accounts"]?.items)
        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(accounts.first?["account"], old["accounts"]?.items?.first?["account"])
        let scalar = await engine.collectionKey("quota")
        let orgTag = SyncQuota.accountHash(tool: .claude, fields: [.text("provider-id"), .text("fixture-organization")],
                                           scalar: try XCTUnwrap(scalar))
        XCTAssertNotEqual(accounts.first?["account"]?.text, orgTag)
        XCTAssertEqual(SyncQuota.claudeOrganizationTag(local, scalar: try XCTUnwrap(scalar))?.hash, orgTag)
        let commits = await fixture.relay.commits.filter { $0.collection == "quota" }
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(local.snapshot?.accountId, identity.id)
        XCTAssertEqual(local.snapshot?.buckets.first?.id, bucket.id)
        await engine.stop()
    }

    func testQuotaWithdrawalKeepsHiddenListsFromDraftSixVector() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "quota", withExtension: "json", subdirectory: "device-sync-v2"))
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(file["cases"] as? [String: [String: Any]])
        let vector = try XCTUnwrap(cases["withdraw-amounts-keep-hidden-lists"])
        let records = try XCTUnwrap(vector["records"] as? [String: Any])
        let source = try SyncJSON.decode(JSONSerialization.data(withJSONObject: XCTUnwrap(records.values.first)))
        let expected = try SyncJSON.decode(JSONSerialization.data(withJSONObject: XCTUnwrap(vector["expected"])))
        let now = try XCTUnwrap(vector["now"] as? Int64)

        let fixture = QuotaWithdrawalFixture(home: try root())
        fixture.time.shiftWall(by: now - fixture.time.wall)
        let engine = fixture.engine()
        _ = try await bootstrap(engine, collections: ["device", "quota"])
        try fixture.setConsent(.agreed)
        // Seed the actual writer record. Without a separate fallback, the
        // engine must use and sanitize this record when consent changes.
        try await engine.submit(collection: "quota", changes: [.init(identifier: "quota", payload: source)])
        let published = try await quotaPublished(engine)
        XCTAssertNotNil(quotaMoney(published))
        try fixture.setConsent(.declined)
        try await engine.withdrawQuotaAmounts()
        let withdrawn = try await quotaPublished(engine)
        XCTAssertEqual(try withdrawn.encoded(), try XCTUnwrap(expected["after"]?["snapshot"]).encoded())
        await engine.stop()
    }

    func testQuotaWithdrawalKeepsTheCappedAccountSelectionThenDeletesWhenDisabled() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        let now = fixture.time.wall
        let local = (0...256).map { index -> DeviceSyncLocalQuota in
            let id = "fixture-credit-\(index)"
            let at = Date(timeIntervalSince1970: Double(now - Int64(index)))
            let account = AccountIdentity(id: id, tool: .kiro, source: .cliDetected)
            let bucket = QuotaBucket(id: "kiro.credits", title: "Credits", shortLabel: "Credits", usedPercent: 50,
                                     amount: .init(used: 5, limit: 10, unit: .credits, observedAt: at))
            return .init(identity: account,
                         snapshot: .init(accountId: id, tool: .kiro, buckets: [bucket], queriedAt: at))
        }
        try await DeviceSyncQuotaService(engine: engine).publish(local: Array(local.reversed()), enabled: true,
            now: Date(timeIntervalSince1970: Double(now)))
        let before = try await quotaPublished(engine)
        let selected = try XCTUnwrap(before["accounts"]?.items)
        XCTAssertEqual(selected.compactMap { $0["fetched_at"]?.number }.sorted(), Array((now - 255)...now))
        XCTAssertTrue(selected.allSatisfy { $0["buckets"]?.items?.first?["money"] != nil })

        try fixture.setConsent(.declined)
        try await engine.withdrawQuotaAmounts()
        let after = try await quotaPublished(engine)
        let clean = try XCTUnwrap(after["accounts"]?.items)
        XCTAssertEqual(clean.map { $0["account"] }, selected.map { $0["account"] })
        XCTAssertTrue(clean.allSatisfy { $0["buckets"]?.items?.first?["money"] == nil })

        try fixture.setConsent(.declined, quotaEnabled: false)
        try await engine.withdrawQuotaAmounts()
        let rows = try await engine.publishedRecords(collection: "quota")
        XCTAssertFalse(rows.contains { $0["kind"] == .string("quota_snapshot") })
        await engine.stop()
    }

    func testQuotaWithdrawalDeletesWhenTheFullCandidateCannotBePublished() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        let now = fixture.time.wall
        let local = fixture.localQuota()
        let entry = try XCTUnwrap(SyncQuota.entry(local, scalar: Data(count: 32), device: "fixture",
                                                now: now, includeAmounts: true))
        let record = SyncQuota.Record(publishedAt: now, entries: [entry])
        // A null amount-free fit is the publisher's deletion signal.
        try await engine.submit(collection: "quota",
                                changes: [.init(identifier: "quota", payload: try record.fittedWire())],
                                quotaFallback: .null)
        let published = try await quotaPublished(engine)
        XCTAssertNotNil(quotaMoney(published))
        try fixture.setConsent(.declined)
        try await engine.withdrawQuotaAmounts()
        let rows = try await engine.publishedRecords(collection: "quota")
        XCTAssertFalse(rows.contains { $0["kind"] == .string("quota_snapshot") })
        await engine.stop()
    }

    func testQuotaCancellationBeforeTransportKeepsEnvelopeReplaceable() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        let (stream, ready) = AsyncStream<Void>.makeStream()
        let publishing = Task {
            try await DeviceSyncEngine.$beforeQuotaTransport.withValue({
                ready.yield(())
                try? await Task.sleep(for: .seconds(60))
            }) { try await fixture.publish(engine) }
        }
        for await _ in stream { break }
        publishing.cancel()
        do { try await publishing.value; XCTFail("Expected cancellation before transport") }
        catch is CancellationError {}
        let queued = try await quotaPending(engine)
        let original = try XCTUnwrap(queued)
        XCTAssertEqual(try SyncJSON.parse(original.plaintext)["transport_attempted"], .bool(false))
        try fixture.setConsent(.declined)
        try await engine.withdrawQuotaAmounts()
        let commits = await fixture.relay.commits.filter { $0.collection == "quota" }
        XCTAssertEqual(commits.count, 1)
        XCTAssertNotEqual(commits.first?.bytes, original.body)
        await engine.stop()
    }

    func testQuotaWithdrawalStoragePressureFallsBackToDeletionAfterRestart() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        try await fixture.publish(engine)
        try fixture.setConsent(.declined)
        await fixture.relay.respondToQuota([.init(status: 507, body: Data(#"{"error":"storage_pressure"}"#.utf8))])
        do { try await engine.withdrawQuotaAmounts(); XCTFail("Expected storage pressure") }
        catch SyncRelayError.storagePressure {}
        await engine.stop()
        let restarted = fixture.engine()
        try await restarted.withdrawQuotaAmounts(force: false)
        let rows = try await restarted.publishedRecords(collection: "quota")
        XCTAssertFalse(rows.contains { $0["kind"] == .string("quota_snapshot") })
        await restarted.stop()
    }

    func testQuotaWithdrawalStoragePressureRetriesWithoutShares() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        try await DeviceSyncQuotaService(engine: engine).publish(local: [fixture.localQuota(withShares: true)],
            enabled: true, now: Date(timeIntervalSince1970: Double(fixture.time.wall)))
        let original = try await quotaPublished(engine)
        XCTAssertNotNil(original["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
        try fixture.setConsent(.declined)
        await fixture.relay.respondToQuota([.init(status: 507, body: Data(#"{"error":"storage_pressure"}"#.utf8))])
        do { try await engine.withdrawQuotaAmounts(); XCTFail("Expected storage pressure") }
        catch SyncRelayError.storagePressure {}
        try await engine.withdrawQuotaAmounts(force: false)
        let compact = try await quotaPublished(engine)
        XCTAssertNil(quotaMoney(compact))
        XCTAssertNil(compact["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
        await engine.stop()
    }

    func testQuotaPausedWithdrawalRetriesOnRestartAndDeletesWhenQuotaTurnsOff() async throws {
        let (fixture, engine) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        try await fixture.publish(engine)
        await engine.stop()
        let resumed = fixture.engine(privacyPaused: { true })
        do {
            try await resumed.sendHeartbeat(heartbeat(at: fixture.time.wall, sleep: false))
            XCTFail("Privacy pause must block an in-flight normal heartbeat")
        } catch is CancellationError {}
        await resumed.stop()
        try fixture.setConsent(.agreed, quotaEnabled: false)
        await fixture.relay.respondToQuota([.init(status: 503, body: Data())])
        let task = Task { try await resumed.retryPausedQuotaWithdrawal(force: false) }
        try await eventually { !fixture.time.waits.isEmpty }
        fixture.time.advance(.seconds(1))
        try await task.value
        let context = await resumed.context
        XCTAssertNil(context)
        let commits = await fixture.relay.commits
        XCTAssertEqual(commits.map(\.collection), ["quota", "quota", "quota"])
        let rows = try await resumed.publishedRecords(collection: "quota")
        XCTAssertFalse(rows.contains { $0["kind"] == .string("quota_snapshot") })
        await resumed.stop()
    }

    func testQuotaPausedPercentageDeletionRetriesAfterLockedVault() async throws {
        let (fixture, writer) = try await quotaFixture()
        try await fixture.publish(writer)
        let before = try await quotaPublished(writer)
        XCTAssertNil(quotaMoney(before))
        await writer.stop()
        try fixture.setConsent(nil, quotaEnabled: false)
        fixture.vault.setLocked(true)
        let paused = fixture.engine(privacyPaused: { true })
        let task = Task { try await paused.retryPausedQuotaWithdrawal(force: true) }
        defer { task.cancel() }
        try await eventually { !fixture.time.waits.isEmpty }
        fixture.vault.setLocked(false)
        fixture.time.advance(.seconds(1))
        try await task.value
        let records = try await paused.publishedRecords(collection: "quota")
        XCTAssertFalse(records.contains { $0["kind"] == .string("quota_snapshot") })
        await paused.stop()
    }

    func testQuotaExplicitWithdrawalIntentSurvivesLockedVaultAndRestart() async throws {
        for delete in [true, false] {
            let (fixture, writer) = try await quotaFixture()
            // A percentage-only record has no armed marker to recover from.
            try await fixture.publish(writer)
            await writer.stop()
            try fixture.setConsent(.declined, quotaEnabled: !delete)
            fixture.vault.setLocked(true)
            let paused = fixture.engine(privacyPaused: { true })
            do {
                try await paused.withdrawQuotaAmounts(force: true)
                XCTFail("Expected the fixture vault to be locked")
            } catch {
                XCTAssertEqual((error as? SyncProtocolError)?.code, "keys_unavailable")
            }

            fixture.vault.setLocked(false)
            // A later settings write cannot discharge an earlier explicit
            // request. Only the corresponding Relay acknowledgement can.
            try fixture.setConsent(.agreed)
            let restarted = fixture.engine(privacyPaused: { true })
            try await restarted.withdrawQuotaAmounts(force: false)
            let records = try await restarted.publishedRecords(collection: "quota")
            let snapshot = records.first { $0["kind"] == .string("quota_snapshot") }
            XCTAssertEqual(snapshot == nil, delete)
            if let snapshot { XCTAssertNil(quotaMoney(snapshot)) }
            let commits = await fixture.relay.commits
            XCTAssertEqual(commits.map(\.collection), ["quota", "quota"])
            let intent = try await restarted.store.metadata("quota_amounts_intent")
            XCTAssertNil(intent)
            await restarted.stop()
        }
    }

    func testQuotaCleanAcknowledgmentDoesNotDischargePendingDeletion() async throws {
        let (fixture, writer) = try await quotaFixture()
        try fixture.setConsent(.agreed)
        try await fixture.publish(writer)
        try fixture.setConsent(.declined)
        await fixture.relay.loseNextQuotaReceipt()
        do {
            try await writer.withdrawQuotaAmounts()
            XCTFail("Expected the amount-free receipt to be lost")
        } catch SyncRelayError.unavailable {}

        try fixture.setConsent(.declined, quotaEnabled: false)
        await fixture.relay.respondToQuota([.init(status: 503, body: Data())])
        do {
            try await writer.withdrawQuotaAmounts()
            XCTFail("Expected the deletion to fail after settling the older receipt")
        } catch SyncRelayError.unavailable {}
        let debt = try await writer.store.metadata("quota_amounts_intent")
        XCTAssertEqual(debt, .string("deleting"))
        await writer.stop()

        try fixture.setConsent(.agreed)
        let restarted = fixture.engine(privacyPaused: { true })
        try await restarted.withdrawQuotaAmounts(force: false)
        let records = try await restarted.publishedRecords(collection: "quota")
        XCTAssertFalse(records.contains { $0["kind"] == .string("quota_snapshot") })
        let intent = try await restarted.store.metadata("quota_amounts_intent")
        XCTAssertNil(intent)
        await restarted.stop()
    }

    func testQuotaPrivacyPauseDoesNotPublishLegacyLabelMigration() async throws {
        let (fixture, engine) = try await quotaFixture()
        let now = fixture.time.wall
        let projected = try XCTUnwrap(SyncQuota.entry(fixture.localQuota(), scalar: Data(count: 32),
                                                      device: "fixture", now: now, publicationLabels: false))
        let payload = SyncQuota.Record(publishedAt: now, entries: [projected]).wire
        let work = DeviceSyncEngine.plaintext([.init(identifier: "quota", payload: payload)], reset: false, complete: true)
        let legacy = try await engine.makeCommit("quota", work: work)
        try fixture.setConsent(.agreed)
        try await engine.store.save(legacy)
        try await engine.send(legacy)
        await engine.stop()
        try fixture.setConsent(nil)
        try await engine.withdrawQuotaAmounts(force: false)
        let commits = await fixture.relay.commits
        XCTAssertEqual(commits.count, 1)
        let context = await engine.context
        XCTAssertNil(context)
    }

    @MainActor
    func testQuotaLaterDeclineWinsWhileAgreeWaitsFromUnaskedOrDeclined() async {
        for initial in [QuotaAmountsConsent.unasked, .declined] {
            let choice = QuotaConsentChoice()
            var persisted = initial
            let (stream, finish) = AsyncStream<Void>.makeStream()
            let pending = Task { for await _ in stream {} }
            let request = choice.begin()
            let agree = Task { await choice.agree(request, after: pending) { persisted = .agreed } }
            _ = choice.begin()
            persisted = .declined
            finish.finish()
            await agree.value
            XCTAssertEqual(persisted, .declined)
        }
    }

}
