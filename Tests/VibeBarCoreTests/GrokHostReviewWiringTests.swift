import XCTest

// SwiftPM's Core test target cannot instantiate Workbench SwiftUI views.
final class GrokHostReviewWiringTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let paths = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent("Sources"),
                                                                 includingPropertiesForKeys: nil))
        for case let url as URL in paths where url.lastPathComponent == name {
            return try String(contentsOf: url, encoding: .utf8)
        }
        throw CocoaError(.fileNoSuchFile)
    }

    func testHostPartialTranscriptWiresTheRawBannerAndExport() throws {
        XCTAssertTrue(try source("SessionManagerModel.swift").contains("root.truncated"))
        XCTAssertTrue(try source("TranscriptView.swift").contains("if truncation.canLoadAll"))
        XCTAssertTrue(try source("SessionMarkdownExporter.swift").contains("truncation.canLoadAll"))
    }

    func testMenusUsePreparedDeletionStateAndHostCopy() throws {
        let list = try source("SessionListView.swift")
        let conversation = try source("SessionConversationView.swift")
        XCTAssertFalse(list.contains("model.isDeletable"))
        XCTAssertFalse(conversation.contains("manager.isDeletable"))
        XCTAssertTrue(conversation.contains("ClaudeSubagentFiles.isSubagentSummary"))
        XCTAssertTrue(conversation.contains("readOnlySource"))
    }

    func testConversationHeaderUsesPreparedStateForOpenedChildren() throws {
        XCTAssertTrue(try source("SessionConversationView.swift").contains("controller.conversationCanDelete"))
        XCTAssertTrue(try source("SessionPageModels.swift").contains("conversationCanDelete = summary.map"))
    }

    func testWrappedAdapterMetadataDocumentationIsAttachedToMetadata() throws {
        let source = try source("SessionIndexingBounds.swift")
        let documentation = try XCTUnwrap(source.range(of: "The kit's metadata"))
        XCTAssertTrue(source[documentation.upperBound...].split(separator: "\\n")
            .first { $0.contains("func ") }?.contains("func extractMetadata") == true)
    }
    func testMigrationSelectionUsesIndexedPath() throws {
        XCTAssertTrue(try source("SessionManagerModel.swift").contains("reconcileReplacedSelection"))
    }
}
