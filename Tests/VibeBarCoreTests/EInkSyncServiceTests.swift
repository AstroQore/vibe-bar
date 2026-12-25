import XCTest
@testable import VibeBarCore

/// Records every call the sync engine makes and answers from a script.
///
/// `@unchecked Sendable` over a lock rather than an actor: the service is
/// `@MainActor` and the assertions read the log from the test's own context,
/// so an actor would force every assertion through an `await` for no gain.
private final class FakeDotClient: DotDeviceClienting, @unchecked Sendable {
    struct Push: Sendable {
        let deviceID: String
        let taskKey: String?
        let refreshNow: Bool
        let border: Int
        let link: String?
        let payload: DotCanvasPayload
        let windowDataDigest: String
        let at: Date
        /// Monotonic stamp: the gate the engine uses is a `ContinuousClock`,
        /// and asserting a duration against the wall clock is what made this
        /// suite flake on CI.
        let elapsed: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var pushLog: [Push] = []
    private var statusCallCount = 0
    private var sleepLog: [(enabled: Bool, start: String, end: String)] = []

    var devices: [DotDevice] = []
    var tasks: [DotTask] = []
    var status = DotDeviceStatus(deviceID: "panel-1", current: "USB")
    /// Errors handed to `sendCanvas`, one per call, oldest first. An empty
    /// list means every push succeeds.
    var sendErrors: [DotDeviceError] = []
    var listError: DotDeviceError?
    var statusError: DotDeviceError?
    /// Held open so a test can change something while the write is on the wire.
    var sendDelay: Duration = .zero
    /// Holds every send on the wire until the test releases it, and lets the
    /// test wait until one is there — a race named in a test is staged with
    /// this, not with wall-clock sleeps on either side.
    var sendGate: EInkSendGate?

    var pushes: [Push] {
        lock.lock(); defer { lock.unlock() }
        return pushLog
    }

    var statusReads: Int {
        lock.lock(); defer { lock.unlock() }
        return statusCallCount
    }

    var sleepWrites: [(enabled: Bool, start: String, end: String)] {
        lock.lock(); defer { lock.unlock() }
        return sleepLog
    }

    @discardableResult
    func updateSleep(deviceID: String, enabled: Bool, start: String, end: String, apiKey: String) async throws -> String {
        lock.lock()
        sleepLog.append((enabled, start, end))
        lock.unlock()
        return "ok"
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        pushLog = []
        statusCallCount = 0
    }

    func listDevices(apiKey: String) async throws -> [DotDevice] {
        if let listError { throw listError }
        return devices
    }

    func status(deviceID: String, apiKey: String) async throws -> DotDeviceStatus {
        lock.lock()
        statusCallCount += 1
        let error = statusError
        lock.unlock()
        if let error { throw error }
        return status
    }

    func listTasks(deviceID: String, type: DotTaskType, apiKey: String) async throws -> [DotTask] {
        if let listError { throw listError }
        return tasks
    }

    @discardableResult
    func sendCanvas(deviceID: String, payload: DotCanvasPayload, apiKey: String) async throws -> String {
        // Measure request starts. A lock wait or a slow digest on the first
        // payload must not shorten the measured interval to the next call.
        let started = ContinuousClock.now
        lock.lock()
        let error = sendErrors.isEmpty ? nil : sendErrors.removeFirst()
        pushLog.append(
            Push(
                deviceID: deviceID,
                taskKey: payload.taskKey,
                refreshNow: payload.refreshNow,
                border: payload.border,
                link: payload.link,
                payload: payload,
                windowDataDigest: EInkSyncService.digest(of: payload),
                at: Date(),
                elapsed: started
            )
        )
        let delay = sendDelay
        let gate = sendGate
        lock.unlock()
        if let gate { await gate.hold() }
        if delay > .zero { try? await Task.sleep(for: delay) }
        if let error { throw error }
        return "ok"
    }

    func fetchRenderImage(url: URL) async throws -> Data { Data() }
}

/// A send the test holds open: `waitUntilHeld` returns once a send is on
/// the wire, and `release` lets every held send finish.
actor EInkSendGate {
    private var held = false
    private var released = false
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        held = true
        let waiters = heldWaiters
        heldWaiters = []
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilHeld() async {
        if held { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters = []
        for waiter in waiters { waiter.resume() }
    }
}

/// Hands out scripted Vault answers, repeating the last one.
private final class ProbeScript: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [EInkCredentialProbe]
    private var index = 0

    init(answers: [EInkCredentialProbe]) {
        self.answers = answers
    }

    func next() -> EInkCredentialProbe {
        lock.lock(); defer { lock.unlock() }
        let answer = answers[min(index, answers.count - 1)]
        index += 1
        return answer
    }
}

/// Counts how many times the assembler was actually invoked.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() {
        lock.lock(); defer { lock.unlock() }
        value += 1
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// Hands out a later timestamp on every assembly.
private final class MovingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var minutes = 0

    func advance() -> Date {
        lock.lock(); defer { lock.unlock() }
        minutes += 17
        return EInkFixtures.referenceDate.addingTimeInterval(Double(minutes) * 60)
    }
}

/// Records the field ids the service asked the assembler to cover.
private final class RequestedFields: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [EInkSnapshotRequest] = []

    func record(_ request: EInkSnapshotRequest) {
        lock.lock(); defer { lock.unlock() }
        values.append(request)
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }

    var last: EInkSnapshotRequest? {
        lock.lock(); defer { lock.unlock() }
        return values.last
    }
}

/// Polls `condition` until it becomes true or `timeout` elapses, sleeping
/// briefly between checks.
///
/// Deterministic replacement for fixed-iteration `Task.yield()` loops: a
/// bounded `for _ in 0..<N { await Task.yield() }` loop gives no guarantee
/// about how much real work — or wall time — happens per yield, so on a
/// slow CI runner it can exit before the awaited condition ever becomes
/// true, letting the test silently observe the wrong state. This waits on
/// a `ContinuousClock` deadline (the same monotonic clock `FakeDotClient`
/// uses) instead of an iteration count, and reports whether the condition
/// was actually met so callers can fail loudly rather than proceed blind.
@discardableResult
private func waitUntil(
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(2),
    _ condition: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return condition() }
        try? await Task.sleep(for: pollInterval)
    }
    return true
}

@MainActor
final class EInkSyncServiceTests: XCTestCase {
    private var temporaryHome: URL!

