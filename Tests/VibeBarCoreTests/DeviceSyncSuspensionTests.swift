import Foundation
import XCTest
@testable import VibeBarCore

/// A clock the test moves by hand, so the suspension backoff (15 s at least,
/// five minutes at most) passes in an instant.
private final class ManualSyncClock: @unchecked Sendable {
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

final class DeviceSyncSuspensionTests: XCTestCase {
    func testSuspendedErrorIsItsOwnAnswerAndOtherForbiddenStaysForbidden() async throws {
        func answer(_ body: String) async -> SyncRelayError? {
            let client = SyncRelayClient(origin: try! SyncRelayOrigin("https://relay.example.com"), attempts: 1) { _ in
                .init(status: 403, body: Data(body.utf8))
            }
            do { _ = try await client.commits("00000000-0000-4000-8000-000000000001", token: Data(count: 32), bytes: Data()) }
            catch { return error as? SyncRelayError }
            return nil
        }
        let suspended = await answer(#"{"error":"workspace_suspended"}"#)
        let forbidden = await answer(#"{"error":"forbidden"}"#)
        let empty = await answer("")
        XCTAssertEqual(suspended, .workspaceSuspended)
        XCTAssertEqual(forbidden, .forbidden)
        XCTAssertEqual(empty, .forbidden)
        XCTAssertEqual(DeviceSyncFailure(SyncRelayError.workspaceSuspended), .suspended)
        XCTAssertEqual(DeviceSyncFailure(SyncRelayError.forbidden), .permissionDenied)
        XCTAssertEqual(DeviceSyncIssue(.suspended), .suspended)
        XCTAssertFalse(DeviceSyncIssue.suspended.needsAttention)
        XCTAssertEqual(DeviceSyncIssue.suspended.remedy, .none)
        XCTAssertEqual(DeviceSyncDevice.Status(.suspended, isLocal: true), .paused)
        XCTAssertEqual(DeviceSyncDevice.Status(.suspended, isLocal: false), .unheard)
    }

    func testSuspensionBacksOffToFiveMinutesAndHoldsTheSameAnswer() {
        var schedule = SyncRetrySchedule()
        var now = Duration.seconds(100)
        schedule.deferFailure(at: now, jitter: 1, error: .workspaceSuspended)
        XCTAssertEqual(schedule.restriction(at: now), .workspaceSuspended)
        XCTAssertEqual(schedule.wait(at: now), .seconds(15))
        for _ in 0..<12 {
            now += schedule.wait(at: now)
            schedule.deferFailure(at: now, jitter: 1, error: .workspaceSuspended)
        }
        XCTAssertEqual(schedule.wait(at: now), .seconds(300))
        now += .seconds(300)
        XCTAssertNil(schedule.restriction(at: now))
        schedule.recovered(at: now)
        XCTAssertEqual(schedule.wait(at: now), .zero)
    }

    func testSuspendedWorkspaceKeepsEverythingAndResumesThroughLoopbackRelay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let clock = ManualSyncClock()
        let firstVault = DeviceSyncTestVault()
        func engine(_ name: String, _ vault: DeviceSyncTestVault) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                             vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1,
                             timing: clock.timing)
        }
        let first = engine("first", firstVault)
        let second = engine("second", DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        try await first.submit(collection: "usage", changes: [.init(identifier: "-/codex/2026-12-08T03/0", payload: usage(5))])
        _ = try await second.start()
        let firstMembership = await first.membership()
        let firstID = try XCTUnwrap(firstMembership?.device)
        try await waitUntil { try await second.visibleRecords(owner: firstID, collection: "usage").count == 1 }

        try await relay.setSuspended(true)
        // A write that meets the suspension stays in the outbox.
        do {
            try await first.submit(collection: "usage", changes: [.init(identifier: "-/codex/2026-12-08T03/0", payload: usage(9))])
            XCTFail("the suspended relay accepted a commit")
        } catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        let firstState = await first.snapshot.local
        XCTAssertEqual(firstState, .suspended)
        let pending = try await first.store.pending("usage")
        XCTAssertEqual(pending.count, 1)
        do { try await first.pull(); XCTFail("pull went through") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        // The running loop of the other device reaches the same state and keeps running.
        try await waitUntil { await second.snapshot.local == .suspended }
        // Nothing was forgotten: membership, keys, verified data.
        let membership = await first.membership()
        XCTAssertNotNil(membership)
        XCTAssertFalse(firstVault.accounts.isEmpty)
        let retained = try await second.visibleRecords(owner: firstID, collection: "usage")
        XCTAssertEqual(retained.count, 1)
        let rejected = try await first.store.metadata("rejected_until")
        XCTAssertNil(rejected)
        // A relaunch while suspended: a new engine over the same store and
        // vault, with none of the first one's memory of the suspension.
        await first.stop()
        let relaunched = engine("first", firstVault)
        let restarted = try await relaunched.start(automaticPull: false)
        XCTAssertEqual(restarted, .suspended, "a launch while suspended keeps the state, not an error")
        let restored = await relaunched.membership()
        XCTAssertEqual(restored?.device, firstID, "membership comes back from the store")
        let held = try await relaunched.store.pending("usage")
        XCTAssertEqual(held.count, 1, "the held commit survived the relaunch")

        try await relay.setSuspended(false)
        clock.advance(.seconds(301))
        try await relaunched.pull()
        let resumed = await relaunched.snapshot.local
        XCTAssertNotEqual(resumed, .suspended)
        let drained = try await relaunched.store.pending("usage")
        XCTAssertTrue(drained.isEmpty, "the held commit went out after the resume")
        try await waitUntil {
            let records = try await second.visibleRecords(owner: firstID, collection: "usage")
            let tokens = records.first?["events"]?.items?.first?["in"]?.number
            return await second.snapshot.local != .suspended && tokens == 9
        }
        await relaunched.stop()
        await second.stop()
    }

    /// The first Mac meets the suspension after the credential was issued
    /// and before roster version 1 went out. Creating ends in the ordinary
    /// suspended state with everything kept, and the group finishes by
    /// itself once resumed — no second press.
    func testFirstMacSuspendedWhileCreatingFinishesByItselfAfterResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let clock = ManualSyncClock()
        let vault = DeviceSyncTestVault()
        func engine(_ name: String, _ vault: DeviceSyncTestVault) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                             vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1,
                             timing: clock.timing)
        }
        let first = engine("first", vault)
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        let origin = try relay.origin
        try await relay.setSuspended(true)

