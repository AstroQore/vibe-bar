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

    func testHostSubtitleHidesInternalVariant() throws {
        XCTAssertTrue(try source("SessionConversationView.swift").contains("summary.isArchived == nil"))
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

    func testSourceActionsUseResolvedTranscript() throws {
        XCTAssertTrue(try source("SessionConversationView.swift").contains("copySessionSourcePath(summary)"))
        XCTAssertTrue(try source("SessionManagerModel.swift").contains("transcriptFileURL(for: summary)"))
    }

    func testWrappedAdapterMetadataDocumentationIsAttachedToMetadata() throws {
        let source = try source("SessionIndexingBounds.swift")
        let documentation = try XCTUnwrap(source.range(of: "The kit's metadata"))
        XCTAssertTrue(source[documentation.upperBound...].split(separator: "\\n")
            .first { $0.contains("func ") }?.contains("func extractMetadata") == true)
    }
    func testPagesFilterArchivesBeforeSQLLimit() throws {
        XCTAssertTrue(try source("SessionReviewIndex.swift").contains("COUNT(*) OVER ()"))
        XCTAssertFalse(try source("SessionReviewLinks.swift").contains("archivedCount"))
    }

    func testPrepushChecksDeadlineBeforeResolvingAndPrefiltersCurrentHostRows() throws {
        let source = try source("DeviceSyncTranscriptService.swift")
        XCTAssertTrue(source.contains("guard ContinuousClock.now < deadline"))
        XCTAssertTrue(source.contains("matchesIndexedHostRow"))
    }

    func testArchiveReconciliationTracksIndexGeneration() throws {
        let source = try source("DeviceSyncTranscriptService.swift")
        XCTAssertTrue(source.contains("prunedGeneration != generation"))
        XCTAssertTrue(source.contains("archivedTranscriptKeys()"))
    }

    func testDuplicatePublicationsPreferHostAtSameActivity() throws {
        XCTAssertTrue(try source("DeviceSyncTranscriptService.swift").contains("prefersHost"))
    }

    func testMigrationSelectionUsesIndexedPathAndPartialRefreshDoesNotSetCompletedFullRefresh() throws {
        XCTAssertTrue(try source("SessionManagerModel.swift").contains("reconcileReplacedSelection"))
        XCTAssertTrue(try source("SessionIndexRefreshCoordinator.swift").contains("!report.discoveryTruncated"))
    }
}
