import XCTest
@testable import VibeBarCore

final class DeviceSyncDisplayTests: XCTestCase {
    private func device(_ id: String, _ name: String? = nil, local: Bool = false, _ state: SyncDeviceState = .current) -> SyncDeviceInfo {
        SyncDeviceInfo(id: id, name: name, platform: "macos", version: "1.0", at: 1_900_000_000, isLocal: local, state: state)
    }

    private func devices(_ details: SyncDeviceInfo...) -> [DeviceSyncDevice] {
        DeviceSyncDevice.list(SyncDeviceSnapshot(local: .current, details: details))
    }

    // MARK: States

    func testAClosedLaptopIsNeverAlarming() {
        for state in [SyncDeviceState.asleep, .stale, .unknown, .current, .incomplete, .relayUnreachable] {
            XCTAssertNotEqual(DeviceSyncDevice.Status(state, isLocal: false), .needsAttention, "\(state)")
            XCTAssertNotEqual(DeviceSyncDevice.Status(state, isLocal: true), .needsAttention, "\(state)")
        }
        XCTAssertNil(DeviceSyncDevice.Status(.unknown, isLocal: false).label, "only the last-seen time")
        XCTAssertEqual(DeviceSyncDevice.Status(.conflict, isLocal: false), .needsAttention)
        XCTAssertEqual(DeviceSyncDevice.Status(.revoked, isLocal: false), .removed)
        XCTAssertNotNil(DeviceSyncDevice.Status(.unknown, isLocal: true).label)
    }

    func testIssuesSayWhatToDo() {
        XCTAssertNil(DeviceSyncIssue(.current))
        XCTAssertNil(DeviceSyncIssue(.asleep))
        XCTAssertEqual(DeviceSyncIssue(.rejected), .removed)
        XCTAssertEqual(DeviceSyncIssue(.revoked)?.remedy, .leave)
        XCTAssertEqual(DeviceSyncIssue(.relayUnreachable)?.remedy, .retry)
        XCTAssertEqual(DeviceSyncIssue(.relayUnreachable)?.needsAttention, false)
        XCTAssertEqual(DeviceSyncIssue(.incomplete)?.needsAttention, false)
        XCTAssertEqual(DeviceSyncIssue(.keysUnavailable)?.needsAttention, true)
    }

    func testStage() {
        var presentation = DeviceSyncPresentation()
        func stage(_ privacy: Bool = false) -> DeviceSyncStage { DeviceSyncStage(presentation, privacyMode: privacy) }
        XCTAssertEqual(stage(), .notSetUp)
        XCTAssertEqual(stage(true), .paused)
        XCTAssertFalse(presentation.isMember)

        // A join survives a restart, also one that starts offline.
        presentation.verification = "123456"
        XCTAssertEqual(stage(), .joining)
        presentation.status = SyncDeviceSnapshot(local: .relayUnreachable)
        XCTAssertEqual(stage(), .joining)
        XCTAssertFalse(presentation.isMember)

        // Approved while nobody waited: the number is still there, the group is too.
        presentation.status = SyncDeviceSnapshot(local: .current, details: [device("a", local: true)])
        XCTAssertEqual(stage(), .member)

        presentation = DeviceSyncPresentation(status: SyncDeviceSnapshot(local: .unknown))
        XCTAssertEqual(stage(), .recovering)
        for blocked in [SyncDeviceState.keysUnavailable, .identityInUse, .relayUnreachable, .rejected, .conflict] {
            presentation = DeviceSyncPresentation(status: SyncDeviceSnapshot(local: blocked))
            XCTAssertEqual(stage(), .member, "\(blocked)")
            XCTAssertTrue(presentation.isMember)
        }
    }

    func testEveryFailureHasASentenceInEveryFlow() {
        let failures: [DeviceSyncFailure] = [
            .disabled, .invalidInput, .verificationMismatch, .recoveryNotConfirmed, .invitationExpired,
            .credentialsUnavailable, .permissionDenied, .identityInUse, .conflict, .relayUnavailable, .storage, .unexpected,
        ]
        for failure in failures {
            for flow in DeviceSyncFlow.allCases.map(Optional.some) + [nil] {
                let message = failure.message(during: flow)
                XCTAssertFalse(message.isEmpty)
                XCTAssertFalse(message.hasPrefix("settings."), "\(failure) has no words: \(message)")
            }
        }
        XCTAssertNotEqual(DeviceSyncFailure.invalidInput.message(during: .join),
                          DeviceSyncFailure.invalidInput.message(during: .recover))
    }

