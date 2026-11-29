import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore

/// `SessionProjectScope`: each harness's own signal, the app-owned scratch
/// folders, and the look-alike paths that must stay projects.
final class SessionProjectScopeTests: XCTestCase {
    private let home = "/Users/example"

    private func summary(
        _ provider: SessionProvider,
        id: String = "s1",
        variant: String? = nil,
        dir: String?
    ) -> SessionSummary {
        SessionSummary(provider: provider, sessionID: id, providerVariant: variant, projectDir: dir, sourcePath: "/Users/example/log-\(id)")
    }

    private func placement(_ summary: SessionSummary, _ signals: SessionProjectlessSignals? = nil) -> SessionProjectPlacement {
        SessionProjectScope.placement(for: summary, signals: signals ?? .defaults(homeDirectory: home))
    }

    // MARK: Codex

    func testCodexDefaultRootIsProjectless() {
        XCTAssertEqual(placement(summary(.codex, dir: "/Users/example/Documents/Codex/2026-06-06/fix-the-build")), .projectless)
        // Codex may hand the chat a deeper cwd inside its folder.
        XCTAssertEqual(placement(summary(.codex, dir: "/Users/example/Documents/Codex/2026-06-06/fix-the-build/work")), .projectless)
    }

    func testCodexRootItselfAndUndatedFoldersAreProjects() {
        XCTAssertEqual(placement(summary(.codex, dir: "/Users/example/Documents/Codex")), .project("/Users/example/Documents/Codex"))
        XCTAssertEqual(
            placement(summary(.codex, dir: "/Users/example/Documents/Codex/notes/app")),
            .project("/Users/example/Documents/Codex/notes/app")
        )
        // The date folder alone, with no chat folder under it.
        XCTAssertEqual(
            placement(summary(.codex, dir: "/Users/example/Documents/Codex/2026-06-06")),
            .project("/Users/example/Documents/Codex/2026-06-06")
        )
    }

    func testACodexLookalikeElsewhereStaysAProject() {
        let path = "/Users/example/code/Codex/2026-01-01/app"
        XCTAssertEqual(placement(summary(.codex, dir: path)), .project(path))
        XCTAssertEqual(placement(summary(.claude, dir: path)), .project(path))
    }

    func testAMovedCodexFolderIsFollowed() {
        let signals = SessionProjectlessSignals(homeDirectory: home, codexProjectlessRoots: ["/Volumes/Work/Chats"])
        XCTAssertEqual(placement(summary(.codex, dir: "/Volumes/Work/Chats/2026-11-30/plan-the-trip"), signals), .projectless)
        // The default root still counts for chats made before the move.
        XCTAssertEqual(placement(summary(.codex, dir: "/Users/example/Documents/Codex/2026-01-02/old-chat"), signals), .projectless)
        // A sibling of the configured folder is not inside it.
        XCTAssertEqual(
            placement(summary(.codex, dir: "/Volumes/Work/Chats2/2026-11-30/x"), signals),
            .project("/Volumes/Work/Chats2/2026-11-30/x")
        )
    }

    func testCodexThreadListWinsOverThePath() {
        let signals = SessionProjectlessSignals(homeDirectory: home, codexProjectlessThreadIDs: ["thread-a"])
        XCTAssertEqual(placement(summary(.codex, id: "thread-a", dir: "/Users/example/src/app"), signals), .projectless)
        XCTAssertEqual(placement(summary(.codex, id: "thread-b", dir: "/Users/example/src/app"), signals), .project("/Users/example/src/app"))
        // The list is Codex's: another harness's id that happens to match is not on it.
        XCTAssertEqual(placement(summary(.claude, id: "thread-a", dir: "/Users/example/src/app"), signals), .project("/Users/example/src/app"))
    }

    // MARK: Claude Desktop / Cowork

    func testClaudeScratchWorkspaceIsProjectless() {
        let scratch = "/Users/example/Library/Application Support/Claude/scratch-workspaces/ws/task/scratch-2026-11-03-ae9491"
        XCTAssertEqual(placement(summary(.claude, dir: scratch)), .projectless)
        XCTAssertEqual(placement(summary(.claudeCowork, dir: scratch)), .projectless)
        // Any harness run inside one is in nobody's project.
        XCTAssertEqual(placement(summary(.cursor, dir: scratch + "/probe/cursor")), .projectless)
    }

    func testClaudeScratchShapeIsAnchoredAndComplete() {
        let shallow = "/Users/example/Library/Application Support/Claude/scratch-workspaces/ws"
        XCTAssertEqual(placement(summary(.claude, dir: shallow)), .project(shallow))
        let elsewhere = "/Users/example/backup/Library/Application Support/Claude/scratch-workspaces/ws/task/scratch-2026-11-03-ae9491"
        XCTAssertEqual(placement(summary(.claude, dir: elsewhere)), .project(elsewhere))
    }

    // MARK: AntiGravity

    func testAntigravityIDEWithoutAWorkspaceIsOutsideAProject() {
        XCTAssertEqual(placement(summary(.antigravity, variant: "ide", dir: nil)), .projectless)
        XCTAssertEqual(placement(summary(.antigravity, variant: "ide2", dir: "  ")), .projectless)
        XCTAssertEqual(placement(summary(.antigravity, variant: "ide", dir: "/Users/example/src/app")), .project("/Users/example/src/app"))
        // The CLI records no workspace for unrelated reasons: unknown, not projectless.
        XCTAssertEqual(placement(summary(.antigravity, variant: "cli", dir: nil)), .unknown)
    }

