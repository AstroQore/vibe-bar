import XCTest
@testable import VibeBarCore

/// `SessionTrasher` keeps every `SessionDeleter` check and only changes the
/// last step. The Trash itself is injected: these tests move files into a
/// temporary folder and never touch the real Trash or the real home.
final class SessionTrasherTests: XCTestCase {
    private var home: URL!
    private var fakeTrash: URL!
    private let sessionID = "11111111-2222-4333-8444-555555555555"

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-trash-\(UUID().uuidString)", isDirectory: true)
        home = base.appendingPathComponent("home", isDirectory: true)
        fakeTrash = base.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home.deletingLastPathComponent())
    }

    private var registry: SessionProviderRegistry { SessionProviderRegistry.standard(homeDirectory: home.path) }

    /// A Claude Code session with its companion folder (subagents, tool results).
    private func writeClaudeSession() throws -> SessionSummary {
        let file = home.appendingPathComponent(".claude/projects/-Users-example-demo/\(sessionID).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = "{\"type\":\"user\",\"uuid\":\"u1\",\"sessionId\":\"\(sessionID)\",\"cwd\":\"/Users/example/demo\","
            + "\"timestamp\":\"2026-01-02T03:04:05.000Z\",\"message\":{\"role\":\"user\",\"content\":\"hello\"}}\n"
        try Data(line.utf8).write(to: file)
        let companion = file.deletingPathExtension().appendingPathComponent("subagents/agent-a.jsonl")
        try FileManager.default.createDirectory(at: companion.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: companion)
        return try ClaudeSessionAdapter().extractMetadata(fileURL: file)
    }

    private final class Recorder: @unchecked Sendable {
        var moved: [String] = []
    }

    private func trasher(_ recorder: Recorder, failWith error: Error? = nil) -> SessionTrasher {
        let trash = fakeTrash!
        return SessionTrasher(homeDirectory: home.path) { url in
            if let error { throw error }
            recorder.moved.append(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
        }
    }

    func testTheSessionAndItsCompanionFolderGoToTheTrashLogLast() throws {
        let summary = try writeClaudeSession()
        let recorder = Recorder()
        let outcomes = trasher(recorder).trash([summary], registry: registry)

        XCTAssertEqual(outcomes.map(\.outcome.success), [true])
        XCTAssertEqual(outcomes.map(\.trashUnavailable), [false])
        XCTAssertEqual(recorder.moved, [sessionID, sessionID + ".jsonl"], "companion first, validated log last")
        XCTAssertFalse(FileManager.default.fileExists(atPath: summary.sourcePath))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fakeTrash.path).count, 2,
                       "both are recoverable from the Trash")
    }

    func testAnUnavailableTrashIsReportedAndNothingIsDeleted() throws {
        let summary = try writeClaudeSession()
        let recorder = Recorder()
        let unsupported = NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        let outcomes = trasher(recorder, failWith: unsupported).trash([summary], registry: registry)

        XCTAssertEqual(outcomes.map(\.outcome.success), [false])
        XCTAssertEqual(outcomes.map(\.trashUnavailable), [true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: summary.sourcePath), "no silent permanent delete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: URL(fileURLWithPath: summary.sourcePath).deletingPathExtension().path))
    }

    func testAnOrdinaryFailureIsNotMistakenForAMissingTrash() throws {
        let summary = try writeClaudeSession()
        let denied = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        let outcome = try XCTUnwrap(trasher(Recorder(), failWith: denied).trash([summary], registry: registry).first)
        XCTAssertFalse(outcome.outcome.success)
        XCTAssertFalse(outcome.trashUnavailable)
        XCTAssertEqual(outcome.outcome.failureReason, .removalFailed(sessionID))
    }

    func testASymlinkedSessionIsRefused() throws {
        let summary = try writeClaudeSession()
        let aside = URL(fileURLWithPath: summary.sourcePath).deletingLastPathComponent().appendingPathComponent("aside.bak")
        try FileManager.default.moveItem(atPath: summary.sourcePath, toPath: aside.path)
        try FileManager.default.createSymbolicLink(atPath: summary.sourcePath, withDestinationPath: aside.path)
        let recorder = Recorder()
        let outcome = try XCTUnwrap(trasher(recorder).trash([summary], registry: registry).first)
        XCTAssertEqual(outcome.outcome.failureReason, .symlinkedTarget)
        XCTAssertEqual(recorder.moved, [])
    }

    func testAStaleSummaryIsRefused() throws {
        let summary = try writeClaudeSession()
        let stale = SessionSummary(provider: .claude, sessionID: "99999999-2222-4333-8444-555555555555",
                                   sourcePath: summary.sourcePath)
        let recorder = Recorder()
        let outcome = try XCTUnwrap(trasher(recorder).trash([stale], registry: registry).first)
        XCTAssertEqual(outcome.outcome.failureReason, .sessionIDMismatch)
        XCTAssertEqual(recorder.moved, [])
    }

    func testAPathOutsideTheProviderRootIsRefused() throws {
        let file = home.appendingPathComponent("elsewhere/\(sessionID).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"user\",\"sessionId\":\"\(sessionID)\",\"message\":{\"role\":\"user\",\"content\":\"x\"}}\n".utf8)
            .write(to: file)
        let summary = SessionSummary(provider: .claude, sessionID: sessionID, sourcePath: file.path)
        let outcome = try XCTUnwrap(trasher(Recorder()).trash([summary], registry: registry).first)
        XCTAssertEqual(outcome.outcome.failureReason, .pathEscapesProviderRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAReadOnlyProviderIsRefused() throws {
        let summary = SessionSummary(provider: .cursor, sessionID: "c", sourcePath: home.appendingPathComponent(".cursor/chats/x/store.db").path)
        let outcome = try XCTUnwrap(trasher(Recorder()).trash([summary], registry: registry).first)
        XCTAssertEqual(outcome.outcome.failureReason, .providerIsReadOnly(.cursor))
    }

    func testTrashUnavailableRecognisesWrappedErrors() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                              userInfo: [NSUnderlyingErrorKey: posix])
        XCTAssertTrue(SessionTrasher.isTrashUnavailable(wrapped))
        XCTAssertFalse(SessionTrasher.isTrashUnavailable(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)))
    }
}

