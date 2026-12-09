import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncLibrarySkillsTests: XCTestCase {
    func testInstallUpdateAndBackupWithinTemporaryHome() async throws {
        let home = try temporaryHome()
        let skills = SkillsService(homeDirectory: home.path)
        let original = try archive("One")
        let initial = try await skills.applyLibrarySkill("example", content: original, expected: nil,
                                                        defaultApps: [], syncMethod: .auto)
        XCTAssertNil(initial)
        let location = home.appendingPathComponent(".agents/skills/example")
        XCTAssertEqual(try Data(contentsOf: location.appendingPathComponent("SKILL.md")), Data("One".utf8))
        let second = try archive("Two")
        let backup = try await skills.applyLibrarySkill("example", content: second, expected: SyncLibraryArchive.digest(original),
                                                        defaultApps: [], syncMethod: .auto)
        let backupContent = try await skills.libraryBackupContent(XCTUnwrap(backup), name: "example")
        XCTAssertEqual(backupContent, original)
        let inventory = try await skills.libraryInventory(excluding: [])
        XCTAssertEqual(inventory.contents["example"]?.content, second)
        let mode = try FileManager.default.attributesOfItem(atPath: location.appendingPathComponent("run").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
        let unchanged = try await skills.applyLibrarySkill("example", content: second, expected: SyncLibraryArchive.digest(original),
                                                          defaultApps: [], syncMethod: .auto)
        XCTAssertNil(unchanged)
    }

    func testSymlinkAndOversizeAreBlocked() async throws {
        let home = try temporaryHome()
        let location = home.appendingPathComponent(".agents/skills/example")
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let readme = location.appendingPathComponent("SKILL.md")
        try Data("Example".utf8).write(to: readme)
        let item = location.appendingPathComponent("item")
        try FileManager.default.createSymbolicLink(at: item, withDestinationURL: readme)
        let skills = SkillsService(homeDirectory: home.path)
        let linked = try await skills.libraryInventory(excluding: [])
        XCTAssertEqual(linked.notices["example"], .symbolicLink(path: "item"))
        XCTAssertNil(linked.blocked["example"])
        let alias = location.deletingLastPathComponent().appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: location)
        let linkedSource = try await skills.libraryInventory(excluding: [])
        XCTAssertEqual(linkedSource.notices["alias"], .linkedSource)
        try FileManager.default.removeItem(at: item)
        try Data(count: SyncLibraryArchive.limit + 1).write(to: item)
        let oversized = try await skills.libraryInventory(excluding: [])
        XCTAssertEqual(oversized.blocked["example"], .tooLarge)
    }

    func testEnvironmentLinksAndDirectoriesStayLocalAcrossUpdate() async throws {
        let home = try temporaryHome()
        let engine = SkillSyncEngine(homeDirectory: home.path)
        let skills = SkillsService(homeDirectory: home.path)
        let original = try archive("Before")
        _ = try await skills.applyLibrarySkill("example", content: original, expected: nil,
                                               defaultApps: [.codex], syncMethod: .copy)
        let source = engine.sourceDirectory(for: "example")
        let projection = engine.destination(for: "example", app: .codex)
        let outside = home.appendingPathComponent("environment")
        try Data("outside".utf8).write(to: outside)
        for (directory, marker) in [(source, "source"), (projection, "projection")] {
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(".venv"), withDestinationURL: outside)
            let cache = directory.appendingPathComponent("tools/node_modules")
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try Data(marker.utf8).write(to: cache.appendingPathComponent("local"))
        }
        let inventory = try await skills.libraryInventory(excluding: [])
        let portable = try XCTUnwrap(inventory.contents["example"])
        XCTAssertEqual(try SyncLibraryArchive.decode(portable.content).map(\.path), ["SKILL.md", "run"])
        let updated = try archive("After")
        _ = try await skills.applyLibrarySkill("example", content: updated, expected: portable.version.hash,
                                               defaultApps: [], syncMethod: .auto)
        for (directory, marker) in [(source, "source"), (projection, "projection")] {
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8), "After")
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("tools/node_modules/local"), encoding: .utf8), marker)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: directory.appendingPathComponent(".venv").path),
                           outside.path)
        }
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
        let after = try await skills.libraryInventory(excluding: [])
        XCTAssertEqual(after.contents["example"]?.content, updated)
    }

    private func archive(_ text: String) throws -> Data {
        try SyncLibraryArchive.encode([.init("SKILL.md", Data(text.utf8)), .init("run", Data([0, 255]), executable: true)])
    }

    private func temporaryHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
}
