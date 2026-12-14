import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncLibrarySettingsTests: XCTestCase {
    func testUpgradeRetainsSyncPreferencesFromBeforeLegacyHistorySwitch() throws {
        let data = Data("""
        {
            "updateChannel": "dev",
            "deviceSync": {
                "syncUsage": true, "syncQuota": false, "syncSessions": true,
                "shareTranscripts": true, "prepushTranscripts": true,
                "excludedDirectories": ["~/private"], "excludedCostDevices": [],
                "additionalRanges": {},
                "library": {"skills": true, "instructions": true, "settings": true}
            }
        }
        """.utf8)
        var settings = try JSONDecoder().decode(AppSettings.self, from: data)
        let expected = DeviceSyncPreferences(
            excludedDirectories: ["~/private"], syncQuota: false,
            shareTranscripts: true, prepushTranscripts: true,
            library: .init(skills: true, instructions: true, settings: true)
        )
        XCTAssertEqual(settings.deviceSync, expected)
        settings.updateChannel = .main
        let saved = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: saved).deviceSync, expected)
    }

    func testRepeatedBooleanValuesMakeDistinctForwardVersions() {
        let first = SyncLibraryValue(Data("true".utf8), setting: true)
        let second = SyncLibraryValue(Data("false".utf8), base: first.version.hash, setting: true)
        let last = SyncLibraryValue(first.content, base: second.version.hash, setting: true)
        XCTAssertNotEqual(first.version.hash, last.version.hash)
        var lineage = SyncLibraryLineage()
        for value in [first, second, last] { lineage.observe(value.version) }
        XCTAssertEqual(lineage.relation(local: first.version.hash, remote: last.version.hash), .remoteAhead)
        let record = SyncLibraryRecords.settings([.menuBarTextEnabled: last])
        XCTAssertEqual(SyncLibraryRecords([record]).values[.setting(.menuBarTextEnabled)], last)
    }

    func testLockedCompareAndSwapPreservesUnrelatedAndUnknownKeys() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = root.appendingPathComponent(".vibebar", isDirectory: true)
        let file = directory.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data(#"{"menuBarTextEnabled":true,"futureField":{"count":8},"mockEnabled":true}"#.utf8).write(to: file)
        let settings = SyncLibrarySettings(homeDirectory: root.path)
        let initial = try settings.read()
        XCTAssertEqual(Set(initial.keys), Set(DeviceSyncLibrarySetting.allCases))
        for (key, raw) in initial {
            XCTAssertEqual(key.libraryValue(raw)?.identifier, String(decoding: raw, as: UTF8.self))
        }
        for basis in MenuBarColorBasis.allCases {
            XCTAssertEqual(DeviceSyncLibrarySetting.menuBarColorBasis.libraryValue(Data(basis.rawValue.utf8)), .menuBarColorBasis(basis))
        }
        let previous = try XCTUnwrap(initial[.menuBarTextEnabled])
        let after = Data("false".utf8)
        try settings.apply(.menuBarTextEnabled, content: after, expected: SyncLibraryArchive.digest(previous))
        XCTAssertEqual(try settings.read()[.menuBarTextEnabled], after)
        let contents = try XCTUnwrap(SettingsDocument.read(from: file))
        XCTAssertEqual((contents["futureField"] as? [String: Int])?["count"], 8)
        XCTAssertEqual(contents["mockEnabled"] as? Bool, true)
        XCTAssertThrowsError(try settings.apply(.menuBarTextEnabled, content: previous, expected: nil))
        XCTAssertThrowsError(try settings.apply(.language, content: Data("bogus".utf8), expected: nil))
        try settings.apply(.menuBarTextEnabled, content: previous, expected: SyncLibraryArchive.digest(after))
        XCTAssertEqual(try settings.read(), initial)
    }
}