    override func setUpWithError() throws {
        temporaryHome = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vibebar-eink-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryHome)
    }

    func testAppCarouselAddsExactlyOneAlertAndStillVisitsBothPages() async {
        let client = FakeDotClient()
        var config = alertDevice()
        config.playbackMode = .appTimer
        config.taskKeys = ["k1"]
        let service = service(client: client, device: config, snapshot: alertingSnapshot(remaining: 4), requestSpacing: .zero)
        await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(service.state(for: "panel-1").slideIndex, 2)
        await service.advanceCarousel(deviceID: "panel-1")
        await service.advanceCarousel(deviceID: "panel-1")
        await service.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.count, 4)
        XCTAssertTrue(client.pushes[0].payload.taskAlias?.contains("Alert") == true)
        XCTAssertFalse(client.pushes[1].payload.taskAlias?.contains("Alert") == true)
        XCTAssertFalse(client.pushes[2].payload.taskAlias?.contains("Alert") == true)
        XCTAssertTrue(client.pushes[3].payload.taskAlias?.contains("Alert") == true)
        XCTAssertEqual(Set(client.pushes.prefix(3).map(\.windowDataDigest)).count, 3)
    }

    func testSinglePageAndShortDeviceLoopUseTemporaryCarousel() async {
        for mode in [EInkPlaybackMode.single, .deviceLoop] {
            let client = FakeDotClient()
            var config = alertDevice()
            config.playbackMode = mode
            config.taskKeys = ["k1"]
            // A distinct id per mode, not the shared "panel-1": `service(...)`
            // backs every call in this test method with the same on-disk
            // `EInkSyncStateStore(homeDirectory: temporaryHome.path)`, so two
            // iterations sharing one device id would have the second one load
            // the first iteration's persisted `alertingFieldID`/`slideIndex`.
            // That made the second iteration start already "mid-alert"
            // instead of transitioning into it, which skipped the branch that
            // seeks the carousel to the alert slide and made the final
            // assertion depend on whatever the first iteration happened to
            // leave behind — the actual source of this test's flakiness.
            let deviceID = "panel-1-\(mode)"
            config.deviceID = deviceID
            let service = service(client: client, device: config, snapshot: alertingSnapshot(remaining: 4), requestSpacing: .zero)
            service.start()
            // Wait for the loop's *whole* first pass to settle, not merely
            // for a push to land: `noteNextRefresh` only runs after the
            // triggering `refresh(deviceID:)` call has fully returned (push
            // written, carousel/alert state updated), while `sendCanvas` is
            // recorded partway through that same pass. Waiting on the push
            // alone let this test's own `refresh(deviceID:)` call below join
            // or race an already-in-flight pass whose state hadn't finished
            // settling yet.
            let scheduled = await waitUntil { service.state(for: deviceID).nextRefreshAt != nil }
            XCTAssertTrue(scheduled, "expected service.start() to complete its first pass for \(mode)")
            _ = await service.refresh(deviceID: deviceID)
            XCTAssertTrue(service.hasCarouselLoop(deviceID: deviceID))
            client.reset()
            await service.advanceCarousel(deviceID: deviceID)
            XCTAssertFalse(client.pushes.first?.payload.taskAlias?.contains("Alert") == true)
            service.stop()
        }
    }

    private func groupedSettings() -> EInkSyncSettings {
        var a = alertDevice(); a.alerts.enabled = false; a.taskKeys = ["k1"]
        var b = a; b.deviceID = "panel-2"
        let separate = EInkScreenFrame(id: "separate", regions: [
            .init(deviceIDs: [a.id], slide: a.slides[0]), .init(deviceIDs: [b.id], slide: a.slides[1])
        ])
        let spanning = EInkScreenFrame(id: "spanning", regions: [.init(deviceIDs: [a.id, b.id], slide: a.slides[0])])
        let group = EInkScreenGroup(id: "group", enabled: true,
            screens: [.init(deviceID: a.id), .init(deviceID: b.id, y: 152)], frames: [separate, spanning])
        return EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [a, b], groups: [group])
    }

    func testGroupUsesOneSnapshotAndOneIndexForEveryScreen() async {
        let client = FakeDotClient()
        let requested = RequestedFields()
        let settings = groupedSettings()
        let service = service(client: client, device: settings.devices[0], snapshot: { request in
            requested.record(request)
            return EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot())
        }, requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        let outcome = await service.refresh(deviceID: "panel-2")
        XCTAssertEqual(outcome.pushed, 2)
        XCTAssertEqual(requested.count, 1)
        XCTAssertEqual(Set(client.pushes.map(\.deviceID)), ["panel-1", "panel-2"])
        XCTAssertEqual(client.pushes[0].payload.data, client.pushes[1].payload.data)
        client.reset()
        await service.advanceCarousel(deviceID: "panel-2")
        XCTAssertEqual(service.state(for: "panel-1").slideIndex, 1)
        XCTAssertEqual(service.state(for: "panel-2").slideIndex, 1)
        XCTAssertEqual(client.pushes.count, 2)
    }

    func testPushNowReachesAGroupWhoseSwitchIsOff() async {
        let client = FakeDotClient()
        var settings = groupedSettings()
        settings.groups[0].enabled = false
        let service = service(client: client, device: settings.devices[0], requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        _ = await service.refresh(deviceID: "panel-1")
        XCTAssertTrue(client.pushes.isEmpty, "a group that is off does not play on its own")
        let outcome = await service.pushNow(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 2, "Push now works on a group that is off, as it does on a device that is off")
        XCTAssertEqual(Set(client.pushes.map(\.deviceID)), ["panel-1", "panel-2"])
    }

    func testGroupFailureRetriesTheSameFrameInsteadOfAdvancing() async {
        let client = FakeDotClient()
        let settings = groupedSettings()
        let service = service(client: client, device: settings.devices[0], requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        _ = await service.refresh(deviceID: "panel-1")
        client.reset()
        client.sendErrors = [.network("synthetic connection loss")]
        await service.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(service.state(for: "panel-1").slideIndex, 0)
        let failedFrame = client.pushes.first!.windowDataDigest
        client.reset()
        await service.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(service.state(for: "panel-1").slideIndex, 1)
        XCTAssertEqual(service.state(for: "panel-2").slideIndex, 1)
        XCTAssertEqual(client.pushes.first?.windowDataDigest, failedFrame)
    }

    func testGroupPreflightsAllPagesBeforeSendingAnyPanel() async {
        let client = FakeDotClient()
        var settings = groupedSettings()
        settings.groups[0].frames[0].regions[1].slide.kind = .custom(layoutID: "missing")
        let service = service(client: client, device: settings.devices[0], requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        let outcome = await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.failure, .render)
        XCTAssertTrue(client.pushes.isEmpty)
    }

    func testGroupConcurrentTriggersJoinTheWave() async {
        let client = FakeDotClient(); client.sendDelay = .milliseconds(30)
        let settings = groupedSettings()
        let service = service(client: client, device: settings.devices[0], requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        async let first = service.refresh(deviceID: "panel-1")
        async let second = service.refresh(deviceID: "panel-2")
        _ = await (first, second)
        XCTAssertEqual(client.pushes.count, 2)
    }

    func testGroupUsesSharedAlertSettingsAndAddsOneExtraFrame() async {
        let client = FakeDotClient()
        var settings = groupedSettings()
        settings.devices[0].alerts.enabled = true
        let service = service(client: client, device: settings.devices[0], snapshot: alertingSnapshot(remaining: 4), requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(service.state(for: "panel-1").slideIndex, 2)
        XCTAssertEqual(service.state(for: "panel-2").slideIndex, 2)
        let alertTitle = "ALERT · \(EInkFixtures.snapshot().generatedAtLabel)"
        XCTAssertTrue(client.pushes[0].payload.windowData.allStrings.contains(alertTitle))
        XCTAssertTrue(client.pushes[1].payload.windowData.allStrings.contains(alertTitle))
        client.reset()
        await service.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(service.state(for: "panel-1").slideIndex, 0)
        XCTAssertFalse(client.pushes.contains { $0.payload.windowData.allStrings.contains(alertTitle) })
        settings.devices[0].alerts.enabled = false
        service.apply(settings: settings, layouts: [:])
        await service.refresh(deviceID: "panel-1")
        XCTAssertNil(service.state(for: "panel-1").alertingFieldID)
    }

    func testGroupHasOneDeadlineAndNoStandaloneCarousels() async {
        let client = FakeDotClient()
        let settings = groupedSettings()
        let service = service(client: client, device: settings.devices[0], requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        service.start()
        let scheduled = await waitUntil { service.state(for: "panel-1").nextRefreshAt != nil }
        XCTAssertTrue(scheduled, "expected service.start() to schedule a refresh")
        XCTAssertNotNil(service.state(for: "panel-1").nextRefreshAt)
        XCTAssertEqual(service.state(for: "panel-1").nextRefreshAt, service.state(for: "panel-2").nextRefreshAt)
        XCTAssertFalse(service.hasCarouselLoop(deviceID: "panel-1"))
        XCTAssertFalse(service.hasCarouselLoop(deviceID: "panel-2"))
        service.stop()
        XCTAssertNil(service.state(for: "panel-1").nextRefreshAt)
        XCTAssertNil(service.state(for: "panel-2").nextRefreshAt)
    }

    func testGroupEnableSwitchOwnsPlaybackRegardlessOfOldMemberFlags() async {
        let client = FakeDotClient()
        var settings = groupedSettings()
        settings.devices[1].enabled = false
        let service = service(client: client, device: settings.devices[0], requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:])
        service.start()
        let scheduled = await waitUntil { service.state(for: "panel-1").nextRefreshAt != nil }
        XCTAssertTrue(scheduled, "expected service.start() to schedule a refresh")
        await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(Set(client.pushes.map(\.deviceID)), ["panel-1", "panel-2"])
        service.stop()
    }

    func testAlertFallbackMirrorsEveryLiveLoopSlotAndRestoresTheirPages() async {
        let client = FakeDotClient()
        var config = alertDevice()
        config.taskKeys = ["k1", "k2"]
        let service = service(client: client, device: config, snapshot: alertingSnapshot(remaining: 4), requestSpacing: .zero)
        await service.refresh(deviceID: "panel-1")
        for tick in 0..<4 {
            if tick > 0 { client.reset(); await service.advanceCarousel(deviceID: "panel-1") }
            XCTAssertEqual(client.pushes.count, 2)
            XCTAssertEqual(client.pushes.map(\.taskKey), ["k1", "k2"])
            XCTAssertEqual(client.pushes[0].windowDataDigest, client.pushes[1].windowDataDigest,
                           "firmware must see the same card whichever live task it rotates to")
            XCTAssertFalse(client.pushes.contains { $0.payload.taskAlias == EInkRenderer.unusedSlotTaskAlias })
            XCTAssertEqual(service.state(for: "panel-1").surplusTaskCount, 0)
            XCTAssertEqual(client.pushes[0].refreshNow, true)
            XCTAssertEqual(client.pushes[1].refreshNow, false)
        }
        config.alerts.enabled = false
        service.apply(settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]), layouts: [:])
        client.reset()
        await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.count, 2)
        XCTAssertNotEqual(client.pushes[0].windowDataDigest, client.pushes[1].windowDataDigest)
        XCTAssertTrue(client.pushes.allSatisfy { $0.border == 0 && !$0.refreshNow })
        XCTAssertNil(service.state(for: "panel-1").alertingFieldID)
    }

    func testOneSavedSlideCyclesThroughAllSelectedQuotaPages() async {
        let client = FakeDotClient()
        var snapshot = EInkFixtures.snapshot()
        let seed = snapshot.quota[0]
        snapshot.quota = (1...12).map { index in
            var row = seed; row.fieldID = "codex.demo-\(index)"
            row.windowTitle = "Quota \(index)"; row.remainingPercent = index * 5; row.forecast = nil
            return row
        }
        let finalSnapshot = snapshot
        let page = EInkSlide(id: "one-slide", kind: .preset(.quotaRings), quotaFieldIDs: snapshot.quota.map(\.fieldID))
        let config = device(slides: [page], taskKeys: ["task"], playback: .single(slideID: page.id))
        let service = service(client: client, device: config, snapshot: { _ in .init(snapshot: finalSnapshot) }, requestSpacing: .zero)
        await service.refresh(deviceID: config.id)
        await service.advanceCarousel(deviceID: config.id)
        await service.advanceCarousel(deviceID: config.id)
        XCTAssertEqual(client.pushes.count, 3)
        XCTAssertEqual(Set(client.pushes.map(\.windowDataDigest)).count, 3)
        XCTAssertEqual(service.state(for: config.id).slideIndex, 2)
        await service.advanceCarousel(deviceID: config.id)
        XCTAssertEqual(service.state(for: config.id).slideIndex, 0)
    }

    func testDisabledGroupDoesNotFallBackToIndividualDevicePlayback() async {
        let client = FakeDotClient()
        var settings = groupedSettings(); settings.groups[0].enabled = false
        let service = service(client: client, device: settings.devices[0], requestSpacing: .zero)
        service.apply(settings: settings, layouts: [:]); service.start()
        await service.refresh(deviceID: "panel-1")
        await service.refresh(deviceID: "panel-2")
        XCTAssertTrue(client.pushes.isEmpty)
        service.stop()
    }

    // MARK: - Helpers

    private func slide(_ id: String, preset: EInkPreset = .quotaLedger) -> EInkSlide {
        EInkSlide(id: id, title: id, kind: .preset(preset), quotaFieldIDs: [])
    }

    private func device(
        slides: [EInkSlide],
        taskKeys: [String],
        playback: EInkPlayback
    ) -> EInkDeviceConfig {
        var config = EInkDeviceConfig(
            deviceID: "panel-1",
            alias: "Test Panel",
            enabled: true,
            orientation: .degrees0,
            playback: playback,
            taskKeys: taskKeys,
            slides: slides
        )
        config.alerts.enabled = false
        return config
    }

    private func service(
        client: FakeDotClient,
        device: EInkDeviceConfig,
        snapshot: @escaping @Sendable (EInkSnapshotRequest) async throws -> EInkAssemblyOutcome
            = { _ in EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot()) },
        requestSpacing: Duration = .milliseconds(150),
        retryDelays: [Duration] = [],
        remoteDashboardURL: @escaping @Sendable () -> URL? = { nil }
    ) -> EInkSyncService {
        let service = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: snapshot,
            remoteDashboardURL: remoteDashboardURL,
            requestSpacing: requestSpacing,
            retryDelays: retryDelays,
            snapshotReuseWindow: .zero
        )
        service.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [device]),
            layouts: [:]
        )
        return service
    }

    // MARK: - Plan

    func testDeviceLoopMapsSlideIToTaskKeyIAndNeverAsksForAnImmediateRedraw() {
        let config = device(
            slides: [slide("a"), slide("b"), slide("c")],
            taskKeys: ["k1", "k2", "k3"],
            playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
        )
        let plan = EInkPushPlan.make(for: config, slideIndex: 0)
        XCTAssertEqual(plan.items.map(\.slideID), ["a", "b", "c"])
        XCTAssertEqual(plan.items.map(\.taskKey), ["k1", "k2", "k3"])
        XCTAssertEqual(plan.items.map(\.refreshNow), [false, false, false])
        XCTAssertNil(plan.failure)
    }

    func testDeviceLoopWithTooFewTasksPushesWhatItCanAndFlagsTheShortfall() {
        let config = device(
            slides: [slide("a"), slide("b"), slide("c")],
            taskKeys: ["k1"],
            playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
        )
        let plan = EInkPushPlan.make(for: config, slideIndex: 0)
        XCTAssertEqual(plan.items.map(\.slideID), ["a"])
        XCTAssertEqual(plan.failure, .noTaskKeys)
    }

    func testAppTimerPushesOneSlideAtTheCurrentIndexAndAsksForAnImmediateRedraw() {
        let config = device(
            slides: [slide("a"), slide("b"), slide("c")],
            taskKeys: ["k1", "k2"],
            playback: .carousel(driver: .appTimer, secondsPerSlide: 60)
        )
        // The second key is a slot this driver does not use; it is claimed
        // with a placeholder, which `testSingleAndAppTimerAlsoClaimTheLoops…`
        // covers. What matters here is which slide the one live task gets.
        func slides(_ plan: EInkPushPlan) -> [EInkPushPlan.Item] {
            plan.items.filter { !$0.isUnusedSlot }
        }
        XCTAssertEqual(slides(EInkPushPlan.make(for: config, slideIndex: 1)).map(\.slideID), ["b"])
        XCTAssertEqual(slides(EInkPushPlan.make(for: config, slideIndex: 4)).map(\.slideID), ["b"])
        let plan = EInkPushPlan.make(for: config, slideIndex: 2)
        XCTAssertEqual(slides(plan).map(\.taskKey), ["k1"])
        XCTAssertEqual(slides(plan).map(\.refreshNow), [true])
    }

    func testSingleUsesTheFirstTaskKeyAndTheNamedSlide() {
        let config = device(
            slides: [slide("a"), slide("b")],
            taskKeys: ["k1", "k2"],
            playback: .single(slideID: "b")
        )
        let live = EInkPushPlan.make(for: config, slideIndex: 0).items.filter { !$0.isUnusedSlot }
        XCTAssertEqual(live.map(\.slideID), ["b"])
        XCTAssertEqual(live.map(\.taskKey), ["k1"])
        XCTAssertEqual(live.map(\.refreshNow), [true])
    }

    func testADeviceWithNoSlidesReportsItRatherThanPushingNothingQuietly() {
        let config = device(slides: [], taskKeys: ["k1"], playback: .single(slideID: ""))
        XCTAssertEqual(EInkPushPlan.make(for: config, slideIndex: 0).failure, .noSlides)
    }

    // MARK: - Runs

    func testOverlappingTriggersJoinTheRunInFlightInsteadOfPushingTwice() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b")],
                taskKeys: ["k1", "k2"],
                playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
            )
        )
        async let first = sync.refresh(deviceID: "panel-1")
        async let second = sync.refresh(deviceID: "panel-1")
        async let third = sync.refresh(deviceID: "panel-1")
        _ = await (first, second, third)
        XCTAssertEqual(client.pushes.count, 2, "three triggers must produce one pass of two slides")
    }

    func testAnUnchangedPayloadIsNotPushedASecondTime() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        let first = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(first.pushed, 1)
        let second = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(second.pushed, 0)
        XCTAssertEqual(second.skipped, 1)
        XCTAssertEqual(client.pushes.count, 1)
    }

    func testPushNowIgnoresTheDigestCheckBecauseAButtonMustRedraw() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        let forced = await sync.pushNow(deviceID: "panel-1")
        XCTAssertEqual(forced.pushed, 1)
        XCTAssertEqual(client.pushes.count, 2)
        XCTAssertEqual(client.pushes[0].windowDataDigest, client.pushes[1].windowDataDigest)
    }

    func testEveryPassReadsStatusExactlyOnce() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b")],
                taskKeys: ["k1", "k2"],
                playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
            )
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.statusReads, 1)
    }

    func testConsecutivePushesAreSpacedForTheTenPerSecondLimit() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b"), slide("c")],
                taskKeys: ["k1", "k2", "k3"],
                playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
            )
        )
        _ = await sync.refresh(deviceID: "panel-1")
        let stamps = client.pushes.map(\.elapsed)
        XCTAssertEqual(stamps.count, 3)
        for (previous, next) in zip(stamps, stamps.dropFirst()) {
            XCTAssertGreaterThanOrEqual(
                previous.duration(to: next),
                .milliseconds(100),
                "pushes must be spaced by at least DotDeviceClient.minimumRequestInterval"
            )
        }
    }

    func testTwoPanelsRefreshingTogetherStillShareTheOneRequestBudget() async {
        let client = FakeDotClient()
        func panel(_ id: String) -> EInkDeviceConfig {
            EInkDeviceConfig(
                deviceID: id,
                enabled: true,
                playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300),
                taskKeys: ["k1", "k2"],
                slides: [slide("a"), slide("b")]
            )
        }
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { _ in EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot()) },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [panel("panel-1"), panel("panel-2")]
            ),
            layouts: [:]
        )
        async let first: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        async let second: Void = { _ = await sync.refresh(deviceID: "panel-2") }()
        _ = await (first, second)

        // The span, not each gap: the gate hands out slots 150 ms apart, but
        // when several passes wake at once the main actor decides which
        // resumes first, and an individual arrival can drift off its slot.
        // Four writes spread over at least two spacings is what proves they
        // queued behind one budget; without any gate the span is ~0.
        let stamps = client.pushes.map(\.elapsed).sorted()
        XCTAssertEqual(stamps.count, 4)
        XCTAssertGreaterThanOrEqual(
            stamps[0].duration(to: stamps[3]),
            .milliseconds(300),
            "the rate limit is per account, not per device"
        )
    }

    func testAdvancingTheCarouselMovesToTheNextSlideAndWrapsAround() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b")],
                taskKeys: ["k1"],
                playback: .carousel(driver: .appTimer, secondsPerSlide: 30)
            )
        )
        _ = await sync.refresh(deviceID: "panel-1")
        await sync.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").slideIndex, 1)
        await sync.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").slideIndex, 0)
        XCTAssertEqual(client.pushes.count, 3)
        XCTAssertTrue(client.pushes.allSatisfy { $0.refreshNow })
    }

    func testAChangedConfigurationGetsItsOwnPassRatherThanTheStaleOnesResult() async {
        let client = FakeDotClient()
        var config = device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        let sync = service(client: client, device: config)

        // A pass under the old settings, then a rotation, then a refresh: the
        // rotation must not ride out the whole interval on the old picture.
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.count, 1)

        config.orientation = .degrees90
        sync.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]),
            layouts: [:]
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.count, 2)
        XCTAssertNotEqual(
            client.pushes[0].windowDataDigest,
            client.pushes[1].windowDataDigest,
            "the second push must carry the rotated layout"
        )
    }

    /// Neither a cached assembly nor one still running may answer for the new
    /// set of sources.
    func testASourceSwitchReassemblesInsteadOfReusingTheOldSnapshot() async {
        let client = FakeDotClient()
        let calls = CallCounter()
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { _ in
                calls.bump()
                try? await Task.sleep(for: .milliseconds(80))
                return EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot())
            },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .seconds(600)
        )
        let config = device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        sync.apply(settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]), layouts: [:])

        _ = await sync.refresh(deviceID: "panel-1")
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(calls.count, 1, "nothing changed, so the assembly is reused")

        sync.displayedQuotasDidChange()
        let running = Task { await sync.refresh(deviceID: "panel-1") }
        let started = await waitUntil { calls.count == 2 }
        XCTAssertTrue(started, "a cached assembly must not survive the switch")

        sync.displayedQuotasDidChange()
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(calls.count, 3, "a running pass must not answer for the new sources")
        _ = await running.value
    }

    func testReplacingARejectedKeyStartsSyncingAgain() async {
        let client = FakeDotClient()
        client.sendErrors = [.unauthorized]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertTrue(sync.credentialInvalid)

        client.reset()
        // `apiKeyPresent` does not move when a key is replaced, so only the
        // explicit signal can clear the flag.
        sync.credentialDidChange()
        XCTAssertFalse(sync.credentialInvalid)
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 1)
        XCTAssertEqual(client.pushes.count, 1)
    }

    func testPushNowReachesADeviceWhoseSwitchIsStillOff() async {
        let client = FakeDotClient()
        var config = device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        config.enabled = false
        let sync = service(client: client, device: config)

        // The scheduled path stays off — that is what the switch means.
        let scheduled = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(scheduled.pushed, 0)
        XCTAssertEqual(client.pushes.count, 0)

        // The button does not: a freshly fetched panel starts disabled, and
        // "try it now" is how someone checks their setup.
        let forced = await sync.pushNow(deviceID: "panel-1")
        XCTAssertEqual(forced.pushed, 1)
        XCTAssertEqual(client.pushes.count, 1)
    }

    func testPacingHoldsWhenManyPassesWakeTogether() async {
        let client = FakeDotClient()
        func panel(_ id: String) -> EInkDeviceConfig {
            EInkDeviceConfig(
                deviceID: id,
                enabled: true,
                playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300),
                taskKeys: ["k1", "k2"],
                slides: [slide("a"), slide("b")]
            )
        }
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { _ in EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot()) },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [panel("panel-1"), panel("panel-2"), panel("panel-3")]
            ),
            layouts: [:]
        )
        await withTaskGroup(of: Void.self) { group in
            for id in ["panel-1", "panel-2", "panel-3"] {
                group.addTask { @MainActor in _ = await sync.refresh(deviceID: id) }
            }
        }
        // Six writes through one gate: the span has to cover five spacings.
        let stamps = client.pushes.map(\.elapsed).sorted()
        XCTAssertEqual(stamps.count, 6)
        XCTAssertGreaterThanOrEqual(stamps[0].duration(to: stamps[5]), .milliseconds(600))
    }

    func testOneWaveAssemblesOnceNoMatterHowManyPanels() async {
        let client = FakeDotClient()
        let calls = CallCounter()
        func panel(_ id: String) -> EInkDeviceConfig {
            EInkDeviceConfig(
                deviceID: id,
                enabled: true,
                playback: .single(slideID: "a"),
                taskKeys: ["k1"],
                slides: [slide("a", preset: .usageTiles)]
            )
        }
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { _ in
                calls.bump()
                // Long enough that every panel is waiting on it.
                try? await Task.sleep(for: .milliseconds(80))
                return EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot())
            },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [panel("panel-1"), panel("panel-2"), panel("panel-3")]
            ),
            layouts: [:]
        )
        await withTaskGroup(of: Void.self) { group in
            for id in ["panel-1", "panel-2", "panel-3"] {
                group.addTask { @MainActor in _ = await sync.refresh(deviceID: id) }
            }
        }
        XCTAssertEqual(calls.count, 1, "a usage assembly is several ledger queries; one wave means one of them")
        XCTAssertEqual(client.pushes.count, 3)
    }

    func testAScanThatLandsMidPassIsNotUndoneByIt() async {
        let client = FakeDotClient()
        client.sendDelay = .milliseconds(200)
        client.tasks = [
            DotTask(key: "k1", type: "CANVAS_API", alias: "one"),
            DotTask(key: "k2", type: "CANVAS_API", alias: "two")
        ]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        async let pushing: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        try? await Task.sleep(for: .milliseconds(60))
        _ = try? await sync.rescanTasks(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").canvasTaskCount, 2)
        _ = await pushing
        XCTAssertEqual(
            sync.state(for: "panel-1").canvasTaskCount,
            2,
            "the pass must not write back a snapshot older than the scan"
        )
    }

    // MARK: - Unused loop slots

    func testASurplusLoopTaskGetsAPlaceholderInsteadOfTheDeletedSlide() async {
        let client = FakeDotClient()
        let config = device(
            slides: [slide("a")],
            taskKeys: ["k1", "k2", "k3"],
            playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
        )
        let plan = EInkPushPlan.make(for: config, slideIndex: 0)
        XCTAssertEqual(plan.surplusTaskCount, 2)
        XCTAssertEqual(plan.items.map(\.taskKey), ["k1", "k2", "k3"])
        XCTAssertEqual(plan.items.map(\.isUnusedSlot), [false, true, true])

        let sync = service(client: client, device: config)
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 3, "the loop's spare slots must not keep a removed slide")
        XCTAssertEqual(sync.state(for: "panel-1").surplusTaskCount, 2)

        // The two placeholders are the same panel; the slide is not.
        let digests = client.pushes.map(\.windowDataDigest)
        XCTAssertEqual(digests[1], digests[2])
        XCTAssertNotEqual(digests[0], digests[1])
    }

    func testTheUnusedSlotPanelSaysWhatItIsInEveryOrientation() throws {
        for orientation in EInkOrientation.allCases {
            var config = EInkFixtures.device(orientation: orientation)
            config.orientation = orientation
            let payload = try EInkRenderer.renderUnusedSlot(device: config, taskKey: "k1")
            let json = try String(data: payload.jsonData(), encoding: .utf8) ?? ""
            XCTAssertTrue(json.contains("THIS SLOT IS UNUSED"), "\(orientation)")
            XCTAssertTrue(json.contains("VIBE BAR"), "\(orientation)")
        }
    }

    func testSingleAndAppTimerAlsoClaimTheLoopsOtherSlots() {
        let slides = [slide("a"), slide("b")]
        let keys = ["k1", "k2", "k3"]

        let single = EInkPushPlan.make(
            for: device(slides: slides, taskKeys: keys, playback: .single(slideID: "b")),
            slideIndex: 0
        )
        XCTAssertEqual(single.items.map(\.taskKey), ["k1", "k2", "k3"])
        XCTAssertEqual(single.items.map(\.isUnusedSlot), [false, true, true])
        XCTAssertEqual(single.surplusTaskCount, 2)

        let timer = EInkPushPlan.make(
            for: device(
                slides: slides,
                taskKeys: keys,
                playback: .carousel(driver: .appTimer, secondsPerSlide: 30)
            ),
            slideIndex: 1
        )
        XCTAssertEqual(timer.items.map(\.isUnusedSlot), [false, true, true])
        XCTAssertEqual(timer.surplusTaskCount, 2)
    }

    func testAStatusWithoutAnAllowedImageForgetsTheOldRender() async {
        let client = FakeDotClient()
        client.status = DotDeviceStatus(
            deviceID: "panel-1",
            current: "USB",
            currentImageURL: URL(string: "https://os-cdn.mindreset.tech/render/one.png")
        )
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(
            sync.state(for: "panel-1").renderImage?.absoluteString,
            "https://os-cdn.mindreset.tech/render/one.png"
        )

        // The panel stops reporting a render (a reset, or a host the policy
        // refuses). The old picture must not be served as the current one.
        client.status = DotDeviceStatus(deviceID: "panel-1", current: "USB", currentImageURL: nil)
        _ = await sync.refreshStatus(deviceID: "panel-1")
        XCTAssertNil(sync.state(for: "panel-1").renderImage)

        client.status = DotDeviceStatus(
            deviceID: "panel-1",
            current: "USB",
            currentImageURL: URL(string: "https://example.com/render/two.png")
        )
        _ = await sync.refreshStatus(deviceID: "panel-1")
        XCTAssertNil(sync.state(for: "panel-1").renderImage)
    }

    // MARK: - Usage is optional

    func testAQuotaOnlyDeviceNeverAsksForUsage() async {
        let client = FakeDotClient()
        let requested = RequestedFields()
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { request in
                requested.record(request)
                return EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot())
            },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [device(
                    slides: [slide("a", preset: .quotaLedger)],
                    taskKeys: ["k1"],
                    playback: .single(slideID: "a")
                )]
            ),
            layouts: [:]
        )
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 1)
        XCTAssertEqual(requested.last?.includesUsage, false)
    }

    func testAnUnreadableLedgerStillPushesTheQuotaSlides() async {
        let client = FakeDotClient()
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { request in
                XCTAssertTrue(request.includesUsage)
                var snapshot = EInkFixtures.snapshot()
                snapshot.usage = EInkUsageSet()
                snapshot.trend = []
                return EInkAssemblyOutcome(snapshot: snapshot, usageUnavailable: true)
            },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [device(
                    slides: [slide("quota", preset: .quotaLedger), slide("usage", preset: .usageTiles)],
                    taskKeys: ["k1", "k2"],
                    playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
                )]
            ),
            layouts: [:]
        )
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 1, "the quota slide goes out")
        XCTAssertEqual(client.pushes.map(\.taskKey), ["k1"], "the usage slide is skipped, not drawn as zeros")
        XCTAssertEqual(outcome.failure, .usageUnavailable)
        XCTAssertEqual(sync.state(for: "panel-1").lastFailure, .usageUnavailable)
    }

    func testALoopShortOfTasksAssemblesUsageForTheSlideItFallsBackTo() async {
        let client = FakeDotClient()
        let requested = RequestedFields()
        // One task, two slides: the loop zips only the quota slide, and the
        // pass falls back to a Mac-driven carousel that also shows the usage
        // slide. That slide must be drawn from a snapshot that has the ledger.
        let sync = service(
            client: client,
            device: device(
                slides: [slide("quota", preset: .quotaLedger), slide("usage", preset: .usageTiles)],
                taskKeys: ["k1"],
                playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
            ),
            snapshot: { request in
                requested.record(request)
                var snapshot = EInkFixtures.snapshot()
                if !request.includesUsage { snapshot.usage = EInkUsageSet(); snapshot.trend = [] }
                return EInkAssemblyOutcome(snapshot: snapshot)
            }
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(requested.last?.includesUsage, false, "the quota page needs no ledger")
        await sync.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").slideIndex, 1)
        XCTAssertEqual(requested.last?.includesUsage, true, "the usage page must not be drawn from a quota-only snapshot")
        XCTAssertEqual(client.pushes.count, 2)
    }

    func testTheAssemblerKeepsTheQuotaHalfWhenTheLedgerThrows() async {
        struct BrokenLedger: EInkUsageQuerying {
            struct Failure: Error {}
            func summary(_ filter: UsageQueryFilter) async throws -> UsageSummaryMetrics { throw Failure() }
            func harnessStats(_ filter: UsageQueryFilter) async throws -> [UsageHarnessStat] { throw Failure() }
            func trend(_ filter: UsageQueryFilter, bucket: UsageTrendBucket) async throws -> UsageTrendSeries {
                throw Failure()
            }
        }
        let assembler = EInkDataAssembler(
            quotaLookup: { tool in
                guard tool == .claude else { return nil }
                return AccountQuota(
                    accountId: "synthetic-account",
                    tool: .claude,
                    buckets: [QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "WK", usedPercent: 40)],
                    plan: "Test Plan"
                )
            },
            usage: BrokenLedger(),
            allTimeCostSnapshots: { [] },
            calendar: EInkFixtures.calendar()
        )
        let broken = await assembler.assemble(now: EInkFixtures.referenceDate, includeUsage: true)
        XCTAssertTrue(broken.usageUnavailable)
        XCTAssertEqual(broken.snapshot.quota.map(\.fieldID), ["claude.weekly"])

        // …and a quota-only pass never touches it at all.
        let quotaOnly = await assembler.assemble(now: EInkFixtures.referenceDate, includeUsage: false)
        XCTAssertFalse(quotaOnly.usageUnavailable)
        XCTAssertEqual(quotaOnly.snapshot.quota.count, 1)
    }

    func testAStatusFailureIsReportedEvenWhenEveryPushWasSkipped() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertNil(sync.state(for: "panel-1").lastFailure)

        // The account drops the device. Every push is skipped as unchanged, so
        // only the status read can notice.
        client.statusError = .deviceNotFound(deviceID: "panel-1")
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 0)
        XCTAssertEqual(outcome.skipped, 1)
        XCTAssertEqual(outcome.failure, .deviceMissing)
        XCTAssertEqual(sync.state(for: "panel-1").lastFailure, .deviceMissing)
    }

    func testARetryClaimsItsOwnSlotInTheAccountBudget() async {
        let client = FakeDotClient()
        client.sendErrors = [.rateLimited]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a")),
            retryDelays: [.milliseconds(1)]
        )
        _ = await sync.refresh(deviceID: "panel-1")
        let stamps = client.pushes.map(\.elapsed)
        XCTAssertEqual(stamps.count, 2)
        XCTAssertGreaterThanOrEqual(
            stamps[0].duration(to: stamps[1]),
            .milliseconds(100),
            "a retry must queue behind the same gate as a first attempt"
        )
    }

    func testAMissingLedgerRefusesRatherThanReportingZeroUsage() async {
        let assembler = EInkDataAssembler(
            quotaLookup: { _ in nil },
            usage: EInkEmptyUsageSource(),
            allTimeCostSnapshots: { [] },
            calendar: EInkFixtures.calendar()
        )
        let withUsage = await assembler.assemble(now: EInkFixtures.referenceDate, includeUsage: true)
        XCTAssertTrue(withUsage.usageUnavailable, "a panel must not print $0 for a ledger that never opened")

        let quotaOnly = await assembler.assemble(now: EInkFixtures.referenceDate, includeUsage: false)
        XCTAssertFalse(quotaOnly.usageUnavailable)
    }

    // MARK: - Keep set

    func testEveryPickedBucketIsKeptInTheRegistryEvenUnderAUsagePreset() {
        var quotaSlide = EInkSlide(id: "a", kind: .preset(.quotaLedger))
        quotaSlide.quotaFieldIDs = ["codex.five_hour"]
        // A slide switched to a usage layout still holds its buckets, and the
        // picker has to find them when the user switches back.
        var switched = EInkSlide(id: "b", kind: .preset(.usageTiles))
        switched.quotaFieldIDs = ["grok.weekly"]
        let settings = EInkSyncSettings(
            apiKeyPresent: true,
            syncEnabled: true,
            devices: [EInkDeviceConfig(deviceID: "panel-1", slides: [quotaSlide, switched])]
        )
        XCTAssertEqual(settings.referencedQuotaFieldIDs, ["codex.five_hour", "grok.weekly"])
        XCTAssertEqual(settings.selectedQuotaFieldIDs, ["codex.five_hour"])
    }

    // MARK: - Persistence is off the main actor

    func testStateReachesDiskThroughTheBackgroundWriter() async throws {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        await sync.flushPendingWrites()
        let reloaded = EInkSyncStateStore(homeDirectory: temporaryHome.path).load()
        XCTAssertEqual(reloaded["panel-1"].pushedDigests.count, 1)
        XCTAssertNotNil(reloaded["panel-1"].lastPushAt)
    }

    func testTheCarouselStillAdvancesWhenARefreshIsInFlight() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b"), slide("c")],
                taskKeys: ["k1"],
                playback: .carousel(driver: .appTimer, secondsPerSlide: 30)
            )
        )
        // Start a scheduled pass and let the timer fire into it.
        async let scheduled: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        async let advanced: Void = sync.advanceCarousel(deviceID: "panel-1")
        _ = await (scheduled, advanced)

        XCTAssertEqual(sync.state(for: "panel-1").slideIndex, 1, "the timer's move must survive the overlap")
        await sync.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").slideIndex, 2)
    }

    // MARK: - Cadence

    func testABatteryDeviceUsesTheSlowerCadence() async {
        let client = FakeDotClient()
        client.status = DotDeviceStatus(deviceID: "panel-1", current: "Battery", battery: "72%")
        var config = device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        config.dataRefreshMinutes = 15
        config.batteryRefreshMinutes = 60
        let sync = service(client: client, device: config)

        XCTAssertEqual(sync.refreshInterval(for: "panel-1"), 15 * 60)
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertTrue(sync.state(for: "panel-1").onBattery)
        XCTAssertEqual(sync.refreshInterval(for: "panel-1"), 60 * 60)
    }

    func testAPoweredDeviceIsNeverMistakenForABatteryOne() {
        XCTAssertFalse(EInkPowerReading.isBattery(current: "USB", battery: "100%"))
        XCTAssertFalse(EInkPowerReading.isBattery(current: "Adapter", battery: "Battery full"))
        XCTAssertTrue(EInkPowerReading.isBattery(current: "Battery", battery: "72%"))
        XCTAssertTrue(EInkPowerReading.isBattery(current: "电池", battery: "72%"))
    }

    func testCancellingAPushStopsItBeforeTheRemainingSlides() async {
        let client = FakeDotClient()
        client.sendDelay = .milliseconds(120)
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b"), slide("c")],
                taskKeys: ["k1", "k2", "k3"],
                playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
            )
        )
        async let running: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        try? await Task.sleep(for: .milliseconds(80))
        sync.cancelRun(deviceID: "panel-1")
        _ = await running
        XCTAssertLessThan(client.pushes.count, 3, "cancelling must stop the pass, not just the button")
    }

    func testACancelledPushDoesNotClaimTheSlidesItNeverSent() async {
        let client = FakeDotClient()
        client.sendDelay = .milliseconds(120)
        let config = device(
            slides: [slide("a"), slide("b"), slide("c")],
            taskKeys: ["k1", "k2", "k3"],
            playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
        )
        let sync = service(client: client, device: config)
        async let running: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        try? await Task.sleep(for: .milliseconds(80))
        sync.cancelRun(deviceID: "panel-1")
        _ = await running

        let sent = client.pushes.count
        XCTAssertLessThan(sent, 3)
        XCTAssertEqual(
            sync.state(for: "panel-1").pushedDigests.count,
            sent,
            "a digest for a payload that never left would make the next pass skip a panel it never drew"
        )

        // And the next pass really does finish the job.
        client.sendDelay = .zero
        let resumed = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(resumed.pushed + resumed.skipped, 3)
        XCTAssertEqual(sync.state(for: "panel-1").pushedDigests.count, 3)
    }

    func testACarouselTickLeavesTheNextRefreshDeadlineAlone() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b")],
                taskKeys: ["k1"],
                playback: .carousel(driver: .appTimer, secondsPerSlide: 30)
            )
        )
        // Only the loop writes the deadline, and only where it starts
        // sleeping, so this needs the real scheduler rather than one pass.
        sync.start()
        defer { sync.stop() }
        var scheduled: Date?
        for _ in 0..<200 {
            if let at = sync.state(for: "panel-1").nextRefreshAt {
                scheduled = at
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(scheduled, "the loop records it when it parks")

        let before = client.pushes.count
        await sync.advanceCarousel(deviceID: "panel-1")
        XCTAssertGreaterThan(client.pushes.count, before, "the tick still has to draw the next slide")
        XCTAssertEqual(
            sync.state(for: "panel-1").nextRefreshAt,
            scheduled,
            "the data-refresh loop kept its original sleep, so the pane must not promise a later time"
        )
    }

    func testTurningSyncOffRetiresTheDeadlineItWillNotKeep() async {
        let client = FakeDotClient()
        let config = device(
            slides: [slide("a")],
            taskKeys: ["k1"],
            playback: .single(slideID: "a")
        )
        let sync = service(client: client, device: config)
        sync.start()
        defer { sync.stop() }
        for _ in 0..<200 {
            if sync.state(for: "panel-1").nextRefreshAt != nil { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(sync.state(for: "panel-1").nextRefreshAt)

        sync.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: false, devices: [config]),
            layouts: [:]
        )
        XCTAssertNil(
            sync.state(for: "panel-1").nextRefreshAt,
            "no loop is coming, so the pane must not name a time"
        )
    }

    func testTheCarouselDoesNotRedrawADeviceTurnedOffWhileItWaited() async {
        let client = FakeDotClient()
        var config = device(
            slides: [slide("a"), slide("b")],
            taskKeys: ["k1"],
            playback: .carousel(driver: .appTimer, secondsPerSlide: 30)
        )
        let sync = service(client: client, device: config)
        _ = await sync.refresh(deviceID: "panel-1")
        client.reset()

        config.enabled = false
        sync.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]),
            layouts: [:]
        )
        await sync.advanceCarousel(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.count, 0, "a timer must not force a redraw onto a switched-off panel")
    }

    // MARK: - Failures

    func testARejectedKeyStopsEveryLoopAndIsSurfaced() async {
        let client = FakeDotClient()
        client.sendErrors = [.unauthorized]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.failure, .unauthorized)
        XCTAssertTrue(sync.credentialInvalid)
        XCTAssertEqual(sync.state(for: "panel-1").lastFailure, .unauthorized)

        client.reset()
        client.sendErrors = []
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.count, 0, "a rejected key must stop pushing until it is replaced")
    }

    func testARejectedKeyForgetsWhatThePanelWasShowing() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").pushedDigests.count, 1)

        client.sendErrors = [.unauthorized]
        let rejected = await sync.pushNow(deviceID: "panel-1")
        XCTAssertEqual(rejected.failure, .unauthorized)
        XCTAssertTrue(
            sync.state(for: "panel-1").pushedDigests.isEmpty,
            "the cleared digests have to be committed before `record` reads the stored state again"
        )

        // And the consequence: with a working key the panel is redrawn rather
        // than skipped as unchanged, because nothing here knows what it is
        // showing after a pass that failed halfway.
        client.reset()
        client.devices = [DotDevice(id: "panel-1", alias: "Quote 1", model: "quote_0")]
        _ = try? await sync.fetchDevices()
        XCTAssertFalse(sync.credentialInvalid)
        let resumed = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(resumed.pushed, 1)
        XCTAssertEqual(resumed.skipped, 0)
    }

    func testARejectedKeyDoesNotRollBackAStatusThatLandedMeanwhile() async {
        let client = FakeDotClient()
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        client.sendDelay = .milliseconds(400)
        client.sendErrors = [.unauthorized]
        async let failing: Void = { _ = await sync.pushNow(deviceID: "panel-1") }()

        // The pane's own status read finishes while the doomed write is still
        // on the wire, so it owns the labels, the render URL and this stamp.
        try? await Task.sleep(for: .milliseconds(60))
        let status = await sync.refreshStatus(deviceID: "panel-1")
        XCTAssertNotNil(status)
        let stamped = sync.state(for: "panel-1").lastStatusAt
        XCTAssertNotNil(stamped)

        _ = await failing
        XCTAssertTrue(sync.state(for: "panel-1").pushedDigests.isEmpty)
        XCTAssertEqual(
            sync.state(for: "panel-1").lastStatusAt,
            stamped,
            "the 401 knows about the digests and nothing else; its snapshot predates this read"
        )
    }

    func testACancelLandingAfterTheLastWriteSkipsTheStatusRead() async {
        let client = FakeDotClient()
        // The first paced request goes straight through, so the single canvas
        // write lands at once and the run is then parked in `paceRequest`
        // waiting for its turn to read status — the window this covers.
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a")),
            requestSpacing: .milliseconds(600)
        )
        async let running: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(client.pushes.count, 1, "the write should already be through")
        sync.cancelRun(deviceID: "panel-1")
        _ = await running

        XCTAssertEqual(client.statusReads, 0, "a cancelled run must not spend another request")
        XCTAssertNil(
            sync.state(for: "panel-1").lastFailure,
            "the client folds a cancelled transfer into `.network`, so the read would commit a failure nobody caused"
        )
    }

    func testATaskMissingFromTheLoopBecomesItsOwnGuidanceRatherThanANetworkError() async {
        let client = FakeDotClient()
        client.sendErrors = [.taskNotInLoop]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.failure, .taskMissing)
        XCTAssertFalse(sync.credentialInvalid)
        XCTAssertEqual(sync.state(for: "panel-1").lastFailure, .taskMissing)
    }

    func testARateLimitIsRetriedAndThenSucceeds() async {
        let client = FakeDotClient()
        client.sendErrors = [.rateLimited]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a")),
            retryDelays: [.milliseconds(1)]
        )
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 1)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(client.pushes.count, 2, "the first attempt plus the retry")
    }

    func testOnlyTransientFailuresAreWorthRetrying() {
        XCTAssertTrue(EInkSyncService.isTransient(.rateLimited))
        XCTAssertTrue(EInkSyncService.isTransient(.network("offline")))
        XCTAssertTrue(EInkSyncService.isTransient(.http(code: 503)))
        XCTAssertFalse(EInkSyncService.isTransient(.http(code: 400)))
        XCTAssertFalse(EInkSyncService.isTransient(.unauthorized))
        XCTAssertFalse(EInkSyncService.isTransient(.taskNotInLoop))
    }

    func testASettingsEditDoesNotLiftTheStopOnARejectedKey() async {
        let client = FakeDotClient()
        client.sendErrors = [.unauthorized]
        var config = device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        let sync = service(client: client, device: config)
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertTrue(sync.credentialInvalid)

        client.reset()
        config.orientation = .degrees180
        sync.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]),
            layouts: [:]
        )
        XCTAssertTrue(sync.credentialInvalid, "apiKeyPresent is still true after a 401 — an edit is not news")
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.count, 0)
    }

    func testThePickedBucketsAreTheOnesTheAssemblerIsAskedFor() async {
        let client = FakeDotClient()
        var slide = self.slide("a")
        slide.quotaFieldIDs = ["codex.five_hour", "claude.weekly"]
        let requested = RequestedFields()
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { request in
                requested.record(request)
                return EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot())
            },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [device(slides: [slide], taskKeys: ["k1"], playback: .single(slideID: "a"))]
            ),
            layouts: [:]
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(requested.last?.quotaFieldIDs, ["codex.five_hour", "claude.weekly"])

        // …and the assembler turns them into selectors the default order misses.
        let priority = EInkDataAssembler.priority(includingSelected: ["codex.five_hour", "claude.weekly"])
        XCTAssertTrue(priority.contains { $0.fieldID == "codex.five_hour" })
        XCTAssertEqual(
            priority.filter { $0.fieldID == "claude.weekly" }.count,
            1,
            "a bucket already in the default order must not be added twice"
        )
        XCTAssertNil(EInkDataAssembler.selector(fieldID: "nonsense"))
        XCTAssertNil(EInkDataAssembler.selector(fieldID: "notatool.weekly"))
    }

    func testSwitchingToAUsageLayoutKeepsTheQuotaChoices() {
        var slide = EInkSlide(
            id: "a",
            kind: .preset(.quotaLedger),
            quotaFieldIDs: ["f1", "f2", "f3", "f4", "f5"]
        )
        // Usage Trend has capacity 1, but quota fields are not its axis.
        slide.kind = .preset(.usageTrend)
        XCTAssertEqual(
            slide.fitted(to: .degrees0).quotaFieldIDs.count,
            5,
            "a hidden selection is still the user's, and it comes back with the layout"
        )
        slide.kind = .preset(.usageSplit)
        let fitted = slide.fitted(to: .degrees0)
        XCTAssertEqual(fitted.quotaFieldIDs.count, 5)
        XCTAssertEqual(fitted.usagePeriods.count, 4, "selection survives; playback derives pages")
    }

    func testRotatingKeepsTheSelectionAndPaginationHandlesCapacity() {
        var slide = EInkSlide(
            id: "a",
            kind: .preset(.quotaLedger),
            quotaFieldIDs: ["f1", "f2", "f3", "f4", "f5", "f6"]
        )
        // Portrait holds six, landscape five.
        XCTAssertEqual(slide.fitted(to: .degrees90).quotaFieldIDs.count, 6)
        XCTAssertEqual(slide.fitted(to: .degrees0).quotaFieldIDs.count, 6)

        slide = EInkSlide(id: "b", kind: .preset(.usageSplit), usagePeriods: EInkUsagePeriod.allCases)
        XCTAssertEqual(slide.fitted(to: .degrees0).usagePeriods.count, 4)

        // …and the device applies it, so a rotation cannot leave a slide
        // counting rows the panel will never print.
        let device = EInkDeviceConfig(
            deviceID: "panel-1",
            orientation: .degrees0,
            slides: [EInkSlide(
                id: "a",
                kind: .preset(.quotaLedger),
                quotaFieldIDs: ["f1", "f2", "f3", "f4", "f5", "f6"]
            )]
        ).sanitized
        XCTAssertEqual(device.slides[0].quotaFieldIDs.count, 6)
    }

    // MARK: - Digest

    func testTheDigestIgnoresTheGeneratedTimestampAndFollowsTheContent() throws {
        let device = EInkFixtures.device(orientation: .degrees0)
        let slide = EInkFixtures.slide(preset: .quotaLedger)
        var snapshot = EInkFixtures.snapshot()
        let first = try EInkRenderer.render(slide: slide, device: device, snapshot: snapshot)
        snapshot.generatedAtISO = "2026-02-02T02:02:02Z"
        let sameContent = try EInkRenderer.render(slide: slide, device: device, snapshot: snapshot)
        XCTAssertEqual(EInkSyncService.digest(of: first), EInkSyncService.digest(of: sameContent))

        snapshot.quota[0].remainingPercent = (snapshot.quota[0].remainingPercent + 11) % 100
        let changed = try EInkRenderer.render(slide: slide, device: device, snapshot: snapshot)
        XCTAssertNotEqual(EInkSyncService.digest(of: first), EInkSyncService.digest(of: changed))
    }

    func testTheClockInTheHeaderIsNotAContentChange() async throws {
        let device = EInkFixtures.device(orientation: .degrees0)
        let slide = EInkFixtures.slide(preset: .quotaLedger)
        var snapshot = EInkFixtures.snapshot()
        let first = try EInkRenderer.render(slide: slide, device: device, snapshot: snapshot)

        // Same numbers, a minute later.
        let later = EInkFixtures.referenceDate.addingTimeInterval(17 * 60)
        snapshot.generatedAt = later
        snapshot.generatedAtLabel = EInkFormat.timestampLabel(later, calendar: EInkFixtures.calendar())
        snapshot.generatedAtISO = "2026-01-01T00:17:00Z"
        let ticked = try EInkRenderer.render(slide: slide, device: device, snapshot: snapshot)

        XCTAssertNotEqual(
            EInkSyncService.digest(of: first, ignoring: nil),
            EInkSyncService.digest(of: ticked, ignoring: nil),
            "the label really is in windowData — that is what this guards against"
        )
        XCTAssertEqual(
            EInkSyncService.digest(of: first, ignoring: EInkFixtures.snapshot().generatedAtLabel),
            EInkSyncService.digest(of: ticked, ignoring: snapshot.generatedAtLabel),
            "an e-ink refresh is too expensive to spend on a clock"
        )
    }

    func testAnAutomaticPassSkipsWhenOnlyTheClockMoved() async {
        let client = FakeDotClient()
        let clockBox = MovingClock()
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { .key("synthetic-key") },
            snapshotProvider: { _ in
                var snapshot = EInkFixtures.snapshot()
                let now = clockBox.advance()
                snapshot.generatedAt = now
                snapshot.generatedAtLabel = EInkFormat.timestampLabel(now, calendar: EInkFixtures.calendar())
                snapshot.generatedAtISO = ISO8601DateFormatter().string(from: now)
                return EInkAssemblyOutcome(snapshot: snapshot)
            },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))]
            ),
            layouts: [:]
        )
        let first = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(first.pushed, 1)
        let second = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(second.pushed, 0)
        XCTAssertEqual(second.skipped, 1)
    }

    func testALateUnauthorizedDoesNotStopTheReplacementKey() async {
        let client = FakeDotClient()
        client.sendErrors = [.unauthorized]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        // The user pastes a new key while the failing write is on the wire.
        // The write is held open until the key has changed, so the 401 can
        // only land after it, however slow the machine running this is.
        let gate = EInkSendGate()
        client.sendGate = gate
        async let failing: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        await gate.waitUntilHeld()
        XCTAssertEqual(client.pushes.count, 1, "the write must be in flight for this to be the race it names")
        sync.credentialDidChange()
        await gate.release()
        _ = await failing
        XCTAssertFalse(
            sync.credentialInvalid,
            "a 401 belongs to the key that earned it, not to the one that replaced it"
        )
    }

    // MARK: - State store

    func testStateSurvivesARoundTripThroughTheStore() throws {
        let store = EInkSyncStateStore(homeDirectory: temporaryHome.path)
        var state = EInkSyncState()
        state["panel-1"] = EInkDeviceSyncState(
            deviceID: "panel-1",
            pushedDigests: ["k1": "abc123"],
            lastPushAt: EInkFixtures.referenceDate,
            lastFailure: .taskMissing,
            renderImageURL: "https://os-cdn.mindreset.tech/render/synthetic.png",
            onBattery: true,
            powerLabel: "Battery",
            slideIndex: 2,
            canvasTaskCount: 3
        )
        try store.save(state)

        let reloaded = EInkSyncStateStore(homeDirectory: temporaryHome.path).load()
        XCTAssertEqual(reloaded.version, EInkSyncState.currentVersion)
        XCTAssertEqual(reloaded["panel-1"].pushedDigests, ["k1": "abc123"])
        XCTAssertEqual(reloaded["panel-1"].lastFailure, .taskMissing)
        XCTAssertTrue(reloaded["panel-1"].onBattery)
        XCTAssertEqual(reloaded["panel-1"].slideIndex, 2)
        XCTAssertEqual(reloaded["panel-1"].canvasTaskCount, 3)
        XCTAssertEqual(
            reloaded["panel-1"].renderImage?.absoluteString,
            "https://os-cdn.mindreset.tech/render/synthetic.png"
        )
    }

    func testAnUnreadableStateFileIsTreatedAsAnEmptyOne() throws {
        let store = EInkSyncStateStore(homeDirectory: temporaryHome.path)
        try FileManager.default.createDirectory(
            at: store.url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not json".utf8).write(to: store.url)
        XCTAssertTrue(store.load().devices.isEmpty)
    }

    func testOnlyTheServicesOwnCDNIsAcceptedForAReadBackThumbnail() {
        XCTAssertTrue(DotRenderImagePolicy.isAllowed(URL(string: "https://os-cdn.mindreset.tech/a.png")!))
        XCTAssertFalse(DotRenderImagePolicy.isAllowed(URL(string: "http://os-cdn.mindreset.tech/a.png")!))
        XCTAssertFalse(DotRenderImagePolicy.isAllowed(URL(string: "https://example.com/a.png")!))
        XCTAssertFalse(
            DotRenderImagePolicy.isAllowed(URL(string: "https://os-cdn.mindreset.tech.example.com/a.png")!)
        )
    }

    func testAnUnknownPanelModelIsNotAdoptedAsAQuoteZero() {
        let merged = EInkDeviceMerge.merge(
            discovered: [
                DotDevice(id: "panel-1", alias: "Quote 1", model: "quote_0"),
                DotDevice(id: "panel-future", alias: "Something New", model: "quote_9")
            ],
            into: []
        )
        XCTAssertEqual(
            merged.map(\.deviceID),
            ["panel-1"],
            "a model this build has never been measured against must not be sent a Quote/0 payload"
        )
    }

    func testAConfiguredDeviceSurvivesAModelThisBuildDoesNotKnow() {
        let existing = [EInkDeviceConfig(deviceID: "panel-1", alias: "Quote 1", slides: [slide("a")])]
        let merged = EInkDeviceMerge.merge(
            discovered: [DotDevice(id: "panel-1", alias: "Renamed", model: "quote_9")],
            into: existing
        )
        XCTAssertEqual(merged.map(\.deviceID), ["panel-1"])
        XCTAssertEqual(merged[0].slides.map(\.id), ["a"])
    }

    func testAStatusReadThatWorkedClearsTheWarningItDisproves() async {
        let client = FakeDotClient()
        client.sendErrors = [.network("synthetic transport failure")]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").lastFailure, .network)

        // A device with its switch off has no automatic pass coming, so the
        // pane's own status read is the only thing that can retire the notice.
        let status = await sync.refreshStatus(deviceID: "panel-1")
        XCTAssertNotNil(status)
        XCTAssertNil(sync.state(for: "panel-1").lastFailure)
        XCTAssertNil(sync.state(for: "panel-1").lastError)
    }

    func testAStatusReadDoesNotRetireAWarningAboutTheWritePath() async {
        let client = FakeDotClient()
        client.sendErrors = [.taskNotInLoop]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(sync.state(for: "panel-1").lastFailure, .taskMissing)

        // The panel answers, and the Canvas API task is still not in its loop.
        // Clearing the notice would retire the one line that says what to fix.
        let status = await sync.refreshStatus(deviceID: "panel-1")
        XCTAssertNotNil(status)
        XCTAssertEqual(sync.state(for: "panel-1").lastFailure, .taskMissing)
    }

    func testASuccessfulReadLiftsARejectionAndRestartsSyncing() async {
        let client = FakeDotClient()
        client.sendErrors = [.unauthorized]
        let sync = service(
            client: client,
            device: device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        )
        _ = await sync.refresh(deviceID: "panel-1")
        XCTAssertTrue(sync.credentialInvalid)

        client.reset()
        client.devices = [DotDevice(id: "panel-1", alias: "Quote 1", model: "quote_0")]
        _ = try? await sync.fetchDevices()
        XCTAssertFalse(sync.credentialInvalid, "a call that worked proves the key does")
        let outcome = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(outcome.pushed, 1)
    }

    func testDefaultBucketsFollowTheAccountRatherThanTheCatalog() {
        // A Gemini-only account: none of the global order's first five exist.
        let live = ["gemini.weekly", "gemini.five_hour"]
        let ordered = EInkSlide.defaultQuotaFieldIDs(live: live)
        XCTAssertEqual(ordered, ["gemini.weekly", "gemini.five_hour"])

        let slide = EInkSlide.defaultQuotaSlide(available: live)
        XCTAssertEqual(slide.quotaFieldIDs, live, "every seeded row has to be one the panel can draw")

        // The verified order still leads where the account has those buckets.
        let mixed = EInkSlide.defaultQuotaFieldIDs(live: ["gemini.weekly", "claude.weekly", "claude.five_hour"])
        XCTAssertEqual(mixed, ["claude.five_hour", "claude.weekly", "gemini.weekly"])

        // Nothing cached yet is not "nothing exists".
        XCTAssertEqual(
            EInkSlide.defaultQuotaFieldIDs(live: []),
            EInkDataAssembler.defaultQuotaPriority.map(\.fieldID)
        )

        let merged = EInkDeviceMerge.merge(
            discovered: [DotDevice(id: "panel-1", alias: "Quote 1", model: "quote_0")],
            into: [],
            availableQuotaFieldIDs: live
        )
        XCTAssertEqual(merged[0].slides[0].quotaFieldIDs, live)
    }

    func testAnAppTimerLoopNeedsSomethingToRotate() async {
        let client = FakeDotClient()
        // One slide on the app timer: the loop would re-push the same panel
        // through the forced path every `secondsPerSlide`, digest check and
        // all, so it must not start.
        let sync = service(
            client: client,
            device: device(
                slides: [slide("a")],
                taskKeys: ["k1"],
                playback: .carousel(driver: .appTimer, secondsPerSlide: 30)
            )
        )
        sync.start()
        XCTAssertFalse(sync.hasCarouselLoop(deviceID: "panel-1"))
        sync.stop()

        let rotating = service(
            client: client,
            device: device(
                slides: [slide("a"), slide("b")],
                taskKeys: ["k1"],
                playback: .carousel(driver: .appTimer, secondsPerSlide: 30)
            )
        )
        rotating.start()
        XCTAssertTrue(rotating.hasCarouselLoop(deviceID: "panel-1"))
        rotating.stop()
    }

    func testAnUnreadableVaultIsNotCachedAsAMissingKey() async {
        let client = FakeDotClient()
        let probes = ProbeScript(answers: [.unavailable, .key("synthetic-key")])
        let sync = EInkSyncService(
            client: client,
            store: EInkSyncStateStore(homeDirectory: temporaryHome.path),
            apiKeyProvider: { probes.next() },
            snapshotProvider: { _ in EInkAssemblyOutcome(snapshot: EInkFixtures.snapshot()) },
            remoteDashboardURL: { nil },
            retryDelays: [],
            snapshotReuseWindow: .zero
        )
        sync.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))]
            ),
            layouts: [:]
        )
        let blocked = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(blocked.failure, .unauthorized)
        XCTAssertEqual(client.pushes.count, 0)

        // The Keychain unlocks. Nothing had to be rewritten or relaunched.
        let recovered = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(recovered.pushed, 1)
    }

    func testTurningSyncOffStopsAReplacementRunFromWritingThePanel() async {
        let client = FakeDotClient()
        client.sendDelay = .milliseconds(150)
        var config = device(slides: [slide("a")], taskKeys: ["k1"], playback: .single(slideID: "a"))
        let sync = service(client: client, device: config)
        sync.start()

        async let joined: Void = { _ = await sync.refresh(deviceID: "panel-1") }()
        try? await Task.sleep(for: .milliseconds(40))
        // A settings edit supersedes the run in flight, then the master switch
        // goes off before it finishes.
        config.orientation = .degrees180
        sync.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]),
            layouts: [:]
        )
        sync.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: false, devices: [config]),
            layouts: [:]
        )
        _ = await joined
        client.reset()
        let after = await sync.refresh(deviceID: "panel-1")
        XCTAssertEqual(after.pushed, 0)
        XCTAssertEqual(client.pushes.count, 0, "syncing is off; nothing may reach the panel")
        sync.stop()
    }

    func testANewQuotaSlideCarriesTheBucketsItWillDraw() {
        let slide = EInkSlide.defaultQuotaSlide()
        XCTAssertEqual(slide.quotaFieldIDs.count, EInkPreset.quotaLedger.capacity(for: .degrees0))
        XCTAssertEqual(
            slide.quotaFieldIDs,
            Array(EInkDataAssembler.defaultQuotaPriority.map(\.fieldID).prefix(5)),
            "the picker and the panel have to agree from the first frame"
        )
        // Portrait holds one more.
        XCTAssertEqual(EInkSlide.defaultQuotaSlide(orientation: .degrees90).quotaFieldIDs.count, 6)

        // And a merged-in device gets the same, not an empty selection the
        // renderer would quietly fill in.
        let merged = EInkDeviceMerge.merge(
            discovered: [DotDevice(id: "panel-1", alias: "Quote 1", model: "quote_0")],
            into: []
        )
        XCTAssertFalse(merged[0].slides[0].quotaFieldIDs.isEmpty)
    }

    // MARK: - Roster merge

    func testFetchingDevicesKeepsEveryExistingConfigurationAndOnlyRefreshesTheAlias() {
        let existing = [
            EInkDeviceConfig(
                deviceID: "panel-1",
                alias: "Old Name",
                enabled: true,
                orientation: .degrees270,
                playback: .carousel(driver: .appTimer, secondsPerSlide: 120),
                dataRefreshMinutes: 5,
                batteryRefreshMinutes: 90,
                taskKeys: ["k1", "k2"],
                slides: [slide("a"), slide("b")]
            ),
            EInkDeviceConfig(deviceID: "panel-gone", alias: "Retired", slides: [slide("z")])
        ]
        let merged = EInkDeviceMerge.merge(
            discovered: [
                DotDevice(id: "panel-2", alias: "New Panel", model: "quote_0"),
                DotDevice(id: "panel-1", alias: "New Name", model: "quote_0")
            ],
            into: existing
        )

        XCTAssertEqual(merged.map(\.deviceID), ["panel-2", "panel-1", "panel-gone"])
        let kept = merged.first { $0.deviceID == "panel-1" }
        XCTAssertEqual(kept?.alias, "New Name")
        XCTAssertEqual(kept?.orientation, .degrees270)
        XCTAssertEqual(kept?.dataRefreshMinutes, 5)
        XCTAssertEqual(kept?.batteryRefreshMinutes, 90)
        XCTAssertEqual(kept?.taskKeys, ["k1", "k2"])
        XCTAssertEqual(kept?.slides.map(\.id), ["a", "b"])
        XCTAssertEqual(kept?.playback, .carousel(driver: .appTimer, secondsPerSlide: 120))

        // A device the account no longer lists keeps its slides: a half-failed
        // roster read must not delete work someone did.
        XCTAssertEqual(merged.last?.slides.map(\.id), ["z"])

        // A device that is new gets a usable default rather than a blank one.
        let fresh = merged.first { $0.deviceID == "panel-2" }
        XCTAssertEqual(fresh?.slides.count, 1)
        XCTAssertEqual(fresh?.slides.first?.kind.preset, .quotaLedger)
        XCTAssertEqual(fresh?.enabled, false)
    }

    // MARK: - Preview

    func testAPortraitPreviewIsAuthoredSidewaysAndRotatedIntoThePanel() {
        let snapshot = EInkFixtures.snapshot()
        let slide = EInkFixtures.slide(preset: .quotaLedger)
        let landscape = EInkPreviewPlanner.plan(slide: slide, orientation: .degrees0, snapshot: snapshot)
        XCTAssertEqual(landscape.authoredWidth, 296)
        XCTAssertEqual(landscape.authoredHeight, 152)
        XCTAssertEqual(landscape.rotationDegrees, 0)
        XCTAssertFalse(landscape.boxes.isEmpty)

        let portrait = EInkPreviewPlanner.plan(slide: slide, orientation: .degrees90, snapshot: snapshot)
        XCTAssertEqual(portrait.authoredWidth, 152)
        XCTAssertEqual(portrait.authoredHeight, 296)
        XCTAssertEqual(portrait.panelWidth, 296)
        XCTAssertEqual(portrait.panelHeight, 152)
        XCTAssertEqual(portrait.rotationDegrees, 90)
        for box in portrait.boxes {
            XCTAssertLessThanOrEqual(box.frame.maxX, 152)
            XCTAssertLessThanOrEqual(box.frame.maxY, 296)
        }
    }

    func testACustomLayoutPreviewRefusesWhenTheLayoutIsGone() {
        let slide = EInkSlide(id: "custom", kind: .custom(layoutID: "layout-1"))
        let plan = EInkPreviewPlanner.plan(
            slide: slide,
            orientation: .degrees0,
            snapshot: EInkFixtures.snapshot(),
            layouts: [:]
        )
        XCTAssertTrue(plan.boxes.isEmpty)
        XCTAssertEqual(plan.failure, EInkRenderError.layoutMissing(layoutID: "layout-1"))
    }

    // MARK: - Alerts, border, tap link, quiet hours

    private func alertingSnapshot(remaining: Int) -> @Sendable (EInkSnapshotRequest) async throws -> EInkAssemblyOutcome {
        { _ in
            var snapshot = EInkFixtures.snapshot()
            snapshot.quota = snapshot.quota.map { row in
                guard row.fieldID == "claude.five_hour" else { return row }
                var copy = row
                copy.remainingPercent = remaining
                copy.forecast = nil
                return copy
            }
            return EInkAssemblyOutcome(snapshot: snapshot)
        }
    }

    /// A two-slot loop on purpose: the device drives the rotation, so the plan
    /// asks for no immediate redraw and an `refreshNow` in a push can only
    /// have come from the alert.
    private func alertDevice(threshold: Int = 10, tapLink: EInkTapLink = .none) -> EInkDeviceConfig {
        var config = device(
            slides: [
                EInkSlide(id: "a", title: "a", kind: .preset(.quotaLedger), quotaFieldIDs: ["claude.five_hour"]),
                EInkSlide(id: "b", title: "b", kind: .preset(.quotaRings), quotaFieldIDs: ["claude.five_hour"])
            ],
            taskKeys: ["k1", "k2", "k3"],
            playback: .carousel(driver: .deviceLoop, secondsPerSlide: 300)
        )
        config.alerts = EInkAlertConfig(enabled: true, thresholdPercent: threshold)
        config.tapLink = tapLink
        return config
    }

    /// The whole point of the alert: the panel says the one thing that
    /// matters, framed in black, and says it *once*.
    func testDeviceLoopAppendsAlertWithoutReplacingConfiguredPages() async {
        let client = FakeDotClient()
        let service = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 4))
        await service.refresh(deviceID: "panel-1")

        let push = try? XCTUnwrap(client.pushes.last)
        XCTAssertEqual(push?.border, 1)
        XCTAssertEqual(push?.refreshNow, false, "the device keeps rotating on its own clock")
        XCTAssertEqual(client.pushes.count, 3)
        XCTAssertFalse(client.pushes[0].payload.taskAlias?.contains("Alert") == true)
        XCTAssertFalse(client.pushes[1].payload.taskAlias?.contains("Alert") == true)
        let strings = push?.payload.windowData.allStrings ?? []
        XCTAssertTrue(strings.contains("ALERT · \(EInkFixtures.snapshot().generatedAtLabel)"))
        XCTAssertTrue(strings.contains("CLAUDE"))
        XCTAssertTrue(strings.contains("5 HOURS"))
    }

    /// Edge-triggered and persisted: a second pass with the same bucket still
    /// in trouble must not ask the panel to flash again.
    func testAnAlertThatIsAlreadyStandingDoesNotAskForAnotherRedraw() async {
        let client = FakeDotClient()
        let service = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 4))
        await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(service.state(for: "panel-1").alertingFieldID, "claude.five_hour")
        client.reset()
        await service.pushNow(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.first?.refreshNow, false, "the same alert is not news")
        XCTAssertEqual(client.pushes.first?.border, 1)
    }

    /// Restarting the app with the same bucket still under its threshold is
    /// the case the persisted state exists for.
    func testARestartWithTheSameAlertStandingDoesNotReAlert() async {
        let client = FakeDotClient()
        let first = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 4))
        await first.refresh(deviceID: "panel-1")
        await first.flushPendingWrites()
        client.reset()

        let second = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 4))
        XCTAssertEqual(second.state(for: "panel-1").alertingFieldID, "claude.five_hour")
        await second.pushNow(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.first?.refreshNow, false)
    }

    func testWhenTheConditionClearsTheNormalSlideAndTheWhiteBorderComeBack() async {
        let client = FakeDotClient()
        let service = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 4))
        await service.refresh(deviceID: "panel-1")
        client.reset()

        service.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [alertDevice(threshold: 1)]),
            layouts: [:]
        )
        await service.pushNow(deviceID: "panel-1")
        XCTAssertNil(service.state(for: "panel-1").alertingFieldID)
        XCTAssertEqual(client.pushes.last?.border, 0)
        XCTAssertFalse(client.pushes.contains { $0.payload.windowData.allStrings.contains("5 HOURS") })
    }

    func testAlertsCanBeTurnedOffPerDevice() async {
        let client = FakeDotClient()
        var config = alertDevice()
        config.alerts = EInkAlertConfig(enabled: false, thresholdPercent: 10)
        let service = service(client: client, device: config, snapshot: alertingSnapshot(remaining: 1))
        await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.first?.border, 0)
        XCTAssertNil(service.state(for: "panel-1").alertingFieldID)
    }

    /// A panel only alerts about what it shows. Anything else is news about
    /// something the reader never asked this panel to watch.
    func testADeviceOnlyAlertsAboutBucketsItsOwnSlidesDraw() {
        var config = alertDevice()
        config.slides = [EInkSlide(id: "a", kind: .preset(.quotaLedger), quotaFieldIDs: ["codex.weekly"])]
        var snapshot = EInkFixtures.snapshot()
        snapshot.quota = snapshot.quota.map { row in
            guard row.fieldID == "claude.five_hour" else { return row }
            var copy = row
            copy.remainingPercent = 1
            copy.forecast = nil
            return copy
        }
        XCTAssertNil(EInkAlertEvaluator.offendingFieldID(device: config, snapshot: snapshot))
    }

    /// A bucket well above the threshold still alerts when the pace model says
    /// it will not last the window.
    func testAnAtRiskVerdictAlertsEvenAboveTheThreshold() {
        let config = alertDevice()
        var snapshot = EInkFixtures.snapshot()
        snapshot.quota = snapshot.quota.map { row in
            guard row.fieldID == "claude.five_hour" else { return row }
            var copy = row
            copy.remainingPercent = 62
            copy.forecast = EInkQuotaForecast(verdict: .atRisk, projectedUsedPercent: 130, runOutAt: nil)
            return copy
        }
        XCTAssertEqual(EInkAlertEvaluator.offendingFieldID(device: config, snapshot: snapshot), "claude.five_hour")
    }

    func testTheTapLinkRidesOnEveryPayloadAndIsOmittedWhenThereIsNone() async {
        let client = FakeDotClient()
        let linked = service(
            client: client,
            device: alertDevice(tapLink: .custom("https://example.com/panel")),
            snapshot: alertingSnapshot(remaining: 90)
        )
        await linked.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.first?.link, "https://example.com/panel")

        client.reset()
        let unlinked = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 90))
        await unlinked.pushNow(deviceID: "panel-1")
        XCTAssertNil(client.pushes.first?.link)
    }

    func testTheRemoteDashboardLinkIsOnlySentWhenRemoteIsConfigured() async {
        let client = FakeDotClient()
        let withWorkspace = service(
            client: client,
            device: alertDevice(tapLink: .remoteDashboard),
            snapshot: alertingSnapshot(remaining: 90),
            remoteDashboardURL: { URL(string: "https://example.com/dashboard") }
        )
        await withWorkspace.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.first?.link, "https://example.com/dashboard")

        client.reset()
        let without = service(
            client: client,
            device: alertDevice(tapLink: .remoteDashboard),
            snapshot: alertingSnapshot(remaining: 90),
            remoteDashboardURL: { nil }
        )
        await without.pushNow(deviceID: "panel-1")
        XCTAssertNil(client.pushes.first?.link)
    }

    /// Quiet hours live on the device, so the write happens once per change —
    /// not once per refresh.
    func testQuietHoursAreWrittenOnceAndOnlyAfterTheUserTurnsThemOn() async {
        let client = FakeDotClient()
        let service = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 90))
        await service.refresh(deviceID: "panel-1")
        XCTAssertTrue(client.sleepWrites.isEmpty, "a device nobody configured is not written to")

        var config = alertDevice()
        config.quietHours = EInkQuietHours(enabled: true, start: "23:00", end: "07:00")
        service.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]),
            layouts: [:]
        )
        await service.pushNow(deviceID: "panel-1")
        XCTAssertEqual(client.sleepWrites.count, 1)
        XCTAssertEqual(client.sleepWrites.first?.start, "23:00")
        XCTAssertEqual(client.sleepWrites.first?.end, "07:00")
        XCTAssertTrue(client.sleepWrites.first?.enabled ?? false)

        await service.pushNow(deviceID: "panel-1")
        XCTAssertEqual(client.sleepWrites.count, 1, "an unchanged window is not rewritten")

        config.quietHours = EInkQuietHours(enabled: false, start: "23:00", end: "07:00")
        service.apply(
            settings: EInkSyncSettings(apiKeyPresent: true, syncEnabled: true, devices: [config]),
            layouts: [:]
        )
        await service.pushNow(deviceID: "panel-1")
        XCTAssertEqual(client.sleepWrites.count, 2, "turning it off is a change worth sending")
        XCTAssertFalse(client.sleepWrites.last?.enabled ?? true)
    }

    /// A slide keeps its buckets when it is switched to a usage layout. Those
    /// buckets are not on screen, so an alert about one would be news from
    /// nowhere.
    func testASlideSwitchedToAUsageLayoutStopsBeingWatched() {
        var config = alertDevice()
        config.slides = [
            EInkSlide(id: "a", kind: .preset(.heatmap), quotaFieldIDs: ["claude.five_hour"])
        ]
        var snapshot = EInkFixtures.snapshot()
        snapshot.quota = snapshot.quota.map { row in
            guard row.fieldID == "claude.five_hour" else { return row }
            var copy = row
            copy.remainingPercent = 1
            copy.forecast = nil
            return copy
        }
        XCTAssertEqual(EInkAlertEvaluator.watchedFieldIDs(config), [])
        XCTAssertNil(EInkAlertEvaluator.offendingFieldID(device: config, snapshot: snapshot))

        config.slides = [EInkSlide(id: "a", kind: .preset(.forecast), quotaFieldIDs: ["claude.five_hour"])]
        XCTAssertEqual(
            EInkAlertEvaluator.offendingFieldID(device: config, snapshot: snapshot),
            "claude.five_hour"
        )
    }

    /// Changing where a tap goes changes nothing on screen, so the digest has
    /// to carry it or the new link never leaves the Mac.
    func testChangingTheTapLinkAloneStillReachesThePanel() async {
        let client = FakeDotClient()
        let service = service(client: client, device: alertDevice(), snapshot: alertingSnapshot(remaining: 90))
        await service.refresh(deviceID: "panel-1")
        let pushedFirst = client.pushes.count
        XCTAssertGreaterThan(pushedFirst, 0)

        client.reset()
        service.apply(
            settings: EInkSyncSettings(
                apiKeyPresent: true,
                syncEnabled: true,
                devices: [alertDevice(tapLink: .custom("https://example.com/panel"))]
            ),
            layouts: [:]
        )
        await service.refresh(deviceID: "panel-1")
        XCTAssertEqual(client.pushes.first?.link, "https://example.com/panel")
        XCTAssertGreaterThan(client.pushes.count, 0, "a link-only change is still a change")
    }

    /// A reset just happened, so the numbers behind the panel jumped: redraw
    /// rather than sitting on the old ones for the rest of the cadence.
    func testAResetBoundaryForcesAnImmediateRedrawOnTheNextPass() {
        let now = EInkFixtures.referenceDate
        XCTAssertFalse(EInkAlertEvaluator.resetBoundaryPassed(recorded: nil, now: now))
        XCTAssertFalse(EInkAlertEvaluator.resetBoundaryPassed(recorded: now.addingTimeInterval(60), now: now))
        XCTAssertTrue(EInkAlertEvaluator.resetBoundaryPassed(recorded: now.addingTimeInterval(-1), now: now))

        let snapshot = EInkFixtures.snapshot()
        let next = EInkAlertEvaluator.nextResetAt(snapshot, after: EInkFixtures.referenceDate)
        XCTAssertEqual(next, snapshot.quota.compactMap(\.resetAt).min())
    }
}
