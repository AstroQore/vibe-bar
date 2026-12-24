import XCTest
import SQLite3
import Security
@testable import VibeBarCore

final class CursorAppAuthTests: XCTestCase {
    func testReadsUsableSessionAndBuildsFirstPartyCookie() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCursorAuth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("state.vscdb")
        let token = try makeJWT(expiration: Date(timeIntervalSince1970: 2_000_000_000))
        try writeDatabase(database, token: token)

        let session = try XCTUnwrap(
            CursorAppAuthStore(dbPath: database.path).loadSession(
                now: Date(timeIntervalSince1970: 1_900_000_000)
            )
        )
        XCTAssertEqual(session.identity?.userID, "user_fixture")
        XCTAssertEqual(session.identity?.email, "cursor@example.invalid")
        XCTAssertEqual(
            try session.cookieHeader(),
            "WorkosCursorSessionToken=user_fixture%3A%3A\(token)"
        )
    }

    func testExpiredSessionFailsClosed() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCursorAuthExpired-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("state.vscdb")
        try writeDatabase(
            database,
            token: makeJWT(expiration: Date(timeIntervalSince1970: 1_800_000_000))
        )

        XCTAssertNil(try CursorAppAuthStore(dbPath: database.path).loadSession(
            now: Date(timeIntervalSince1970: 1_900_000_000)
        ))
    }


    // Independent, fixed macOS safeStorage vector, made with OpenSSL using
    // only the synthetic values below. The database holds ciphertext only.
    static let fixturePassword = "fixture-safe-storage-password"
    static let fixtureToken = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJhdXRoMHxmaXh0dXJlLWFjY291bnQiLCJlbWFpbCI6ImZpeHR1cmUtZW1haWxAZXhhbXBsZS5pbnZhbGlkIiwiZXhwIjoyMDAwMDAwMDAwfQ.fixtureSignature"
    static let fixtureEncrypted = "cursor-safe-storage:v1:djEwehPp7VV6EBr9ZtcTDzuzD4V/hwt+sAT0VuJkWd1zdPK8AnpR2ydbjdeqAuD5BIyISCoNB2d5XwYGj17nWoYFnqQRRlfKs0cViYzvtgoMt+d2KxjcW4/uUE6yZUwPUtooyWJurzWBfNu/AjTCd5Pe4Mb/ysWDWKGdQlWNlwtZXXi5sDE5/wjlfQxGi6QoQADHvfLNmv0NbHbfEBLPtnICMA=="
    static let fixtureNow = Date(timeIntervalSince1970: 1_900_000_000)

    func testDecryptsSyntheticSQLiteTokenWithInjectedKeychain() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCursorEncrypted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("state.vscdb")
        try writeDatabase(database, token: Self.fixtureEncrypted)
        let original = try Data(contentsOf: database)
        let keychain = CursorFakeSafeStorage(.password(Self.fixturePassword))
        let auth = CursorDiagnosticAuth(keychain: keychain)
        let token = try CursorAppAuthStore(dbPath: database.path).storedToken()
        let result = await auth.resolve(token, now: Self.fixtureNow)
        guard case .usable(let session) = result else { return XCTFail("Expected a usable session") }
        XCTAssertEqual(session.accessToken, Self.fixtureToken)
        XCTAssertEqual(keychain.interactions, [true])
        XCTAssertEqual(try Data(contentsOf: database), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["state.vscdb"])
    }

    func testReadsAnActiveSyntheticWALWithoutChangingDatabaseFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCursorWAL-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("state.vscdb")
        // A separate process owns the writable WAL mapping, as Cursor does.
        // Two connections in one process can share SQLite's writable mapping.
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        writer.arguments = ["-batch", "-bail", databaseURL.path]
        let input = Pipe()
        let output = Pipe()
        writer.standardInput = input
        writer.standardOutput = output
        try writer.run()
        defer {
            try? input.fileHandleForWriting.close()
            writer.waitUntilExit()
        }
        let sql = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);
        INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(Self.fixtureEncrypted)');
        .print ready

        """
        try input.fileHandleForWriting.write(contentsOf: Data(sql.utf8))
        let ready = Data("wal\nready\n".utf8)
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: ready.count), ready)
        let paths = ["state.vscdb", "state.vscdb-wal", "state.vscdb-shm"]
        let before = try paths.map { try Data(contentsOf: directory.appendingPathComponent($0)) }
        XCTAssertEqual(try CursorAppAuthStore(dbPath: databaseURL.path).storedToken(), Self.fixtureEncrypted)
        let after = try paths.map { try Data(contentsOf: directory.appendingPathComponent($0)) }
        XCTAssertEqual(before, after)
    }

    func testWALWithoutSharedMemoryReadsCheckpointWithoutCreatingFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("state.vscdb")
        try writeDatabase(database, token: Self.fixtureEncrypted)
        let wal = directory.appendingPathComponent("state.vscdb-wal")
        let (checkpoint, pendingWAL): (Data, Data) = try {
            var writer: OpaquePointer?
            XCTAssertEqual(sqlite3_open(database.path, &writer), SQLITE_OK)
            defer { sqlite3_close(writer) }
            let sql = "PRAGMA journal_mode=WAL; UPDATE ItemTable SET value = 'fixture-uncheckpointed';"
            XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK)
            return (try Data(contentsOf: database), try Data(contentsOf: wal))
        }()
        XCTAssertGreaterThan(pendingWAL.count, 32)
        try checkpoint.write(to: database)
        try pendingWAL.write(to: wal)
        let sharedMemory = directory.appendingPathComponent("state.vscdb-shm")
        if FileManager.default.fileExists(atPath: sharedMemory.path) {
            try FileManager.default.removeItem(at: sharedMemory)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedMemory.path))
        XCTAssertEqual(try CursorAppAuthStore(dbPath: database.path).storedToken(), Self.fixtureEncrypted)
        XCTAssertEqual(try Data(contentsOf: database), checkpoint)
        XCTAssertEqual(try Data(contentsOf: wal), pendingWAL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path + "-shm"))
    }

    func testKeychainQueriesAndStatusMappingAreAccountScoped() {
        let metadata = CursorSystemSafeStorage.query(account: nil)
        let secret = CursorSystemSafeStorage.query(account: "Cursor Key")
        XCTAssertEqual(metadata[kSecAttrService as String] as? String, "Cursor Safe Storage")
        XCTAssertEqual(metadata[kSecReturnAttributes as String] as? Bool, true)
        XCTAssertEqual(metadata[kSecMatchLimit as String] as? String, kSecMatchLimitAll as String)
        XCTAssertNil(metadata[kSecReturnData as String])
        XCTAssertEqual(secret[kSecAttrAccount as String] as? String, "Cursor Key")
        XCTAssertEqual(secret[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(CursorSystemSafeStorage.selectAccount(["other", "Cursor Key"]), "Cursor Key")
        XCTAssertEqual(CursorSystemSafeStorage.selectAccount(["only"]), "only")
        XCTAssertNil(CursorSystemSafeStorage.selectAccount(["one", "two"]))
        XCTAssertEqual(CursorSystemSafeStorage.mapStatus(errSecUserCanceled), .denied)
        XCTAssertEqual(CursorSystemSafeStorage.mapStatus(errSecAuthFailed), .denied)
        XCTAssertEqual(CursorSystemSafeStorage.mapStatus(errSecInteractionNotAllowed), .interactionRequired)
        XCTAssertEqual(CursorSystemSafeStorage.mapStatus(errSecItemNotFound), .notFound)
    }

    func testSuccessThenSilentInteractionRequiredAllowsAnotherPrompt() async {
        let keychain = CursorFakeSafeStorage([
            .password(Self.fixturePassword), .interactionRequired, .password(Self.fixturePassword)
        ])
        let auth = CursorDiagnosticAuth(keychain: keychain)
        for _ in 0..<2 {
            let result = await auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
            guard case .usable = result else { return XCTFail("Expected a usable session") }
        }
        XCTAssertEqual(keychain.interactions, [true, false, true])
    }

    func testMissingAndUnavailableKeychainRecoverWithoutRetry() async {
        let keychain = CursorFakeSafeStorage([.notFound, .failed, .password(Self.fixturePassword)])
        let auth = CursorDiagnosticAuth(keychain: keychain)
        let first = await auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
        let second = await auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
        let third = await auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
        assertFailure(first, .keychainNotFound)
        assertFailure(second, .keychainFailed)
        guard case .usable = third else { return XCTFail("Expected recovery") }
    }

    func testKeychainDenialAndAuthFailureStayStickyUntilExplicitRetry() async {
        for status in [errSecUserCanceled, errSecAuthFailed] {
            let keychain = CursorFakeSafeStorage(CursorSystemSafeStorage.mapStatus(status))
            let auth = CursorDiagnosticAuth(keychain: keychain)
            async let first = auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
            async let second = auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
            for result in await [first, second] { assertFailure(result, .keychainDenied) }
            let subsequent = await auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
            assertFailure(subsequent, .keychainDenied)
            XCTAssertEqual(keychain.interactions, [true])
            await auth.retryKeychainAccess()
            let replay = await auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
            assertFailure(replay, .keychainDenied)
            XCTAssertEqual(keychain.interactions, [true, true])
        }
    }

    func testOnlyRecognizedCiphertextReadsKeychainAndErrorsStayDistinct() async {
        let untouched = CursorFakeSafeStorage(.failed)
        let auth = CursorDiagnosticAuth(keychain: untouched)
        let missing = await auth.resolve(nil, now: Self.fixtureNow)
        let malformed = await auth.resolve("cursor-safe-storage:v1:broken", now: Self.fixtureNow)
        let unknown = await auth.resolve("cursor-safe-storage:v2:fixture", now: Self.fixtureNow)
        let plain = await auth.resolve(Self.fixtureToken, now: Self.fixtureNow)
        assertFailure(missing, .noCredential)
        assertFailure(malformed, .unsupportedFormat)
        assertFailure(unknown, .unsupportedFormat)
        if case .usable = plain {} else { XCTFail("Expected legacy JWT to work") }
        XCTAssertTrue(untouched.interactions.isEmpty)

        let cases: [(CursorSafeStorageResult, CursorAccountEventsDiagnostic.State)] = [
            (.notFound, .keychainNotFound), (.failed, .keychainFailed),
            (.interactionRequired, .keychainInteractionRequired),
            (.password("fixture-wrong-password"), .decryptionFailed)
        ]
        for (keychainResult, expectedState) in cases {
            let keychain = CursorFakeSafeStorage(keychainResult)
            let auth = CursorDiagnosticAuth(keychain: keychain)
            let result = await auth.resolve(Self.fixtureEncrypted, now: Self.fixtureNow)
            assertFailure(result, expectedState)
            XCTAssertEqual(keychain.interactions, [true])
        }
    }

    private func assertFailure(
        _ credential: CursorDiagnosticCredential,
        _ expected: CursorAccountEventsDiagnostic.State,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .failure(let state) = credential else {
            return XCTFail("Expected credential failure", file: file, line: line)
        }
        XCTAssertEqual(state, expected, file: file, line: line)
    }

    private func writeDatabase(_ url: URL, token: String) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(
            sqlite3_exec(database, "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);", nil, nil, nil),
            SQLITE_OK
        )
        var statement: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(database, "INSERT INTO ItemTable(key, value) VALUES(?, ?);", -1, &statement, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, "cursorAuth/accessToken", -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, token, -1, SQLITE_TRANSIENT)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    private func makeJWT(expiration: Date) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["alg": "none"])
        let payload = try JSONSerialization.data(withJSONObject: [
            "sub": "auth0|user_fixture",
            "email": "cursor@example.invalid",
            "exp": expiration.timeIntervalSince1970
        ])
        return "\(base64URL(header)).\(base64URL(payload)).signature"
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

final class CursorFakeSafeStorage: CursorSafeStorageReading, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [CursorSafeStorageResult]
    private var attempts: [Bool] = []

    init(_ result: CursorSafeStorageResult) { self.results = [result] }
    init(_ results: [CursorSafeStorageResult]) { self.results = results }

    var interactions: [Bool] { lock.withLock { attempts } }

    func read(allowInteraction: Bool) -> CursorSafeStorageResult {
        lock.withLock {
            attempts.append(allowInteraction)
            return results.count > 1 ? results.removeFirst() : results[0]
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
