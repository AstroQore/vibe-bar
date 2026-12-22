import Darwin
import Foundation
import XCTest
@testable import VibeBarCore

/// The real Linux probe (`AstroQore/vibebar-probe`) as a child process.
/// `VIBEBAR_PROBE_SOURCE` names its checkout; `VIBEBAR_PROBE_PYTHON` an
/// interpreter with `cryptography` installed (default: the checkout's
/// `.venv`). Everything it reads and writes lives under the test's root.
private final class ProbeCLI: @unchecked Sendable {
    struct Result {
        let status: Int32
        let stdout: String
        let stderr: String
        var lastJSON: [String: Any]? {
            stdout.split(separator: "\n").last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
    }

    final class Running: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var output = Data()
        private var errors = Data()
        private let exited = DispatchSemaphore(value: 0)

        fileprivate init(_ configure: (Process) -> Void) throws {
            configure(process)
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { [exited] _ in exited.signal() }
            out.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard let self, !chunk.isEmpty else { return }
                self.lock.withLock { self.output.append(chunk) }
            }
            err.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard let self, !chunk.isEmpty else { return }
                self.lock.withLock { self.errors.append(chunk) }
            }
            try process.run()
        }

        var stdout: String { lock.withLock { String(decoding: output, as: UTF8.self) } }
        var stderr: String { lock.withLock { String(decoding: errors, as: UTF8.self) } }

        func line(prefix: String, timeout: Duration = .seconds(30)) async throws -> String {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while clock.now < deadline {
                if let line = stdout.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) { return String(line) }
                if !process.isRunning { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw SyncProtocolError("probe_output_missing: \(stderr)")
        }

        func finish(timeout: TimeInterval = 60) async -> Result {
            let exited = exited
            let finished = await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: exited.wait(timeout: .now() + timeout) == .success) }
            }
            if !finished, process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            try? await Task.sleep(for: .milliseconds(100))
            return Result(status: finished ? process.terminationStatus : -9, stdout: stdout, stderr: stderr)
        }
    }

    let source: URL
    let python: URL
    let state: URL
    let config: URL
    let identity: URL
    let root: URL

    init(root: URL, name: String, configuration: [String: Any]) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VIBEBAR_PROBE_SOURCE"], !path.isEmpty else {
            throw XCTSkip("Set VIBEBAR_PROBE_SOURCE to run the real probe")
        }
        source = URL(fileURLWithPath: path, isDirectory: true)
        python = environment["VIBEBAR_PROBE_PYTHON"].map { URL(fileURLWithPath: $0) }
            ?? source.appendingPathComponent(".venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw XCTSkip("Set VIBEBAR_PROBE_PYTHON to an interpreter with cryptography installed")
        }
        self.root = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        state = self.root.appendingPathComponent("probe.sqlite3")
        config = self.root.appendingPathComponent("config.json")
        identity = self.root.appendingPathComponent("identity.json")
        try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys]).write(to: config)
    }

    func start(_ arguments: [String]) throws -> Running {
        try Running { process in
            process.executableURL = python
            process.currentDirectoryURL = root
            process.environment = ["PYTHONPATH": source.appendingPathComponent("src").path, "PYTHONDONTWRITEBYTECODE": "1",
                                   "PYTHONNOUSERSITE": "1", "HOME": root.path, "TZ": "UTC"]
            process.arguments = ["-m", "vibebar_probe.cli", "--state", state.path, "--config", config.path,
                                 "--identity", identity.path] + arguments
        }
    }

    func run(_ arguments: [String]) async throws -> Result {
        await (try start(arguments)).finish()
    }
}

final class DeviceSyncProbeWriterTests: XCTestCase {
    private static let posix: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    private func hourText(_ date: Date) -> String {
        String(Self.posix.string(from: date).prefix(13)) + ":00:00Z"
    }

