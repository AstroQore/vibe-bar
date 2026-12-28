import Foundation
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
        let cost: CostUsageService
        private(set) var model: DeviceSyncModel!
        private(set) var unreadable = 0

        init(_ name: String, home: URL, engine: DeviceSyncEngine, dollars: Double) throws {
            self.name = name
            self.home = home
            self.engine = engine
            let ledger = try UsageEventLedger(url: home.appendingPathComponent("usage_events.sqlite3"))
            var builder = RemoteCostSnapshotBuilder(tool: .codex, now: Date(), calendar: .current)
            builder.add(occurredAt: Calendar.current.startOfDay(for: Date()), model: "example", tokens: Int(dollars * 1000),
                        costUSD: dollars, requestCount: 1, dailyOnly: true)
            let snapshots = [ToolType.codex: builder.snapshot(sourceCount: 1)]
            cost = CostUsageService(homeDirectory: home.path, usageLedger: ledger, initialSnapshots: snapshots)
            let usage = DeviceSyncUsageService(ledger: ledger, engine: engine, homeDirectory: home.path,
                                               requiresCostAuthority: true, availability: .testing)
            model = DeviceSyncModel(engine: engine, usage: usage,
                overview: { [weak self] in self?.overview($0) ?? .init(total: .empty, byDevice: [:]) },
                localCost: { .init(revision: 1, snapshots: snapshots) },
                usageChanged: { [weak self] in self?.aggregate() })
            model.showUsage(true)
        }

        private func overview(_ tools: [ToolType]) -> DeviceSyncCostOverview {
            cost.deviceSyncOverview(tools: tools, localDeviceID: model.presentation.status.details.first(where: \.isLocal)?.id)
        }

        private func aggregate() {
            Task { [weak self] in
                guard let self else { return }
                let contribution = (try? await model.costContribution(excludingMirrorsOf: [])) ?? .empty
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

    private var relay: LocalDeviceSyncRelay?
    private var notes: [String] = []

    /// The test Relay's process can lock up inside SQLite, every handler
    /// thread waiting to open the database while `/health`, which opens
    /// none, still answers. The app has to live through a Relay that is
    /// gone for a while anyway, so the test brings it back on its port.
    private func reviveRelay(_ what: String) async throws {
        guard let relay, let url = URL(string: "http://127.0.0.1:\(relay.port)/admin/v2/workspaces/\(relay.workspace)/suspend")
        else { return }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"suspended":false}"#.utf8)
        request.setValue("Bearer " + relay.adminToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let response = try? await URLSession(configuration: .ephemeral).data(for: request).1
        guard (response as? HTTPURLResponse)?.statusCode != 200 else { return }
        notes.append("\(what): the Relay was stuck and came back")
        relay.kill()
        try relay.start()
    }

    /// A step of the test's own against the Relay, past one such lock-up.
    private func step<T>(_ what: String, _ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch SyncRelayError.unavailable {
            try await reviveRelay(what)
            return try await body()
        }
    }

    private func wait(_ what: String, _ macs: [Mac], timeout: TimeInterval = 120, file: StaticString = #filePath, line: UInt = #line,
                      until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        var probe = Date().addingTimeInterval(10)
        while !done() {
            guard Date() < end else {
                let states = macs.map { "\($0.name): \($0.model.presentation.sharedUsage) activity \($0.model.sharedActivity) shows \(String(describing: $0.headline))" }
                XCTFail("\(what)\n" + states.joined(separator: "\n"), file: file, line: line)
                throw SyncProtocolError("test_timeout")
            }
            if Date() > probe {
                try await reviveRelay(what)
                probe = Date().addingTimeInterval(10)
            }
            for mac in macs {
                await mac.sync(file: file, line: line)
                // The service waits minutes after a failed publication. The
                // row offers a retry; take it, as a person would.
                guard mac.surface?.notice?.action == .run(.retry) else { continue }
                notes.append("\(what): \(mac.name) \(String(describing: mac.model.presentation.sharedUsage.notice?.problem))")
                try await reviveRelay(what)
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
        self.relay = relay
        defer {
            relay.kill()
            print("E2E notes: \(notes)")
        }
        defer { PricingResolver.forgetCachedStateForTests() }

        // Three Macs in one group, each with its own cost.
        var macs: [Mac] = []
        for (index, (name, dollars)) in [("Studio", 10.0), ("Laptop", 5.0), ("Office", 2.0)].enumerated() {
            let home = root.appendingPathComponent("mac-\(index)")
            let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: home.path),
                vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: 2)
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
        let (studio, laptop, office) = (macs[0], macs[1], macs[2])

        // A Linux machine's history, imported by the Studio alone.
        let workspace = UUID(), producer = UUID()
        let remote = try RemoteUsageLedger(url: VibeBarLocalStore.baseDirectory(homeDirectory: studio.home.path)
            .appendingPathComponent("remote_usage.sqlite3"))
        _ = try await remote.importBatch(try linuxBatch(workspace: workspace, producer: producer), sequence: 1, receivedAt: Date())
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
        let writer = try await step("new probe") { try await enrollWriter(host: laptop.engine, producer: producer, root: root) }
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
        try await step("removal") { try await studio.engine.revoke(device: laptopID) }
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
