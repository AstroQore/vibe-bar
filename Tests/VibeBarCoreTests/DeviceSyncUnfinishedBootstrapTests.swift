import Foundation
import XCTest
@testable import VibeBarCore

/// A clock the test moves by hand, so the relay back-off passes in an instant.
private final class UnfinishedBootstrapClock: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed: Duration = .seconds(1)

    func advance(_ by: Duration) { lock.withLock { elapsed += by } }

    var timing: SyncPollTiming {
        SyncPollTiming(now: { [self] in lock.withLock { elapsed } },
                       wallSeconds: { Int64(Date().timeIntervalSince1970) },
                       sleep: { _ in try await Task.sleep(for: .milliseconds(20)) },
                       jitter: { 1 }, slow: { false })
    }
}

/// Forwards to the local relay; while `failsFeed` is set, the feed answers
/// 503 as an unreachable relay would, after any roster write went through.
private actor FeedOutageTransport {
    private(set) var failsFeed = false
    private let session = URLSession(configuration: .ephemeral)

    func setFailsFeed(_ value: Bool) { failsFeed = value }

    func send(_ request: URLRequest) async throws -> SyncRelayClient.Response {
        if failsFeed, request.url?.lastPathComponent == "changes" { return .init(status: 503, body: Data()) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SyncRelayError.invalidResponse }
        return .init(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }
}

/// The first Mac stored its relay credential and signed roster version 1,
/// then the relay could not be reached before the roster went out.
final class DeviceSyncUnfinishedBootstrapTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// A relaunch — a new engine over the same store and vault — finishes the
    /// group by itself once the relay is back: no `prepareBootstrap`, no
    /// second `bootstrap`, no new keys, the recovery key the roster was
    /// signed with.
    func testStoredBootstrapFinishesAfterRelaunchWithoutNewKeysOrRequest() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let clock = UnfinishedBootstrapClock()
        let vault = DeviceSyncTestVault()
        func engine(_ name: String, _ vault: DeviceSyncTestVault) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                             vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1,
                             timing: clock.timing)
        }
        let first = engine("first", vault)
        let before = try await first.unfinishedBootstrap()
        XCTAssertNil(before, "nothing is stored before the first creation")
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        let origin = try relay.origin

        // An ordinary network failure after the credential and the roster
        // were stored.
        relay.kill()
        do {
            try await first.bootstrap(draft, credential: credential, origin: origin, recoverySaved: true)
            XCTFail("the roster went out with the relay down")
        } catch { XCTAssertNotNil(error as? SyncRelayError, "\(error)") }
        let stored = try await first.unfinishedBootstrap()
        XCTAssertEqual(stored?.workspace, credential.workspace)
        XCTAssertEqual(stored?.origin, origin)
        XCTAssertEqual(DeviceSyncFirstMacStart(unfinished: stored),
                       .finish(.init(group: credential.workspace, relay: origin.url.absoluteString)))
        let pendingRoster = try await first.store.metadata("control")
        XCTAssertNotNil(pendingRoster, "the signed roster waits to be published")
        // New keys are refused while it is kept: this is what the first-Mac
        // sheet must not ask for.
        do {
            _ = try await first.prepareBootstrap()
            XCTFail("new keys were made over a stored creation")
        } catch { XCTAssertEqual((error as? SyncProtocolError)?.code, "already_configured") }
        let keys = vault.accounts
        await first.stop()

        // Relaunch while the relay is still down: the loop owns the retry.
        let relaunched = engine("first", vault)
        let resumed = try await relaunched.unfinishedBootstrap()
        XCTAssertEqual(resumed?.workspace, credential.workspace)
        let launched = try await relaunched.start()
        XCTAssertEqual(launched, .relayUnreachable, "a relaunch with the relay down keeps trying, not an error")
        let launchedSnapshot = await relaunched.snapshot
        var presentation = DeviceSyncPresentation(status: launchedSnapshot)
        presentation.finishing = DeviceSyncFinishingGroup(try XCTUnwrap(resumed))
        XCTAssertEqual(DeviceSyncStage(presentation, privacyMode: false), .member,
                       "Settings shows the group being finished, with Leave, not the set-up card")

        // The relay comes back on the same address; nothing but the running
        // loop is asked to do anything.
        try relay.start()
        clock.advance(.seconds(301))
        try await waitUntil { await relaunched.membership() != nil }
        try await waitUntil { await relaunched.snapshot.details.contains(where: \.isLocal) }
        let finished = try await relaunched.unfinishedBootstrap()
        XCTAssertNil(finished)
        let published = try await relaunched.store.metadata("control")
        XCTAssertNil(published, "the stored roster was published")
        XCTAssertEqual(vault.accounts, keys, "no new keys were made")

        // An ordinary group from here, signed with the keys stored before the
        // failure: a second device pairs with a code.
        let second = engine("second", DeviceSyncTestVault())
        let code = try await relaunched.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await relaunched.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        let joined = await second.membership()
        XCTAssertNotNil(joined)
        await relaunched.stop()
        await second.stop()
    }

    /// Leaving is the way out of a stored creation, and it works from this
    /// state: the keys go, and new ones can be made afterwards.
    func testLeavingAbandonsAStoredBootstrap() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let vault = DeviceSyncTestVault()
        let first = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("first").path),
                                     vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1,
                                     timing: UnfinishedBootstrapClock().timing)
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        let origin = try relay.origin
        relay.kill()
        do {
            try await first.bootstrap(draft, credential: credential, origin: origin, recoverySaved: true)
            XCTFail("the roster went out with the relay down")
        } catch { XCTAssertNotNil(error as? SyncRelayError, "\(error)") }
        let stored = try await first.unfinishedBootstrap()
        XCTAssertNotNil(stored)

        let outcome = try await first.leave()
        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(vault.accounts.isEmpty, "the stored keys and credential went with it")
        let after = try await first.unfinishedBootstrap()
        XCTAssertNil(after)
        let fresh = try await first.prepareBootstrap()
        XCTAssertNotEqual(fresh.signingPublicKey, draft.signingPublicKey)
        await first.stop()
    }

    /// Roster version 1 went out and only the catch-up after it failed: the
    /// group exists and nothing is left to publish, so this is not a stored
    /// creation (`unfinishedBootstrap` is nil) — yet the sheet must not treat
    /// it as a failure only its own Retry can clear. `publishedGroup` names
    /// the group, the first-Mac decision finishes it, and the running loop
    /// syncs once the relay answers again.
    func testRosterPublishedBeforeACatchUpFailureIsFinishedNotFailed() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let clock = UnfinishedBootstrapClock()
        let outage = FeedOutageTransport()
        let first = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("first").path),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true,
                                     attempts: 1, transport: { try await outage.send($0) }, timing: clock.timing)
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        let origin = try relay.origin
        let creating = DeviceSyncFinishingGroup(group: credential.workspace, relay: origin.url.absoluteString)
        let before = try await first.publishedGroup()
        XCTAssertNil(before, "nothing is published before the roster goes out")

        await outage.setFailsFeed(true)
        do {
            _ = try await first.bootstrapAndStart(draft, credential: credential, origin: origin, recoverySaved: true)
            XCTFail("the catch-up went through with the feed down")
        } catch { XCTAssertEqual(error as? SyncRelayError, .unavailable, "\(error)") }
        let unfinished = try await first.unfinishedBootstrap()
        XCTAssertNil(unfinished, "the roster went out: nothing is stored to publish")
        let published = try await first.publishedGroup()
        XCTAssertEqual(published, credential.workspace)
        // The decision before this change saw nothing to finish.
        XCTAssertEqual(DeviceSyncFirstMacStart(unfinished: unfinished), .prepare)
        XCTAssertEqual(DeviceSyncFirstMacStart(unfinished: unfinished, published: published, creating: creating),
                       .finish(creating))
        // Another group this Mac belongs to is not the one being created.
        let other = DeviceSyncFinishingGroup(group: "00000000-0000-4000-8000-0000000000d4", relay: creating.relay)
        XCTAssertEqual(DeviceSyncFirstMacStart(unfinished: nil, published: published, creating: other), .prepare)

        // What `beginFinishing` starts: the loop, with the feed still down.
        let launched = try await first.start()
        XCTAssertEqual(launched, .relayUnreachable, "the loop owns the retry")
        await outage.setFailsFeed(false)
        clock.advance(.seconds(301))
        try await waitUntil { await first.membership() != nil }
        try await waitUntil {
            let state = await first.snapshot
            return state.local != .relayUnreachable && state.details.contains(where: \.isLocal)
        }
        let resumed = await first.snapshot.local
        XCTAssertFalse([.relayUnreachable, .rejected, .conflict, .keysUnavailable].contains(resumed), "\(resumed)")
        await first.stop()
    }

    /// A hosted-relay request id whose removal failed after the roster went
    /// out is removed before leaving that group: `publishedGroup` names it,
    /// and `forgetCreation(of:)` removes only a record for that group. A
    /// group left before its roster went out keeps the id, so it is
    /// re-issued under the same one.
    func testRequestIDOfAPublishedGroupIsForgottenBeforeLeavingIt() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("first").path),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true,
                                     attempts: 1, timing: UnfinishedBootstrapClock().timing)
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        let origin = try relay.origin

        let store = ControlPlaneMemoryStore()
        let controlPlane = try ControlPlaneOrigin("https://control.example.com")
        let session = ControlPlaneSession(token: "platform-token-0000000000000001", handle: "octocat", expiresAt: nil, userID: "1")
        try store.write(session, for: controlPlane)
        let account = ControlPlaneAccount(client: ControlPlaneClient(origin: controlPlane), store: store)
        var creation = OfficialRelayCreation()
        creation.bind(to: .init(origin: controlPlane, session: session))
        creation.issued = ControlPlaneFirstDevice(credential: credential, relay: origin)
        XCTAssertTrue(try account.recordPendingCreation(creation.pending, token: session.token))
        let kept = try XCTUnwrap(creation.pending)

        // Not published yet: leaving here keeps the id.
        let unpublished = try await first.publishedGroup()
        XCTAssertNil(unpublished)

        _ = try await first.bootstrapAndStart(draft, credential: credential, origin: origin, recoverySaved: true)
        // The sheet's removal after publishing is refused by the vault.
        store.refusesWrite = true
        XCTAssertThrowsError(try account.recordPendingCreation(nil, token: session.token))
        store.refusesWrite = false
        XCTAssertEqual(try account.session()?.pendingCreation, kept, "the completed id survived")

        let published = try await first.publishedGroup()
        XCTAssertEqual(published, credential.workspace)
        // Another group's record is left alone.
        try account.forgetCreation(of: "00000000-0000-4000-8000-0000000000d4")
        XCTAssertEqual(try account.session()?.pendingCreation, kept)
        // Before leaving: removed, the sign-in stays.
        try account.forgetCreation(of: try XCTUnwrap(published))
        XCTAssertNil(try account.session()?.pendingCreation)
        XCTAssertEqual(try account.session()?.token, session.token)
        _ = try await first.leave()
        let left = try await first.publishedGroup()
        XCTAssertNil(left)
        var next = OfficialRelayCreation()
        next.bind(to: .init(origin: controlPlane, session: session), restoring: try account.session()?.pendingCreation)
        XCTAssertNotEqual(next.attempt.requestID, kept.requestID, "the next creation starts a new id")
        await first.stop()
    }

    private func waitUntil(timeout: Duration = .seconds(20), _ condition: () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("condition not met in time")
    }
}

