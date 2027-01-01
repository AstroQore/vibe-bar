import Foundation
import Synchronization
import XCTest
@testable import VibeBarApp
@testable import VibeBarCore

/// The app's own model, surface and overview figures over the real service
/// and a loopback Relay. Nothing here sets a state by hand.
@MainActor
final class SharedUsageEndToEndTests: XCTestCase {
    @MainActor private final class Mac {
        let name: String
        let home: URL
        let engine: DeviceSyncEngine
        private let ledger: UsageEventLedger
        private(set) var cost: CostUsageService
        private var local: DeviceSyncLocalCost
        private(set) var model: DeviceSyncModel!
        private(set) var unreadable = 0
        /// Whether the cost surfaces were told to wait, in order.
        private(set) var reading: [Bool] = []
        private var generation = 0

        init(_ name: String, home: URL, engine: DeviceSyncEngine, dollars: Double) throws {
            self.name = name
            self.home = home
            self.engine = engine
            ledger = try UsageEventLedger(url: home.appendingPathComponent("usage_events.sqlite3"))
            local = .init(revision: 1, snapshots: Self.snapshots(dollars))
            cost = CostUsageService(homeDirectory: home.path, usageLedger: ledger, initialSnapshots: local.snapshots)
            let usage = DeviceSyncUsageService(ledger: ledger, engine: engine, homeDirectory: home.path,
                                               requiresCostAuthority: true, availability: .testing)
            model = DeviceSyncModel(engine: engine, usage: usage,
                overview: { [weak self] in self?.overview($0) ?? .init(total: .empty, byDevice: [:]) },
                localCost: { [weak self] in self?.local },
                usageChanged: { [weak self] in self?.aggregate() },
                readingTotals: { [weak self] active in
                    self?.reading.append(active)
                    self?.cost.setReadingGroupTotals(active)
                })
            model.showUsage(true)
        }

        private static func snapshots(_ dollars: Double) -> [ToolType: CostSnapshot] {
            var builder = RemoteCostSnapshotBuilder(tool: .codex, now: Date(), calendar: .current)
            builder.add(occurredAt: Calendar.current.startOfDay(for: Date()), model: "example", tokens: Int(dollars * 1000),
                        costUSD: dollars, requestCount: 1, dailyOnly: true)
            return [.codex: builder.snapshot(sourceCount: 1)]
        }

        /// A new scan of this Mac's own logs.
        func spend(_ dollars: Double) {
            local = .init(revision: local.revision + 1, snapshots: Self.snapshots(dollars))
            cost = CostUsageService(homeDirectory: home.path, usageLedger: ledger, initialSnapshots: local.snapshots)
            aggregate()
        }

        private func overview(_ tools: [ToolType]) -> DeviceSyncCostOverview {
            cost.deviceSyncOverview(tools: tools, localDeviceID: model.presentation.status.details.first(where: \.isLocal)?.id)
        }

        private func aggregate() {
            // The newest request wins, as in `AppEnvironment`.
            generation &+= 1
            let current = generation
            Task { [weak self] in
                guard let self else { return }
                let contribution = (try? await model.costContribution(excludingMirrorsOf: [])) ?? .empty
                guard current == generation else { return }
                cost.setRemoteSnapshots([:], contribution: contribution, excluding: [])
                model.didApplyUsageCost(contribution)
            }
        }

        var surface: SharedUsageSurface? { model.sharedSurface }

        /// The Overview's headline as the card shows it: a figure, or `nil`
        /// when the card says "Syncing", "Unavailable" or draws a dash.
        var headline: Double? {
            let overview = model.costOverview(tools: [.codex])
            guard !overview.groupWaitingForRepublication, overview.unavailableStatus == nil, overview.expiredDays.isEmpty,
                  cost.historyIssue(for: [.codex]) == nil, !overview.unavailablePeriods.contains(.all) else { return nil }
            return overview.total.allTimeCostUSD
        }