    func testLastSyncIsTheNewerOfReportAndRequest() {
        var presentation = DeviceSyncPresentation()
        XCTAssertNil(presentation.lastSync)
        presentation.status = SyncDeviceSnapshot(local: .current, details: [device("a", local: true), device("b")])
        XCTAssertEqual(presentation.lastSync, Date(timeIntervalSince1970: 1_900_000_000))
        let later = Date(timeIntervalSince1970: 1_900_000_100)
        presentation.lastManualSync = later
        XCTAssertEqual(presentation.lastSync, later)
    }

    // MARK: Devices

    func testThisMacIsFirstAndRemovedDevicesLast() {
        let list = devices(device("1", "Alpha", .revoked), device("2", "Zeta", local: true), device("3", "Beta"), device("4", "Alpha 10"), device("5", "Alpha 2"))
        XCTAssertEqual(list.map(\.id), ["2", "5", "4", "3", "1"])
        XCTAssertEqual(DeviceSyncDevice.withUsage(list, [:]).map(\.id), ["2", "5", "4", "3"])
        let some = UsageSummaryMetrics(requests: 1, unpricedRequests: 0, costMicros: 1, freshInput: 1, output: 1, cacheRead: 0, cacheCreation: 0)
        let totals = DeviceUsageTotals(today: .empty, last7Days: .empty, last30Days: some)
        XCTAssertEqual(DeviceSyncDevice.withUsage(list, ["1": totals]).count, 5)
    }

    func testSharedAndMissingNamesStayTellable() {
        let list = devices(device("aaaa-1", "Mac"), device("bbbb-2", "Mac"), device("cccc-3"), device("dddd-4", "Solo"))
        XCTAssertEqual(Set(list.map(\.name)).count, 4)
        XCTAssertEqual(list.first { $0.id == "dddd-4" }?.name, "Solo")
        XCTAssertEqual(list.first { $0.id == "aaaa-1" }?.name, "Mac (AAAA)")
    }

    // MARK: Countdown

    func testCountdown() {
        let start = Date(timeIntervalSince1970: 1_000)
        let countdown = DeviceSyncCountdown(from: start)
        XCTAssertEqual(countdown.text(at: start), "10:00")
        XCTAssertEqual(countdown.text(at: start.addingTimeInterval(18.4)), "9:42")
        XCTAssertEqual(countdown.text(at: start.addingTimeInterval(599.5)), "0:01")
        XCTAssertFalse(countdown.isExpired(at: start.addingTimeInterval(599.9)))
        XCTAssertTrue(countdown.isExpired(at: start.addingTimeInterval(600)))
        XCTAssertEqual(countdown.text(at: start.addingTimeInterval(700)), "0:00")
    }

    // MARK: Input

    func testInvitationForgivesWhatPastingDoes() throws {
        let code = try SyncInvitation(workspace: UUID().uuidString.lowercased(), pairingID: SyncCrypto.random(16),
                                      secret: SyncCrypto.random(16), genesis: SyncCrypto.b64(SyncCrypto.random(32)),
                                      origin: SyncRelayOrigin("https://relay.example.invalid")).text()
        let wrapped = "  " + code.prefix(40) + "\n" + code.dropFirst(40).lowercased() + "\u{200B}\n"
        XCTAssertEqual(DeviceSyncInput.invitation(wrapped), code)
        _ = try SyncInvitation(text: try XCTUnwrap(DeviceSyncInput.invitation(wrapped)))
        XCTAssertNil(DeviceSyncInput.invitation("VB2-SHORT"))
        XCTAssertNil(DeviceSyncInput.invitation("VB-12345-12345"))
    }

    func testRecoveryKeySurvivesTheLineBreaksItIsShownWith() throws {
        let key = try SyncRecoveryKey(seed: Data(repeating: 7, count: 32))
        let shown = key.text.enumerated().map { $0.offset % 20 == 19 ? "\($0.element)\n" : String($0.element) }.joined()
        XCTAssertEqual(try SyncRecoveryKey(text: try XCTUnwrap(DeviceSyncInput.recoveryKey(shown))).seed, key.seed)
        XCTAssertNil(DeviceSyncInput.recoveryKey(" \n"))
    }

