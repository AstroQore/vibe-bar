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
        XCTAssertEqual(linked.blocked["example"], .invalidContent)
        try FileManager.default.removeItem(at: item)
        try Data(count: SyncLibraryArchive.limit + 1).write(to: item)
        let oversized = try await skills.libraryInventory(excluding: [])
        XCTAssertEqual(oversized.blocked["example"], .tooLarge)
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