        /// One pass of the app's own refresh. Every look at the figures on
        /// the way checks that nothing unreadable reads as zero.
        func sync(file: StaticString = #filePath, line: UInt = #line) async {
            model.perform(.syncNow)
            for _ in 0..<200 where model.presentation.operation != nil { try? await Task.sleep(for: .milliseconds(50)) }
            try? await Task.sleep(for: .milliseconds(150))
            if let headline { XCTAssertGreaterThan(headline, 0, "\(name) shows zero", file: file, line: line) } else { unreadable += 1 }
        }
    }

    private var notes: [String] = []
    private var vaults: [String: DeviceSyncTestVault] = [:]

    private func wait(_ what: String, _ macs: [Mac], timeout: TimeInterval = 120, file: StaticString = #filePath, line: UInt = #line,
                      until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !done() {
            guard Date() < end else {
                let states = macs.map { "\($0.name): \($0.model.presentation.sharedUsage) activity \($0.model.sharedActivity) shows \(String(describing: $0.headline))" }
                XCTFail("\(what)\n" + states.joined(separator: "\n"), file: file, line: line)
                throw SyncProtocolError("test_timeout")
            }
            for mac in macs {
                await mac.sync(file: file, line: line)
                // The service waits minutes after a failed publication. The
                // row offers a retry; take it, as a person would.
                guard mac.surface?.notice?.action == .run(.retry) else { continue }
                notes.append("\(what): \(mac.name) \(String(describing: mac.model.presentation.sharedUsage.notice?.problem))")
                await press(.retry, on: mac)
            }
        }
        print("E2E \(what): " + macs.map { mac in
            let shown = mac.headline.map { String(format: "$%.4f", $0) } ?? "unreadable"
            return "\(mac.name) \(shown) [\(mac.surface?.chip.label ?? "-")] \(mac.surface?.countedBy(now: Date()) ?? "own count")"
        }.joined(separator: " | "))
    }

