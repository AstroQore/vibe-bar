import CryptoKit
import Foundation
import XCTest
@testable import VibeBarCore

/// Roster roles read from grants alone, and the tag the device list shows
/// for them. Synthetic keys and ids; no relay, no environment.
final class DeviceSyncRoleTests: XCTestCase {
    private let collections: Set<String> = [
        SyncCollection.device, SyncCollection.usage, SyncCollection.quota, SyncCollection.quotaForecast,
        SyncCollection.session, SyncCollection.transcript, SyncCollection.request, SyncCollection.library,
        SyncCollection.usageSummary
    ]

    private func entry(_ kind: String, _ grants: [String: SyncGrant]) throws -> SyncRoster.Device {
        func point() -> SyncJSON {
            .string(SyncCrypto.b64(P256.KeyAgreement.PrivateKey().publicKey.x963Representation))
        }
        var wireGrants: [SyncJSONKey: SyncJSON] = [:]
        for (collection, grant) in grants { wireGrants[SyncJSONKey(collection)] = .string(grant.rawValue) }
        return try SyncRoster.Device(.object([
            "id": .string(UUID().uuidString.lowercased()),
            "kind": .string(kind),
            "status": .string("active"),
            "signing": point(),
            "agreement": point(),
            "grants": .object(wireGrants)
        ]), collections: collections)
    }

    func testFullDeviceIsFull() throws {
        let device = try entry("full", Dictionary(uniqueKeysWithValues: collections.map { ($0, SyncGrant.readWrite) }))
        XCTAssertEqual(device.role, .full)
        XCTAssertFalse(device.isWriter)
        XCTAssertFalse(device.isViewer)
    }

    func testWriterSendsUsageAndReadsNothing() throws {
        let device = try entry("source", [SyncCollection.device: .write, SyncCollection.usage: .write])
        XCTAssertTrue(device.isWriter)
        XCTAssertFalse(device.isViewer)
        XCTAssertEqual(device.role, .writer)
        let usageOnly = try entry("source", [SyncCollection.usage: .write])
        XCTAssertEqual(usageOnly.role, .writer)
    }

    func testViewerReadsAndWritesOnlyItsOwnRecords() throws {
        let device = try entry("source", SyncJoinRole.viewerGrants)
        XCTAssertTrue(device.isViewer)
        XCTAssertFalse(device.isWriter)
        XCTAssertEqual(device.role, .viewer)
        XCTAssertTrue(device.reads(SyncCollection.usageSummary))
        XCTAssertFalse(device.writes(SyncCollection.usageSummary))
    }

    func testOtherSourceGrantsArePlainSources() throws {
        // Writes usage but also reads something: not write-only.
        let reading = try entry("source", [SyncCollection.device: .write, SyncCollection.usage: .write, SyncCollection.quota: .read])
        XCTAssertFalse(reading.isWriter)
        XCTAssertEqual(reading.role, .source)
        // Reads presence but also writes usage: not a viewer either.
        let both = try entry("source", [SyncCollection.device: .readWrite, SyncCollection.usage: .write])
        XCTAssertFalse(both.isViewer)
        XCTAssertFalse(both.isWriter)
        XCTAssertEqual(both.role, .source)
        // Writes no usage at all.
        let presenceOnly = try entry("source", [SyncCollection.device: .write])
        XCTAssertFalse(presenceOnly.isWriter)
        XCTAssertEqual(presenceOnly.role, .source)
    }

    func testDeviceListTagsOnlyWritersAndViewers() {
        let roles: [SyncDeviceRole?] = [.full, .writer, .viewer, .source, nil]
        let details = roles.enumerated().map { index, role in
            SyncDeviceInfo(id: "00000000-0000-4000-8000-00000000000\(index)", name: "Device \(index)", platform: "linux",
                           version: "1.0", at: 1_900_000_000, isLocal: false, state: .current, role: role)
        }
        let rows = DeviceSyncDevice.list(SyncDeviceSnapshot(local: .current, details: details))
        func label(_ index: Int) -> String? { rows.first { $0.id == details[index].id }?.roleLabel }
        XCTAssertNil(label(0))
        XCTAssertEqual(label(1), L10n.Settings.DeviceSync.Role.writer)
        XCTAssertEqual(label(2), L10n.Settings.DeviceSync.Role.viewer)
        XCTAssertNil(label(3))
        XCTAssertNil(label(4))
    }
}