/// The decisions the device sync model takes for a stored creation.
final class DeviceSyncFinishingDecisionTests: XCTestCase {
    private let group = "00000000-0000-4000-8000-0000000000a1"

    /// A group the creation came back paused for reads as paused only until
    /// the engine reports a state of its own; resumed, then unreachable, it
    /// reads as being finished, with that issue on show.
    func testReportedPauseYieldsToTheEnginesLaterState() {
        let finishing = DeviceSyncFinishingGroup(group: group, relay: "https://relay.example.com")
        let unreachable = SyncDeviceSnapshot(local: .relayUnreachable)
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: unreachable, finishing: finishing, reportedPaused: true), .finishing)
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: .init(local: .suspended), finishing: finishing, reportedPaused: true),
                       .paused)
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: .init(local: .notConfigured), finishing: finishing,
                                                reportedPaused: true), .paused)
    }

    func testFirstMacStartsFromKeysOnlyWhenNothingIsStored() throws {
        XCTAssertEqual(DeviceSyncFirstMacStart(unfinished: nil), .prepare)
        let relay = "https://relay.example.com"
        let finishing = DeviceSyncFinishingGroup(group: group, relay: relay)
        XCTAssertEqual(finishing.group, group)
        XCTAssertEqual(finishing.relay, relay)
    }

    func testAStoredCreationIsTheGroupNotTheSetUpCard() {
        var presentation = DeviceSyncPresentation()
        XCTAssertEqual(DeviceSyncStage(presentation, privacyMode: false), .notSetUp)
        presentation.finishing = DeviceSyncFinishingGroup(group: group, relay: "https://relay.example.com")
        XCTAssertEqual(DeviceSyncStage(presentation, privacyMode: false), .member)
        XCTAssertTrue(presentation.isMember)
        XCTAssertEqual(DeviceSyncStage(presentation, privacyMode: true), .paused)
        // An unknown state while finishing is not a recovery left behind.
        presentation.status = .init(local: .unknown)
        XCTAssertEqual(DeviceSyncStage(presentation, privacyMode: false), .member)
    }

    func testPendingCreationNamesTheIssuedGroupAndOlderRecordsStillDecode() throws {
        let origin = ControlPlaneOrigin.default
        let session = ControlPlaneSession(token: "synthetic-token", handle: "octocat", expiresAt: nil, userID: "42")
        var creation = OfficialRelayCreation()
        creation.bind(to: .init(origin: origin, session: session))
        let before = try XCTUnwrap(creation.pending)
        XCTAssertNil(before.workspace)
        XCTAssertFalse(before.created(group: group))

        creation.issued = ControlPlaneFirstDevice(
            credential: SyncFirstDeviceCredential(workspace: group, device: "00000000-0000-4000-8000-0000000000b2",
                                                  token: Data(repeating: 7, count: 32)),
            relay: try SyncRelayOrigin("https://relay.example.com"))
        let after = try XCTUnwrap(creation.pending)
        XCTAssertEqual(after.workspace, group)
        XCTAssertTrue(after.created(group: group))
        XCTAssertFalse(after.created(group: "00000000-0000-4000-8000-0000000000c3"))
        XCTAssertEqual(after.requestID, before.requestID, "the same id, now with its group")
        XCTAssertEqual(after.updated(from: creation.attempt).workspace, group, "a moved deadline keeps the group")

        let encoded = try JSONEncoder().encode(after)
        XCTAssertEqual(try JSONDecoder().decode(OfficialRelayPendingCreation.self, from: encoded), after)
        // A record written before the group was kept decodes without one.
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy["workspace"] = nil
        let older = try JSONDecoder().decode(OfficialRelayPendingCreation.self,
                                             from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(older.workspace)
        XCTAssertFalse(older.created(group: group))
    }
}