    /// Runs one request through the model, as a control does.
    private func press(_ operation: SharedUsageOperation, on mac: Mac) async {
        for _ in 0..<20 {
            mac.model.runShared(operation)
            for _ in 0..<1200 where mac.model.sharedActivity.running != nil { try? await Task.sleep(for: .milliseconds(50)) }
            // "Try again in a moment", and so does the person.
            guard mac.model.sharedActivity.failed?.reason == .busy else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func testTheAppFollowsTakesOverSharesAndLeaves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer {
            relay.kill()
            print("E2E notes: \(notes)")
        }
        defer { PricingResolver.forgetCachedStateForTests() }

        let macs = try await group(relay, root: root)
        let (studio, laptop, office) = (macs[0], macs[1], macs[2])

        // A Linux machine's history, imported by the Studio alone.
        let producer = UUID()
        try await importLinux(producer, on: studio)
        for mac in macs { mac.model.startWhenConfigured() }

        // 1. Nobody counts yet; one press on one Mac.
        try await wait("before", macs) { macs.allSatisfy { $0.surface != nil && $0.headline != nil } }
        XCTAssertEqual(studio.surface?.isOn, false)
        XCTAssertEqual(studio.surface?.hints, [L10n.Settings.DeviceSync.Unified.pick])
        await press(.enable, on: studio)
        try await wait("first Mac counts", [studio]) { studio.surface?.isPublisher == true && studio.surface?.showsGroupTotals == true }

        // 2. The others follow without being asked.
        try await wait("others follow", macs) {
            macs.allSatisfy { $0.surface?.showsGroupTotals == true && abs(($0.headline ?? 0) - 17) < 0.001 }
        }
        for mac in [laptop, office] {
            XCTAssertTrue(mac.model.presentation.sharedUsage.following)
            XCTAssertEqual(mac.surface?.isOn, true)
            XCTAssertEqual(mac.surface?.isPublisher, false)
            XCTAssertEqual(mac.surface?.overviewNotes.first, L10n.Popover.Overview.Devices.unifiedNote)
        }

        // 3. Share the Linux machine's history from the Mac that holds it.
        let machine = try XCTUnwrap(studio.surface?.machines.first { $0.source.producer == producer })
        XCTAssertFalse(machine.isShared)
        await press(.share(machine.source), on: studio)
        XCTAssertNil(studio.model.sharedActivity.failed)
        try await wait("history shared", macs) {
            macs.allSatisfy { ($0.headline ?? 0) > 17.001 && $0.surface?.machines.first?.isShared == true }
        }
        let shared = try XCTUnwrap(studio.headline)
        for mac in macs { XCTAssertEqual(try XCTUnwrap(mac.headline), shared, accuracy: 0.0001) }
        let priced = shared - 17

        // 4. Another Mac takes over with other prices: asked once.
        try reprice(root)
        await press(.takeOver, on: laptop)
        guard case let .price(id, price)? = laptop.model.sharedActivity.prompt else {
            return XCTFail("no price question: \(laptop.model.sharedActivity) \(laptop.model.presentation.sharedUsage)")
        }
        XCTAssertEqual(Double(price.previousMicros) / 1_000_000, shared, accuracy: 0.0001)
        let proposed = Double(price.proposedMicros) / 1_000_000
        XCTAssertEqual(proposed, 17 + priced * 2, accuracy: 0.0001)
        XCTAssertEqual(laptop.surface?.notice?.kind, .price)
        XCTAssertEqual(laptop.headline ?? 0, shared, accuracy: 0.0001, "nothing changes before the answer")
        await press(.confirm(id), on: laptop)
        XCTAssertNil(laptop.model.sharedActivity.prompt)
        try await wait("laptop counts with its prices", macs) {
            laptop.surface?.isPublisher == true && macs.allSatisfy { abs(($0.headline ?? 0) - proposed) < 0.0001 }
        }
        XCTAssertEqual(studio.surface?.isPublisher, false)

        // 5. The Linux machine moves to the new probe: one question, on the
        // Mac that counts.
        let writer = try await enrollWriter(host: laptop.engine, producer: producer, root: root)
        try await wait("the question", macs) {
            laptop.model.attentionCount == 1 && studio.surface?.answerOn != nil
        }
        XCTAssertEqual(studio.model.attentionCount, 0)
        let row = try XCTUnwrap(laptop.model.attentionGroups.flatMap(\.rows).first)
        XCTAssertEqual(row.choices.count, 2)
        guard case let .answerSharedUsage(question, same)? = row.choices.first?.action else { return XCTFail("no answer") }
        XCTAssertEqual(question.writer, writer)
        await press(.answer(question, sameMachine: same), on: laptop)
        try await wait("answered", macs) { laptop.model.attentionCount == 0 && studio.surface?.answerOn == nil }
        for mac in macs { XCTAssertNotEqual(mac.headline, 0) }

        // 6. Stop sharing. Until the new totals arrive the old ones are not
        // shown and nothing reads as zero.
        let before = macs.map(\.unreadable)
        let held = try XCTUnwrap(studio.surface?.machines.first { $0.source.producer == producer })
        await press(.stopSharing(held.source), on: studio)
        XCTAssertNil(studio.model.sharedActivity.failed)
        try await wait("sharing stopped", macs) {
            macs.allSatisfy { abs(($0.headline ?? 0) - 17) < 0.001 && $0.surface?.machines.first?.isShared != true }
        }
        print("E2E looks at an unreadable total while stopping: \(zip(before, macs).map { $1.unreadable - $0 })")

        // 7. The counting Mac is removed.
        let laptopID = try XCTUnwrap(laptop.model.presentation.sharedUsage.localDevice)
        await laptop.model.stop()
        try await studio.engine.revoke(device: laptopID)
        try await wait("the counting Mac left", [studio, office]) {
            if case .removed? = studio.surface?.notice?.kind { true } else { false }
        }
        XCTAssertEqual(studio.surface?.notice?.action, .run(.takeOver))
        XCTAssertEqual(studio.headline ?? 0, 17, accuracy: 0.001, "the last totals stay")
        try await wait("a follower falls back", [office]) { office.surface?.isOn == false && office.surface?.notice != nil }
        XCTAssertEqual(office.surface?.notice?.action, .run(.enable))
        XCTAssertEqual(office.surface?.overviewNotes, [L10n.Popover.Overview.Devices.note])
        await press(.takeOver, on: studio)
        XCTAssertNil(studio.model.sharedActivity.failed)
        XCTAssertNil(studio.model.sharedActivity.prompt)
        try await wait("studio counts again", [studio, office]) {
            studio.surface?.isPublisher == true && studio.surface?.notice == nil && office.surface?.isOn == true
        }
        XCTAssertEqual(studio.headline ?? 0, 17, accuracy: 0.001)

        // 8. Off is this Mac's choice alone, and it stays.
        await press(.disable, on: office)
        await office.sync()
        XCTAssertEqual(office.surface?.isOn, false)
        XCTAssertEqual(office.surface?.showsGroupTotals, false)
        XCTAssertEqual(office.surface?.hints, [], "somebody counts")
        XCTAssertEqual(office.surface?.overviewNotes, [L10n.Popover.Overview.Devices.note])
        await office.sync()
        XCTAssertEqual(office.surface?.isOn, false)
        XCTAssertEqual(studio.surface?.isPublisher, true)
        XCTAssertGreaterThan(office.headline ?? 0, 0)
        for mac in macs { await mac.model.stop() }
    }

    func testAQuestionThatStaysWithoutAnAnswerReachesTheList() {
        var question = SharedUsageState.Question(subject: "s-1", writer: "writer", from: 1_899_000_000, kind: .conflict)
        question.canAnswerSame = false
        question.canAnswerDifferent = false
        var shared = SharedUsageState(available: true)
        shared.enabled = true
        shared.localDevice = "local"
        shared.publisher = "local"
        shared.isPublisher = true
        shared.badge = .attention
        shared.notice = .init(problem: .decision, action: .answer)
        shared.questions = [question]
        let local = SyncDeviceInfo(id: "local", name: "Laptop", platform: "macos", version: "1.0", at: 0, isLocal: true, state: .current)
        let model = DeviceSyncModel(engine: nil, usage: nil,
                                    presentation: .init(status: SyncDeviceSnapshot(local: .current, details: [local])))
        var time = Duration.zero
        model.questionTime = { time }
        model.show(shared)
        XCTAssertEqual(model.attentionCount, 0)
        XCTAssertEqual(model.sharedSurface?.badge, .catchingUp)
        time = .seconds(600)
        model.show(shared)
        XCTAssertEqual(model.attentionCount, 1)
        XCTAssertEqual(model.attentionGroups.first?.rows.first?.choices, [])
        XCTAssertEqual(model.sharedSurface?.badge, .attention)
        shared.questions = []
        shared.notice = nil
        model.show(shared)
        XCTAssertEqual(model.attentionCount, 0)
    }

    /// The counting Mac drops off for 25 minutes while another one works.
    func testAFollowerShowsItsOwnFiguresUntilTheCountingMacReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer {
            relay.kill()
            print("E2E notes: \(notes)")
        }
        // Minutes pass at once; only the engines' own clock knows.
        let skipped = Mutex(Duration.zero), studioIsOut = Mutex(false)
        let live = SyncPollTiming.live(), network = SyncRelayClient.liveTransport()
        let timing = SyncPollTiming(now: { live.now() + skipped.withLock { $0 } }, wallSeconds: live.wallSeconds,
                                    sleep: live.sleep, jitter: live.jitter, slow: live.slow)
        let macs = try await group(relay, root: root, timing: timing) { name in
            guard name == "Studio" else { return network }
            return { request in
                if studioIsOut.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
                return try await network(request)
            }
        }
        let (studio, laptop, office) = (macs[0], macs[1], macs[2])
        let producer = UUID()
        try await importLinux(producer, on: studio)
        for mac in macs { mac.model.startWhenConfigured() }
        try await wait("before", macs) { macs.allSatisfy { $0.surface != nil && $0.headline != nil } }
        await press(.enable, on: studio)
        try await wait("all on the shared totals", macs) {
            macs.allSatisfy { $0.surface?.showsGroupTotals == true && abs(($0.headline ?? 0) - 17) < 0.001 }
        }
        typealias Unified = L10n.Settings.DeviceSync.Unified
        // Every engine here goes by this Mac's own name.
        let counting = try XCTUnwrap(laptop.surface?.publisher)

        // 1. The Studio is out, and the Office spends $4 more.
        studioIsOut.withLock { $0 = true }
        office.spend(6)
        let others = [laptop, office]
        for _ in 0..<4 { for mac in others { await mac.sync() } }
        for mac in others {
            XCTAssertEqual(mac.headline ?? 0, 17, accuracy: 0.001, "\(mac.name): a short lag changes nothing")
            XCTAssertEqual(mac.surface?.hints, [])
        }

        // 2. 25 minutes later the followers show their own count, and say so.
        skipped.withLock { $0 += .seconds(25 * 60) }
        try await wait("followers on their own figures", others) {
            others.allSatisfy { $0.surface?.showsGroupTotals == false && abs(($0.headline ?? 0) - 21) < 0.001 }
        }
        for mac in others {
            XCTAssertEqual(mac.model.presentation.sharedUsage.fallbackReason, .newerUsage)
            XCTAssertEqual(mac.surface?.isOn, true)
            XCTAssertEqual(mac.surface?.hints, [Unified.ownFigures(device: counting)])
            XCTAssertEqual(mac.surface?.countedBy(now: Date()), Unified.countedBy(device: counting))
            XCTAssertEqual(mac.surface?.overviewNotes, [L10n.Popover.Overview.Devices.note])
        }

        // 3. It returns, counts the rest, and they go back by themselves.
        studioIsOut.withLock { $0 = false }
        try await studio.engine.sendHeartbeat(.object(["name": .string("Studio"), "platform": .string("macos"),
            "app_version": .string("1"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
        try await wait("the Studio caught up", [studio]) { abs((studio.headline ?? 0) - 21) < 0.001 }
        for mac in others { await mac.sync() }
        skipped.withLock { $0 += .seconds(61) }
        try await wait("back on the shared totals", macs) {
            macs.allSatisfy { $0.surface?.showsGroupTotals == true && abs(($0.headline ?? 0) - 21) < 0.001 }
        }
        for mac in others {
            XCTAssertNil(mac.model.presentation.sharedUsage.fallbackReason)
            XCTAssertEqual(mac.surface?.badge, .current)
            XCTAssertEqual(mac.surface?.hints, [])
        }

        // 4. A Mac that turned the totals off still sees, and can stop, what
        // is shared.
        let machine = try XCTUnwrap(studio.surface?.machines.first { $0.source.producer == producer })
        await press(.share(machine.source), on: studio)
        try await wait("history shared", macs) { macs.allSatisfy { ($0.headline ?? 0) > 21.001 } }
        await press(.disable, on: office)
        await office.sync()
        XCTAssertEqual(office.surface?.isOn, false)
        let listed = try XCTUnwrap(office.surface?.machines.first)
        XCTAssertEqual(office.surface?.machines.count, 1)
        XCTAssertEqual(listed.source.producer, producer)
        XCTAssertNotNil(listed.sharedFrom, "another Mac holds the history")
        await press(.stopSharing(listed.source), on: office)
        XCTAssertNil(office.model.sharedActivity.failed)
        XCTAssertEqual(office.surface?.machines, [])
        XCTAssertEqual(office.surface?.isOn, false)
        try await wait("stopped from a Mac that is off", [studio, laptop]) {
            [studio, laptop].allSatisfy { abs(($0.headline ?? 0) - 21) < 0.001 && $0.surface?.machines.first?.isShared != true }
        }
        await office.sync()
        XCTAssertEqual(office.surface?.machines, [])
        for mac in macs { await mac.model.stop() }
    }

    /// A launch shows the group's last totals before the relay answers, on
    /// the Mac that counts and on one that follows.
    func testALaunchShowsTheLastSharedTotalsWithoutTheRelay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let macs = try await group(relay, root: root)
        for mac in macs { mac.model.startWhenConfigured() }
        try await wait("before", macs) { macs.allSatisfy { $0.surface != nil && $0.headline != nil } }
        await press(.enable, on: macs[0])
        try await wait("all on the shared totals", macs) {
            macs.allSatisfy { $0.surface?.showsGroupTotals == true && abs(($0.headline ?? 0) - 17) < 0.001 }
        }
        for mac in macs { await mac.model.stop() }

        for (mac, dollars) in [(macs[0], 10.0), (macs[1], 5.0)] {
            let asked = Mutex(false)
            let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: mac.home.path),
                vault: SyncIdentityStore(backend: try XCTUnwrap(vaults[mac.name]).backend), allowLoopback: true, attempts: 1,
                transport: { _ in
                    asked.withLock { $0 = true }
                    try await Task.sleep(for: .seconds(3600))
                    throw URLError(.timedOut)
                })
            let again = try Mac(mac.name, home: mac.home, engine: engine, dollars: dollars)
            XCTAssertEqual(again.headline, dollars, "\(mac.name) knows only its own logs before it reads the group's totals")
            again.model.startWhenConfigured()
            // Its own share never shows as the group's on the way.
            XCTAssertEqual(again.cost.historyIssue(for: [.codex]), .reading, mac.name)
            for _ in 0..<4000 where again.headline == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(again.headline ?? 0, 17, accuracy: 0.001, "\(mac.name): the first figure after launch")
            XCTAssertEqual(again.reading, [true, false], mac.name)
            for _ in 0..<400 where again.surface?.showsGroupTotals != true || again.headline != 17 || !asked.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(asked.withLock { $0 }, "\(mac.name) goes on to the relay")
            XCTAssertEqual(again.surface?.showsGroupTotals, true, "\(mac.name): \(again.model.presentation.sharedUsage)")
            XCTAssertEqual(again.headline ?? 0, 17, accuracy: 0.001, mac.name)
            XCTAssertEqual(again.model.presentation.sharedUsage.isPublisher, mac.name == "Studio")
            // Turned off while the relay still does not answer. With the
            // switch off a Mac adds up the group itself; without usage sync
            // it has only its own logs.
            let own = mac.name == "Studio" ? 17 : dollars
            if mac.name == "Studio" {
                await press(.disable, on: again)
            } else {
                var preferences = again.model.presentation.preferences
                preferences.syncUsage = false
                again.model.apply(preferences: preferences, privacyMode: false)
            }
            for _ in 0..<200 where again.surface?.showsGroupTotals == true || again.headline != own {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNotEqual(again.surface?.showsGroupTotals, true, mac.name)
            XCTAssertEqual(again.headline ?? 0, own, accuracy: 0.001, mac.name)
            await again.model.stop()
        }
    }

    /// Nothing to read, usage sync off, or privacy: the figures come back at
    /// once instead of waiting for totals that will not arrive.
    func testALaunchWithoutSharedTotalsShowsThisMacsFigures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func mac(_ name: String) throws -> Mac {
            let home = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            return try Mac(name, home: home, engine: DeviceSyncEngine(store: SyncStore(homeDirectory: home.path),
                vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend)), dollars: 5)
        }
        let alone = try mac("alone")
        alone.model.startWhenConfigured()
        for _ in 0..<400 where alone.headline == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(alone.headline, 5)
        XCTAssertEqual(alone.reading, [true, false])

        let off = try mac("off")
        off.model.startWhenConfigured()
        XCTAssertNil(off.headline)
        var preferences = off.model.presentation.preferences
        preferences.syncUsage = false
        off.model.apply(preferences: preferences, privacyMode: false)
        XCTAssertEqual(off.headline, 5)
        await off.model.stop()
        off.model.startWhenConfigured()
        XCTAssertEqual(off.reading, [true, false])

        let paused = try mac("paused")
        paused.model.startWhenConfigured()
        paused.model.apply(preferences: paused.model.presentation.preferences, privacyMode: true)
        XCTAssertEqual(paused.reading, [true, false])
        for mac in [alone, paused] { await mac.model.stop() }
    }