    func testAgyScratchFolderIsProjectless() {
        XCTAssertEqual(placement(summary(.antigravity, variant: "cli", dir: "/Users/example/.gemini/antigravity-cli/scratch")), .projectless)
        XCTAssertEqual(placement(summary(.antigravity, variant: "cli", dir: "/Users/example/.gemini/antigravity-cli/scratch/demo")), .projectless)
        XCTAssertEqual(
            placement(summary(.antigravity, variant: "cli", dir: "/Users/example/src/scratch")),
            .project("/Users/example/src/scratch")
        )
    }

    // MARK: Others

    func testHarnessesWithoutAScratchConceptKeepTheirFolder() {
        for provider in [SessionProvider.grok, .cursor, .muse, .mistralVibe, .devin, .gemini] {
            XCTAssertEqual(placement(summary(provider, dir: "/Users/example/src/app")), .project("/Users/example/src/app"), "\(provider)")
            XCTAssertEqual(placement(summary(provider, dir: nil)), .unknown, "\(provider)")
        }
    }

    func testNormalizationIsLexical() {
        XCTAssertEqual(SessionProjectScope.normalized("/Users/example//Documents/./Codex/"), "/Users/example/Documents/Codex")
        XCTAssertEqual(SessionProjectScope.normalized("/a/b/../c"), "/a/c")
        XCTAssertEqual(
            placement(summary(.codex, dir: "/Users/example/Documents//Codex/2026-06-06/x/")),
            .projectless
        )
    }

    // MARK: Reading the settings

    func testConfiguredRootIsReadFromTheDesktopTable() {
        let toml = """
        model = "gpt-5"
        [projects."/Users/example/Documents/Codex/2026-04-29/x"]
        trust_level = "trusted"

        [desktop]
        appearanceTheme = "dark"
        projectlessWorkspaceRoot = "/Volumes/Work/Chats" # moved
        [desktop.appearanceDarkChromeTheme]
        projectlessWorkspaceRoot = "/nope"
        """
        XCTAssertEqual(SessionProjectlessSignalsLoader.codexConfiguredRoot(inConfigTOML: toml), "/Volumes/Work/Chats")
        XCTAssertEqual(
            SessionProjectlessSignalsLoader.codexConfiguredRoot(inConfigTOML: "desktop.projectlessWorkspaceRoot = '/srv/chats'\n"),
            "/srv/chats"
        )
        XCTAssertNil(SessionProjectlessSignalsLoader.codexConfiguredRoot(inConfigTOML: "[desktop]\nappearanceTheme = \"dark\"\n"))
        XCTAssertNil(SessionProjectlessSignalsLoader.codexConfiguredRoot(inConfigTOML: "[desktop]\nprojectlessWorkspaceRoot = \"relative/path\"\n"))
    }

    func testLoaderReadsASyntheticCodexHome() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("projectless-\(UUID().uuidString)")
        let codex = root.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "[desktop]\nprojectlessWorkspaceRoot = \"/Volumes/Work/Chats\"\n"
            .write(to: codex.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(codex.appendingPathComponent(".codex-global-state.sqlite").path, &handle), SQLITE_OK)
        let statements = [
            "CREATE TABLE settings (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (scope, key)) WITHOUT ROWID",
            "INSERT INTO settings VALUES ('global', 'projectless-thread-ids', '[\"t-1\",\"t-2\"]')",
            "INSERT INTO settings VALUES ('global', 'electron-owner-value:thread-workspace-root-hints:abc', '{\"t-1\":\"/Users/example/Old Chats\"}')",
            "INSERT INTO settings VALUES ('atom', 'projectless-thread-ids', '[\"ignored\"]')",
        ]
        for sql in statements { XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql) }
        sqlite3_close(handle)

        let signals = SessionProjectlessSignalsLoader.load(homeDirectory: root.path)
        XCTAssertEqual(signals.codexProjectlessThreadIDs, ["t-1", "t-2"])
        XCTAssertEqual(signals.codexProjectlessRoots, [
            "/Volumes/Work/Chats",
            "/Users/example/Old Chats",
            SessionProjectScope.normalized(root.path) + "/Documents/Codex",
        ])

        // The cache re-reads only when a watched file moves.
        let cache = SessionProjectlessSignalsCache(homeDirectory: root.path)
        XCTAssertTrue(cache.refresh())
        XCTAssertFalse(cache.refresh())
        XCTAssertEqual(cache.current, signals)
    }

    func testLegacyJSONIsReadWhenTheDatabaseIsAbsent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("projectless-\(UUID().uuidString)")
        let codex = root.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let json = #"{"projectless-thread-ids":["t-9"],"electron-owner-value:thread-workspace-root-hints:x":{"t-9":"/Users/example/Chats"},"other":1}"#
        try json.write(to: codex.appendingPathComponent(".codex-global-state.json"), atomically: true, encoding: .utf8)
        let signals = SessionProjectlessSignalsLoader.load(homeDirectory: root.path)
        XCTAssertEqual(signals.codexProjectlessThreadIDs, ["t-9"])
        XCTAssertTrue(signals.codexProjectlessRoots.contains("/Users/example/Chats"))
    }

    func testAMissingCodexHomeLeavesTheDefaults() {
        let signals = SessionProjectlessSignalsLoader.load(homeDirectory: "/Users/example/does-not-exist")
        XCTAssertEqual(signals, .defaults(homeDirectory: "/Users/example/does-not-exist"))
    }
}