    /// One Codex session the probe parses: response ids make portable event ids.
    private func writeCodexLog(home: URL, _ events: [(id: String, at: Date, input: Int, cached: Int, output: Int)]) throws {
        let directory = home.appendingPathComponent(".codex/sessions/2026", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var lines = [#"{"type":"session_meta","payload":{"id":"synthetic-session","cwd":"/home/example/project"}}"#]
        for event in events {
            let object: [String: Any] = ["type": "token_usage_record", "timestamp": Self.posix.string(from: event.at), "payload": [
                "response_id": event.id, "model": "synthetic-model",
                "usage": ["input_tokens": event.input, "cached_input_tokens": event.cached, "output_tokens": event.output]]]
            lines.append(String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        }
        try (lines.joined(separator: "\n") + "\n").write(to: directory.appendingPathComponent("synthetic.jsonl"),
                                                         atomically: true, encoding: .utf8)
    }

    /// Code from the Mac, `join` in the probe, the request seen and approved
    /// on the Mac with matching digits, `join` finishing with the device id.
    private func pair(_ probe: ProbeCLI, name: String, approver: DeviceSyncEngine) async throws -> String {
        let code = try await approver.announcePairing()
        let join = try probe.start(["join", code, "--name", name])
        let digits = try await join.line(prefix: "Pairing check: ").dropFirst("Pairing check: ".count)
        let request = try await approver.pairingRequest(code: code)
        XCTAssertEqual(request.role, .source, "a probe asks to join as a source")
        XCTAssertEqual(request.name, name)
        XCTAssertEqual(request.check, String(digits), "both sides derive the same check digits")
        let device = try await approver.approvePairing(code: code, matchingCheck: request.check)
        let joined = await join.finish()
        XCTAssertEqual(joined.status, 0, joined.stderr)
        XCTAssertEqual(joined.lastJSON?["device_id"] as? String, device)
        return device
    }

    private func runUntilCurrent(_ probe: ProbeCLI, attempts: Int = 6) async throws -> String {
        var state = ""
        for _ in 0..<attempts {
            let result = try await probe.run(["run-once"])
            state = result.lastJSON?["state"] as? String ?? "unreadable: \(result.stdout) \(result.stderr)"
            if state == "current" || state == "migration_needs_hour" { break }
        }
        return state
    }

    func testRealProbeJoinsAsWriterAndItsUsageCountsOnceThroughTheHandoff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        let now = Date()
        let handoff = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600 - 3600)
        let writerHome = root.appendingPathComponent("writer-home", isDirectory: true)
        let migratingHome = root.appendingPathComponent("migrating-home", isDirectory: true)
        let prior = UUID().uuidString.lowercased()
        let writer = try ProbeCLI(root: root, name: "writer", configuration: ["home_directory": writerHome.path])
        let migrating = try ProbeCLI(root: root, name: "migrating",
                                     configuration: ["schema": 1, "device_id": prior, "home_directory": migratingHome.path])
        try relay.start()
        defer { relay.kill() }

        func engine(_ name: String) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                             vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: 1)
        }
        let mac = engine("mac")
        let bridge = engine("bridge")
        let draft = try await mac.prepareBootstrap()
        try await mac.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        let bridgeCode = try await mac.announcePairing()
        let bridgeCheck = try await bridge.join(code: bridgeCode, name: "Bridge Mac")
        let bridgeID = try await mac.approvePairing(code: bridgeCode, matchingCheck: bridgeCheck)
        try await bridge.completeJoin()

        // 1. A plain writer: its usage counts, and it is shown as write-only.
        try writeCodexLog(home: writerHome, [("synthetic-response-a", handoff.addingTimeInterval(300), 12, 2, 3)])
        let writerID = try await pair(writer, name: "Build server", approver: mac)
        let writerState = try await runUntilCurrent(writer)
        XCTAssertEqual(writerState, "current")
        try await mac.pull()
        let devices = await mac.devices()
        let shown = try XCTUnwrap(devices.first { $0.id == writerID })
        XCTAssertEqual(shown.role, .writer)
        XCTAssertEqual(shown.name, "Build server")
        XCTAssertNotNil(shown.platform, "the probe reports the system it runs on")
        XCTAssertEqual(devices.first { $0.id == bridgeID }?.role, .full)
        let snapshot = await mac.snapshot
        let presented = try XCTUnwrap(DeviceSyncDevice.list(snapshot).first { $0.id == writerID })
        XCTAssertEqual(presented.roleLabel, L10n.Settings.DeviceSync.Role.writer)

