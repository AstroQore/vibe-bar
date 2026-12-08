import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncLibraryInstructionsTests: XCTestCase {
    func testNonOverlappingEditsMergeAndKeepPrivateBytesByHeading() throws {
        let base = "# A\nold a\n# B\nold b\n"
        let privateText = "<!-- vibebar:local-only -->\r\nprivate é\r\n<!-- /vibebar:local-only -->\r\n"
        let local = try SyncLibraryInstructions("# A\nlocal a\n" + privateText + "# B\nold b\n")
        XCTAssertEqual(local.shared, "# A\nlocal a\n# B\nold b\n")
        let remote = "# A\nold a\n# B\nremote b\n"
        let merge = SyncLibraryInstructions.merge(base: base, local: local.shared, remote: remote)
        XCTAssertTrue(merge.conflicts.isEmpty)
        XCTAssertEqual(local.insertingPrivateBlocks(into: try merge.text()),
                       "# A\nlocal a\n" + privateText + "# B\nremote b\n")
    }

    func testOverlappingEditsRequireASectionChoice() throws {
        let base = "# A\nbase\n# B\nother\n"
        let local = "# A\nlocal\n# B\nother\n"
        let remote = "# A\nremote\n# B\nchanged\n"
        let merge = SyncLibraryInstructions.merge(base: base, local: local, remote: remote)
        let conflict = try XCTUnwrap(merge.conflicts.first)
        XCTAssertEqual(merge.conflicts.count, 1)
        XCTAssertEqual(conflict.title, "A")
        XCTAssertThrowsError(try merge.text())
        XCTAssertEqual(try merge.text(choices: [conflict.id: .local]), "# A\nlocal\n# B\nchanged\n")
        XCTAssertEqual(try merge.text(choices: [conflict.id: .remote]), remote)
    }

    func testInstructionFileSymlinkIsRejectedWithoutTouchingItsTarget() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let canonical = home.appendingPathComponent(".agents/AGENTS.md")
        let target = home.appendingPathComponent(".codex/AGENTS.md")
        for path in [canonical, target] {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: canonical, withDestinationURL: target)
        let library = try AgentLibraryService(homeDirectory: home)
        do {
            _ = try await library.writeLibraryInstructions("incoming", expectedRevision: "missing")
            XCTFail("A symlinked canonical file was accepted")
        } catch AgentLibraryError.unsafePath { }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "untouched")
    }

    func testHeadingParsingAndMalformedPrivateMarkers() throws {
        let text = "Setext\n======\n```md\n# Fenced\n```\n## Child\n"
        XCTAssertEqual(SyncLibraryInstructions.sections(text).compactMap(\.title), ["Setext", "Child"])
        XCTAssertThrowsError(try SyncLibraryInstructions("prefix <!-- vibebar:local-only --> unclosed"))
        XCTAssertThrowsError(try SyncLibraryInstructions("prefix <!-- /vibebar:local-only -->"))
        let inline = try SyncLibraryInstructions("a<!-- vibebar:local-only -->!<!-- /vibebar:local-only -->b")
        XCTAssertEqual(inline.shared, "ab")
        XCTAssertEqual(inline.insertingPrivateBlocks(into: "ab"), "a<!-- vibebar:local-only -->!<!-- /vibebar:local-only -->b")
    }
}
