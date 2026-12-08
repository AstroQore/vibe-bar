import Foundation
import VibeBarCore

/// Reproducible screenshots of device sync, gated by the synthetic home:
/// `VIBEBAR_DEMO_DEVICE_SYNC=<scenario>` gives the app an invented state, and
/// Settings › Device Sync opens the sheet that state belongs to.
@MainActor
enum DeviceSyncDemo {
    private enum Scenario: String {
        case none
        // In a group; the second line is one state of this Mac each.
        case members
        case offline, keys, removed, identity, conflict, incomplete
        // Part way in, without a sheet.
        case joining, recovering
        // Sheets.
        case join, number, joined, invite, approve, key, relay, recover, choose
    }

    private static let scenario: Scenario = {
        guard DemoMode.isEnabled else { return .none }
        return ProcessInfo.processInfo.environment["VIBEBAR_DEMO_DEVICE_SYNC"].flatMap(Scenario.init) ?? .none
    }()

    static var startsAtRelay: Bool { scenario == .relay }

    private static var didTakeSheet = false

    static func takeSheet() -> DeviceSyncFlow? {
        guard !didTakeSheet else { return nil }
        didTakeSheet = true
        switch scenario {
        case .join, .number, .joined: return .join
        case .invite, .approve: return .add
        case .key, .relay: return .first
        case .recover, .choose: return .recover
        case .none, .members, .offline, .keys, .removed, .identity, .conflict, .incomplete, .joining, .recovering:
            return nil
        }
    }

    static var presentation: DeviceSyncPresentation? {
        var state = DeviceSyncPresentation()
        switch scenario {
        case .none: return nil
        case .join, .recover: return state
        case .members, .joined: state = members(.current)
        case .offline: state = members(.relayUnreachable)
        case .removed: state = members(.revoked)
        case .identity: state = members(.identityInUse)
        case .conflict: state = members(.conflict)
        case .incomplete: state = members(.incomplete)
        case .keys: state.status = SyncDeviceSnapshot(local: .keysUnavailable)
        case .recovering: state.status = SyncDeviceSnapshot(local: .unknown)
        case .joining, .number:
            state.verification = "042917"
            if scenario == .number { state.operation = .awaitingApproval }
        case .invite, .approve:
            state = members(.current)
            state.invitation = "VB2-" + String(repeating: "0G2T9QK4M7XA", count: 16)
            state.operation = .awaitingJoiner
            if scenario == .approve {
                state.joinRequest = SyncPairingRequest(name: "New MacBook", kind: .full, check: "042917")
                state.operation = nil
            }
        case .key, .relay:
            state.bootstrap = DeviceSyncBootstrapInfo(
                signingPublicKey: "B" + String(repeating: "Ex4mPl3-", count: 10) + "sign00",
                agreementPublicKey: "B" + String(repeating: "Ex4mPl3-", count: 10) + "agre00",
                recoveryCode: Array(repeating: ["EXAM", "P1E0", "KEY0"], count: 5).flatMap { $0 }.prefix(14).joined(separator: "-")
            )
        case .choose:
            state.recoveryDevices = [id(2): .full, id(3): .full, id(4): .source]
        }
        return state
    }

    private static func id(_ number: Int) -> String { "a\(number)c4e8d0-0000-4000-8000-00000000000\(number)" }

    private static func members(_ local: SyncDeviceState) -> DeviceSyncPresentation {
        let now = Int64(Date().timeIntervalSince1970)
        let details = [
            SyncDeviceInfo(id: id(1), name: "Studio Mac", platform: "macos", version: "1.11.0", at: now - 130,
                           isLocal: true, state: local),
            SyncDeviceInfo(id: id(2), name: "Travel MacBook", platform: "macos", version: "1.11.0", at: now - 3 * 3600,
                           isLocal: false, state: .asleep),
            SyncDeviceInfo(id: id(3), name: "Office Mac mini", platform: "macos", version: "1.11.0", at: now - 40,
                           isLocal: false, state: .current),
            SyncDeviceInfo(id: id(4), name: "Build Server", platform: "linux", version: "1.11.0", at: now - 600,
                           isLocal: false, state: .incomplete),
            SyncDeviceInfo(id: id(5), name: "Old MacBook Air", platform: "macos", version: "1.10.6", at: now - 5 * 86_400,
                           isLocal: false, state: .stale),
            SyncDeviceInfo(id: id(6), name: "Loaner iMac", platform: "macos", version: "1.10.6", at: now - 40 * 86_400,
                           isLocal: false, state: .revoked),
        ]
        let totals: [(String, [Double])] = [
            (id(1), [18.42, 96.1, 361.3]), (id(2), [0, 41.8, 188.0]), (id(3), [6.05, 52.4, 240.9]),
            (id(4), [2.31, 17.7, 64.2]), (id(5), [0, 0, 9.6]), (id(6), [0, 0, 21.4]),
        ]
        var state = DeviceSyncPresentation(
            status: SyncDeviceSnapshot(
                local: local,
                devices: Dictionary(uniqueKeysWithValues: details.map { ($0.id, $0.state) }),
                details: details
            ),
            usage: Dictionary(uniqueKeysWithValues: totals.map { id, cost in
                (id, DeviceUsageTotals(today: metrics(cost[0]), last7Days: metrics(cost[1]), last30Days: metrics(cost[2])))
            }),
            preferences: DeviceSyncPreferences(
                excludedDirectories: [RealHomeDirectory.path + "/Code/private-notes", "/Volumes/Work/clients"],
                excludedCostDevices: [id(6)]
            )
        )
        if local == .identityInUse || local == .revoked { state.usage = [:] }
        return state
    }

    private static func metrics(_ dollars: Double) -> UsageSummaryMetrics {
        let tokens = Int64(dollars * 930_000)
        return UsageSummaryMetrics(
            requests: Int(dollars * 6), unpricedRequests: 0, costMicros: Int64(dollars * 1_000_000),
            freshInput: tokens / 20, output: tokens / 25, cacheRead: tokens * 5 / 6, cacheCreation: tokens / 12
        )
    }
}