extension SessionTrasherTests {
    /// After the Trash refused some files, a Codex session goes to the
    /// permanent-delete offer only if every Auto Review it still has on disk
    /// is one of those files. A sibling review kept for another reason keeps
    /// the session (and its retried review) out, so nothing is orphaned.
    func testPermanentFollowUpNeverOrphansAReview() {
        let prefix = CodexSessionAdapter.autoReviewVariantPrefix
        func row(_ id: String, _ variant: String? = nil) -> SessionSummary {
            SessionSummary(provider: .codex, sessionID: id, providerVariant: variant,
                           sourcePath: "/Users/example/.codex/sessions/\(id).jsonl")
        }
        let blocked = row("p-blocked"), clear = row("p-clear"), lone = row("lone"), fine = row("fine")
        let noTrash = row("r-no-trash", prefix + "p-blocked")
        let linked = row("r-symlink", prefix + "p-blocked")
        let clearReview = row("r-clear", prefix + "p-clear")
        let plan = SessionDeletionCascade.Plan(
            selected: [blocked, clear, lone, fine],
            reviews: [noTrash, linked, clearReview]
        )
        let outcomes: [SessionDeleteOutcome] = [
            .failed(noTrash, .removalFailed("r-no-trash.jsonl")),
            .failed(linked, .symlinkedTarget),
            .failed(clearReview, .removalFailed("r-clear.jsonl")),
            .failed(blocked, .symlinkedTarget),
            .failed(clear, .removalFailed("r-clear.jsonl")),
            .failed(lone, .removalFailed("lone.jsonl")),
            .succeeded(fine)
        ]
        let followUp = SessionDeletionCascade.permanentFollowUp(
            after: plan, outcomes: outcomes, trashUnavailable: [noTrash.id, clearReview.id, lone.id]
        )
        XCTAssertEqual(followUp?.selected.map(\.sessionID), ["p-clear", "lone"])
        XCTAssertEqual(followUp?.reviews.map(\.sessionID), ["r-clear"],
                       "the review whose sibling stays is held back with its session")

        let onlyStuck = SessionDeletionCascade.permanentFollowUp(
            after: SessionDeletionCascade.Plan(selected: [blocked], reviews: [noTrash, linked]),
            outcomes: Array(outcomes.prefix(2)) + [.failed(blocked, .symlinkedTarget)],
            trashUnavailable: [noTrash.id]
        )
        XCTAssertNil(onlyStuck, "nothing to offer when every candidate would orphan a review")
    }
}