        // 2. A migrating probe hands its v1 bridge over at a fixed hour.
        try writeCodexLog(home: migratingHome, [
            ("synthetic-response-before", handoff.addingTimeInterval(-3000), 40, 0, 0),
            ("synthetic-response-after", handoff.addingTimeInterval(600), 20, 0, 5),
        ])
        let migratingID = try await pair(migrating, name: "Old probe", approver: mac)
        var state = try await runUntilCurrent(migrating)
        if state == "migration_needs_hour" {
            // No v1 delivery ledger in this synthetic setup: the operator names the hour.
            let chosen = try await migrating.run(["migrate", "--from-hour", hourText(handoff)])
            XCTAssertEqual(chosen.status, 0, chosen.stderr)
            state = try await runUntilCurrent(migrating)
        }
        XCTAssertEqual(state, "current")
        // What the v1 bridge had republished: the hour before the handoff,
        // and a copy of the first handed-off hour without event ids.
        func bridged(_ hour: Date, _ at: Date, input: Int64, output: Int64) -> SyncJSON {
            let id = "\(prior)/codex/\(hourText(hour).prefix(13))/0"
            return .object(["schema": .int(1), "kind": .string("usage_hour"), "id": .string(id), "harness": .string("codex"),
                            "hour": .string(hourText(hour)), "parser": .int(1), "via": .string(prior),
                            "events": .array([.object(["id": .null, "t": .int(Int64(at.timeIntervalSince1970)),
                                "m": .string("synthetic-model"), "s": .string("synthetic-session"), "in": .int(input),
                                "out": .int(output), "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])])])
        }
        let before = bridged(handoff.addingTimeInterval(-3600), handoff.addingTimeInterval(-3000), input: 40, output: 0)
        let copy = bridged(handoff, handoff.addingTimeInterval(600), input: 20, output: 5)
        try await bridge.pull()
        try await bridge.submit(collection: "usage", changes: [
            .init(identifier: before["id"]!.text!, payload: before), .init(identifier: copy["id"]!.text!, payload: copy)
        ])
        try await mac.pull()

        let marker = try await mac.visibleRecords(owner: migratingID, collection: "device").first?["replaces"]
        XCTAssertEqual(marker, .object(["via": .string(prior), "hour": .string(hourText(handoff))]))

        // The kernel's counting rule over what the Mac verified.
        func reports(_ owners: [(String, SyncDeviceKind)]) async throws -> [SyncJSON] {
            var result: [SyncJSON] = []
            for (owner, kind) in owners {
                for payload in try await mac.visibleRecords(owner: owner, collection: "usage") {
                    result.append(.object(["device": .string(owner), "kind": .string(kind.rawValue), "payload": payload]))
                }
            }
            return result
        }
        let writerTotals = try SyncUsage.count(try await reports([(writerID, .source)]))["totals"]
        XCTAssertEqual(writerTotals?["in"], .int(10))
        XCTAssertEqual(writerTotals?["cr"], .int(2))
        XCTAssertEqual(writerTotals?["out"], .int(3))
        let handed = try await reports([(migratingID, .source), (bridgeID, .full)])
        let counted = try SyncUsage.count(handed, replacements: [prior: hourText(handoff)])["totals"]
        XCTAssertEqual(counted?["in"], .int(60), "the bridge's hour before the handoff plus the probe's own hour, once each")
        XCTAssertEqual(counted?["out"], .int(5))
        let doubled = try SyncUsage.count(handed)["totals"]
        XCTAssertEqual(doubled?["in"], .int(80), "without the marker the bridged copy would count again")

        // The app's projection: the same totals on the Usage page.
        let home = root.appendingPathComponent("mac")
        let ledger = try UsageEventLedger(url: VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
            .appendingPathComponent("usage_events.sqlite3"))
        let service = DeviceSyncUsageService(ledger: ledger, engine: mac, homeDirectory: home.path, clock: { now })
        try await service.mergeVisibleUsage()
        let range = DateInterval(start: handoff.addingTimeInterval(-7200), end: now.addingTimeInterval(3600))
        let writerSummary = try await ledger.summary(.init(range: range, devices: .devices([writerID])))
        XCTAssertEqual(writerSummary.requests, 1)
        XCTAssertEqual(writerSummary.freshInput, 10)
        XCTAssertEqual(writerSummary.cacheRead, 2)
        XCTAssertEqual(writerSummary.output, 3)
        let handoffSummary = try await ledger.summary(.init(range: range, devices: .devices([migratingID, bridgeID])))
        XCTAssertEqual(handoffSummary.requests, 2)
        XCTAssertEqual(handoffSummary.freshInput, 60)
        XCTAssertEqual(handoffSummary.output, 5)
        let everything = try await ledger.summary(.init(range: range))
        XCTAssertEqual(everything.realTotalTokens, 15 + 65)
    }
}