    func testRelayAddress() {
        XCTAssertEqual(DeviceSyncInput.relay(" Relay.Example.com/ ")?.url.absoluteString, "https://relay.example.com")
        XCTAssertEqual(DeviceSyncInput.relay("https://relay.example.com:8443")?.url.absoluteString, "https://relay.example.com:8443")
        XCTAssertNil(DeviceSyncInput.relay("http://relay.example.com"))
        XCTAssertNil(DeviceSyncInput.relay("https://relay.example.com/path"))
        XCTAssertNil(DeviceSyncInput.relay(""))
    }

    func testDeviceName() {
        XCTAssertEqual(DeviceSyncInput.deviceName("  Studio\u{7}\u{202E} Mac \n"), "Studio Mac")
        XCTAssertEqual(DeviceSyncInput.deviceName(String(repeating: "x", count: 90))?.count, 60)
        XCTAssertNil(DeviceSyncInput.deviceName(" \u{200B}"))
    }

    func testCredentialAcceptsThePrettyPrintedFile() throws {
        let workspace = "6f9619ff-8b86-4011-b42d-00cf4fc964ff", id = "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        let token = SyncCrypto.b64(Data(repeating: 9, count: 32))
        let canonical = #"{"device":"\#(id)","token":"\#(token)","workspace":"\#(workspace)"}"#
        let pretty = "\n{\n  \"workspace\": \"\(workspace)\",\n  \"token\" : \"\(token)\",\n  \"device\": \"\(id)\"\n}\n"
        for text in [canonical, pretty] {
            let credential = try XCTUnwrap(DeviceSyncInput.credential(text), text)
            XCTAssertEqual(credential.workspace, workspace)
            XCTAssertEqual(credential.device, id)
            XCTAssertEqual(credential.token, Data(repeating: 9, count: 32))
        }
        XCTAssertNil(DeviceSyncInput.credential(String(pretty.dropLast(5))))
        XCTAssertNil(DeviceSyncInput.credential(canonical.replacingOccurrences(of: token, with: "short")))
        XCTAssertNil(DeviceSyncInput.credential(canonical.replacingOccurrences(of: "}", with: #","role":"core"}"#)))
        XCTAssertNil(DeviceSyncInput.credential("first-device.json"))
    }

    func testFirstDeviceCommand() {
        XCTAssertEqual(
            DeviceSyncInput.firstDeviceCommand(group: "g", signing: "s", agreement: "a"),
            "vibebar-relay-admin add-v2-first-device --workspace g --signing-public-key s --agreement-public-key a --output first-device.json"
        )
        XCTAssertTrue(DeviceSyncInput.firstDeviceCommand(group: nil, signing: "s", agreement: "a").contains("<workspace id>"))
    }

    // MARK: Usage filter

    func testUsageFilterAppearsOnlyWithMoreThanOneDevice() {
        XCTAssertFalse(UsageDeviceFilter().isVisible)
        let alone = UsageDeviceFilter(devices: devices(device("a", "A", local: true)))
        XCTAssertFalse(alone.isVisible)
        XCTAssertEqual(alone.valid(.local), .all, "a hidden filter must not go on filtering")
        XCTAssertTrue(UsageDeviceFilter(devices: devices(device("a", "A", local: true), device("b", "B"))).isVisible)
    }

    func testUsageFilterSelection() {
        let filter = UsageDeviceFilter(devices: devices(device("a", "A", local: true), device("b", "B"), device("c", "C")))
        XCTAssertEqual(filter.devices.map(filter.selection(for:)), [.local, .devices(["b"]), .devices(["c"])])
        XCTAssertEqual(filter.title(for: .devices(["b"])), "B")
        XCTAssertEqual(filter.title(for: .local), "A")
        XCTAssertEqual(filter.valid(.devices(["b"])), .devices(["b"]))
        XCTAssertEqual(filter.valid(.devices(["gone"])), .all)
        XCTAssertEqual(filter.rowNames(in: .all), ["a": "A", "b": "B", "c": "C"])
        XCTAssertEqual(filter.rowNames(in: .devices(["b", "c"])), ["b": "B", "c": "C"])
        XCTAssertTrue(filter.rowNames(in: .local).isEmpty, "one device in view needs no names")
        XCTAssertTrue(filter.rowNames(in: .devices(["b"])).isEmpty)
    }
}