    func testThisMacOnlyIsNotHiddenWhileTheGroupIsRead() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = CostUsageService(homeDirectory: home.path, initialSnapshots: [:])
        service.setReadingGroupTotals(true)
        XCTAssertEqual(service.historyIssue(for: [.codex]), .reading)
        XCTAssertFalse(service.overviewUsesLocalOnly(hasPicker: false, selectedLocal: false, tools: [.codex]))
        XCTAssertTrue(service.overviewUsesLocalOnly(hasPicker: false, selectedLocal: true, tools: [.codex]))
        let all = await service.snapshotIssue(tools: [.codex], devices: .all, local: nil)
        let own = await service.snapshotIssue(tools: [.codex], devices: .local, local: nil)
        XCTAssertEqual(all, .reading)
        XCTAssertNil(own)
        service.setReadingGroupTotals(false)
        XCTAssertNil(service.historyIssue(for: [.codex]))
        XCTAssertTrue(service.overviewUsesLocalOnly(hasPicker: false, selectedLocal: false, tools: [.codex]))
    }

    /// The Usage page's figures come from a read of their own. One made while
    /// the group's totals were missing stays covered until the next is in.
    func testTheUsagePageWaitsForAReadMadeAfterTheTotalsArrived() async throws {
        let (ledger, directory) = try UsageLedgerFixtures.makeLedger("reading-totals")
        defer { try? FileManager.default.removeItem(at: directory) }
        func ingest(_ name: String) async throws {
            try await ledger.ingest(UsageLedgerFixtures.batch(tool: .codex, path: "/Users/example/.synthetic/\(name).jsonl", events: [
                PricedUsageEvent(event: UsageLedgerFixtures.event(date: Date().addingTimeInterval(-60), messageId: name, requestId: name), costUSD: 1)
            ]))
        }
        try await ingest("own")
        let page = UsageStatsViewModel(ledger: ledger,
            aggregator: UsageDashboardAggregator(ledger: ledger, sessions: nil, structures: nil, activity: nil),
            sessionIndex: { fatalError("the test opens no session index") })
        page.setReadingGroupTotals(true)
        page.setRange(.month)
        for _ in 0..<400 where page.snapshot.hero.requests != 1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(page.snapshot.hero.requests, 1)
        XCTAssertTrue(page.isReadingGroupTotals)

        // Stands for the group's totals: the ledger now answers with more.
        try await ingest("group")
        page.setReadingGroupTotals(false)
        XCTAssertTrue(page.isReadingGroupTotals, "what is on show is still the old read")
        // A filter changed meanwhile replaces that read and ends the wait too.
        page.setRange(.week)
        for _ in 0..<2000 where page.isReadingGroupTotals { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertFalse(page.isReadingGroupTotals)
        XCTAssertEqual(page.snapshot.hero.requests, 2)
        page.stop()
    }

    /// Three Macs in one group, each with its own cost.
    private func group(_ relay: LocalDeviceSyncRelay, root: URL, timing: SyncPollTiming = .live(),
                       transport: (String) -> SyncRelayClient.Transport? = { _ in nil }) async throws -> [Mac] {
        var macs: [Mac] = []
        for (index, (name, dollars)) in [("Studio", 10.0), ("Laptop", 5.0), ("Office", 2.0)].enumerated() {
            let home = root.appendingPathComponent("mac-\(index)")
            let vault = DeviceSyncTestVault()
            vaults[name] = vault
            let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: home.path),
                vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 2,
                transport: transport(name), timing: timing)
            if let first = macs.first?.engine {
                let code = try await first.announcePairing()
                let check = try await engine.join(code: code, name: name)
                _ = try await first.approvePairing(code: code, matchingCheck: check)
                try await engine.completeJoin()
            } else {
                let draft = try await engine.prepareBootstrap()
                try await engine.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
            }
            macs.append(try Mac(name, home: home, engine: engine, dollars: dollars))
        }
        return macs
    }

    private func importLinux(_ producer: UUID, on mac: Mac) async throws {
        let remote = try RemoteUsageLedger(url: VibeBarLocalStore.baseDirectory(homeDirectory: mac.home.path)
            .appendingPathComponent("remote_usage.sqlite3"))
        _ = try await remote.importBatch(try linuxBatch(workspace: UUID(), producer: producer), sequence: 1, receivedAt: Date())
    }

    private func linuxBatch(workspace: UUID, producer: UUID) throws -> RemoteIngestPayload {
        let day = Date().addingTimeInterval(-10 * 86_400).ISO8601Format()
        return try RemotePayloadDecoder.decode(JSONSerialization.data(withJSONObject: [
            "schema": 1, "workspace_id": workspace.uuidString.lowercased(), "producer_id": producer.uuidString.lowercased(),
            "probe": ["alias": "build-01", "version": "0", "platform": "linux-x86_64", "timezone": "UTC"],
            "previous_sequence": NSNull(),
            "operations": [[
                "op": "usage_upsert", "source_key": String(repeating: "s", count: 43), "source_generation": 1,
                "event_key": String(repeating: "e", count: 43), "tool": "codex", "occurred_at": day, "observed_at": day,
                "model": "gpt-5", "tokens": ["input": 1_000_000, "output": 100_000, "cache_read": 0, "cache_creation": 0,
                                            "reasoning": 0, "tool": 0, "total_only": NSNull()] as [String: Any],
                "request_count": 1, "service_tier": NSNull(), "accounting": "exact", "parser_version": 1,
            ] as [String: Any]],
            "status": ["last_scan_at": day, "backlog_batches": 0, "applied_control_sequence": 0,
                       "sources": ["codex": "ok"]] as [String: Any],
        ] as [String: Any]))
    }

    /// Doubles every rate of the price table the process resolves.
    private func reprice(_ root: URL) throws {
        func doubled(_ value: Any, _ key: String) -> Any {
            if let object = value as? [String: Any] {
                return Dictionary(uniqueKeysWithValues: object.map { ($0.key, doubled($0.value, $0.key)) })
            }
            guard let number = value as? NSNumber, ["input", "output", "cache"].contains(where: key.hasPrefix) else { return value }
            return number.doubleValue * 2
        }
        let table = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PricingResolver.active))
        let cache = PricingResolver.cacheFileURL(homeDirectory: root.path)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: doubled(table, "")).write(to: cache)
        XCTAssertTrue(PricingResolver.reloadIfChanged(homeDirectory: root.path), "the prices did not change")
    }

    private func enrollWriter(host: DeviceSyncEngine, producer: UUID, root: URL) async throws -> String {
        let writer = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("writer-" + UUID().uuidString).path),
            vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: 1)
        let code = try await host.announcePairing()
        let check = try await writer.join(code: code, name: "build-01 new", role: .source)
        _ = try await host.approvePairing(code: code, matchingCheck: check, sourceGrants: ["device": .write, "usage": .write])
        try await writer.completeJoin()
        let hour = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 3600).rounded(.down) * 3600 - 3600)
        try await writer.sendHeartbeat(.object(["name": .string("build-01 new"), "platform": .string("linux"),
            "app_version": .string("0"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false),
            "replaces": .object(["via": .string(producer.uuidString.lowercased()), "hour": .string(hour.ISO8601Format())])]))
        let membership = await writer.membership()
        return try XCTUnwrap(membership?.device)
    }
}