        let outcome = try await first.bootstrapAndStart(draft, credential: credential, origin: origin, recoverySaved: true)
        XCTAssertEqual(outcome, .suspended)
        let paused = await first.snapshot.local
        XCTAssertEqual(paused, .suspended)
        let snapshot = await first.snapshot
        XCTAssertEqual(DeviceSyncStage(DeviceSyncPresentation(status: snapshot), privacyMode: false), .member,
                       "Settings shows the group, paused, not the set-up card")
        let finishing = DeviceSyncFinishingGroup(group: credential.workspace, relay: origin.url.absoluteString)
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: snapshot, finishing: finishing, reportedPaused: true), .paused)
        let unfinished = await first.membership()
        XCTAssertNil(unfinished, "roster version 1 has not gone out yet")
        let pendingRoster = try await first.store.metadata("control")
        XCTAssertNotNil(pendingRoster, "the roster to publish is kept")
        XCTAssertFalse(vault.accounts.isEmpty, "the keys and the relay credential are kept")
        // Pressing again inside the back-off waits on it rather than asking
        // the relay at once or refusing as already configured.
        do {
            try await first.bootstrap(draft, credential: credential, origin: origin, recoverySaved: true)
            XCTFail("a second press went through while suspended")
        } catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }

        try await relay.setSuspended(false)
        clock.advance(.seconds(301))
        try await waitUntil { await first.membership() != nil }
        try await waitUntil { await first.snapshot.local != .suspended }
        let control = try await first.store.metadata("control")
        XCTAssertNil(control, "the roster was published")
        // Ready once a member of a group that is not paused.
        try await waitUntil {
            DeviceSyncCreatedOutcome(status: await first.snapshot, finishing: nil, reportedPaused: true) == .ready
        }
        // Paused again after roster version 1 is out: still paused in the
        // sheet, though this Mac is a member and nothing is being finished.
        try await relay.setSuspended(true)
        do { try await first.pull(); XCTFail("pull went through while suspended") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        let pausedMember = await first.snapshot
        XCTAssertTrue(pausedMember.details.contains(where: \.isLocal))
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: pausedMember, finishing: nil, reportedPaused: false), .paused)
        try await relay.setSuspended(false)
        clock.advance(.seconds(301))
        try await first.pull()
        // Another press now is done, not `already_configured`.
        try await first.bootstrap(draft, credential: credential, origin: origin, recoverySaved: true)
        // An ordinary group from here: a second device pairs with a code.
        let second = engine("second", DeviceSyncTestVault())
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        let joined = await second.membership()
        XCTAssertNotNil(joined)
        await first.stop()
        await second.stop()
    }

    /// The first-Mac sheet's verdict: paused whenever the engine says
    /// suspended, roster published or not; ready only for a member of a
    /// group that is not paused; otherwise still finishing.
    func testCreatedOutcomeIsPausedWhileSuspendedAndReadyOnlyForAnUnpausedMember() {
        let group = DeviceSyncFinishingGroup(group: "00000000-0000-4000-8000-000000000001", relay: "https://relay.example.com")
        func row(_ state: SyncDeviceState) -> SyncDeviceInfo {
            SyncDeviceInfo(id: "00000000-0000-4000-8000-000000000002", name: "Example", platform: "macos",
                           version: "1.0", at: 1_900_000_000, isLocal: true, state: state)
        }
        let member = SyncDeviceSnapshot(local: .current, details: [row(.current)])
        let pausedMember = SyncDeviceSnapshot(local: .suspended, details: [row(.suspended)])
        let pausedUnpublished = SyncDeviceSnapshot(local: .suspended)
        let nothingYet = SyncDeviceSnapshot(local: .notConfigured)
        for reported in [false, true] {
            // Roster published, then paused: `settleFinishing` already cleared
            // `finishing`, and the sheet must not say ready.
            XCTAssertEqual(DeviceSyncCreatedOutcome(status: pausedMember, finishing: nil, reportedPaused: reported), .paused)
            XCTAssertEqual(DeviceSyncCreatedOutcome(status: pausedMember, finishing: group, reportedPaused: reported), .paused)
            XCTAssertEqual(DeviceSyncCreatedOutcome(status: pausedUnpublished, finishing: group, reportedPaused: reported), .paused)
            XCTAssertEqual(DeviceSyncCreatedOutcome(status: member, finishing: nil, reportedPaused: reported), .ready)
            // A member whose finishing has not been settled yet is not ready.
            XCTAssertNotEqual(DeviceSyncCreatedOutcome(status: member, finishing: group, reportedPaused: reported), .ready)
        }
        // The creation came back paused before the engine's state caught up.
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: nothingYet, finishing: group, reportedPaused: true), .paused)
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: nothingYet, finishing: group, reportedPaused: false), .finishing)
        XCTAssertEqual(DeviceSyncCreatedOutcome(status: nothingYet, finishing: nil, reportedPaused: false), .finishing)
    }

    /// A joining device and a recovering one meet the suspension. Pressing
    /// again inside the back-off makes no relay request — proved by lifting
    /// the suspension first, so a request would have gone through — and
    /// once the back-off has passed the same press finishes.
    func testUnfinishedJoinAndRecoveryWaitOutTheSuspensionBackOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let clock = ManualSyncClock()
        func engine(_ name: String) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                             vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true,
                             attempts: 1, timing: clock.timing)
        }
        let first = engine("first")
        let second = engine("second")
        let rescue = engine("rescue")
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)

        try await relay.setSuspended(true)
        do { try await second.completeJoin(); XCTFail("joined while suspended") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        do {
            _ = try await rescue.prepareRecovery(code: draft.recoveryCode, workspace: relay.workspace, origin: relay.origin)
            XCTFail("recovery went through while suspended")
        } catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }

        try await relay.setSuspended(false)
        clock.advance(.seconds(5))
        do { try await second.completeJoin(); XCTFail("Keep Waiting asked the relay inside the back-off") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        do { _ = try await second.join(code: code, name: "Other"); XCTFail("a resumed join asked the relay inside the back-off") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        do {
            _ = try await rescue.prepareRecovery(code: draft.recoveryCode, workspace: relay.workspace, origin: relay.origin)
            XCTFail("a recovery retry asked the relay inside the back-off")
        } catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        let waiting = await second.membership()
        XCTAssertNil(waiting)

        clock.advance(.seconds(301))
        try await second.completeJoin()
        let joined = await second.membership()
        XCTAssertNotNil(joined)
        let session = try await rescue.prepareRecovery(code: draft.recoveryCode, workspace: relay.workspace,
                                                       origin: relay.origin)
        XCTAssertFalse(session.activeDevices.isEmpty)
    }

    /// Confirming a recovery meets the suspension. Confirming again inside
    /// the back-off publishes nothing on either path — a takeover roster not
    /// yet built, and one stored by the attempt that met the suspension —
    /// proved by lifting the suspension first, so a request would have gone
    /// through. Once the back-off has passed the same confirm finishes.
    func testCompletingARecoveryWaitsOutTheSuspensionBackOffOnBothPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let clock = ManualSyncClock()
        func engine(_ name: String) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                             vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true,
                             attempts: 1, timing: clock.timing)
        }
        let first = engine("first")
        let rescue = engine("rescue")
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        let session = try await rescue.prepareRecovery(code: draft.recoveryCode, workspace: relay.workspace,
                                                       origin: relay.origin)

        // A suspension answered before any takeover roster was built.
        try await relay.setSuspended(true)
        do {
            _ = try await rescue.prepareRecovery(code: draft.recoveryCode, workspace: relay.workspace, origin: relay.origin)
            XCTFail("recovery went through while suspended")
        } catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        try await relay.setSuspended(false)
        clock.advance(.seconds(5))
        do { try await rescue.completeRecovery(session, keeping: []); XCTFail("confirm published inside the back-off") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        let unbuilt = try await rescue.store.metadata("control")
        XCTAssertNil(unbuilt, "no takeover roster was built or sent")

        // The confirm that meets the suspension keeps its takeover roster.
        clock.advance(.seconds(301))
        try await relay.setSuspended(true)
        do { try await rescue.completeRecovery(session, keeping: []); XCTFail("took over while suspended") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        let stored = try await rescue.store.metadata("control")
        XCTAssertNotNil(stored, "the takeover roster is kept for the next confirm")
        try await relay.setSuspended(false)
        clock.advance(.seconds(5))
        do { try await rescue.completeRecovery(session, keeping: []); XCTFail("a stored takeover went out inside the back-off") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        let waiting = await rescue.membership()
        XCTAssertNil(waiting, "the takeover was not published")
        let held = try await rescue.store.metadata("control")
        XCTAssertEqual(held, stored, "the same takeover roster is still waiting")

        clock.advance(.seconds(301))
        try await rescue.completeRecovery(session, keeping: [])
        let recovered = await rescue.membership()
        XCTAssertNotNil(recovered)
        await rescue.stop()
        await first.stop()
    }

    private func usage(_ amount: Int64) -> SyncJSON {
        .object(["schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/2026-12-08T03/0"),
                 "harness": .string("codex"), "hour": .string("2026-12-08T03:00:00Z"), "parser": .int(1), "via": .null,
                 "events": .array([.object(["id": .null, "t": .int(1_796_698_800), "m": .string("example"),
                     "s": .string("example-session"), "in": .int(amount), "out": .int(0),
                     "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])])])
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
