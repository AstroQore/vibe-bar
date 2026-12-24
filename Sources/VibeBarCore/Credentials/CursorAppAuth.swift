import Foundation
import SQLite3

/// Read-only view of Cursor.app's local login session.
///
/// Cursor stores its access token in the VS Code-style global state database.
/// Vibe Bar never refreshes or rewrites that token: it only derives the
/// first-party `WorkosCursorSessionToken` cookie accepted by cursor.com.
struct CursorAppAuthSession: Sendable, Equatable {
    let accessToken: String

    var identity: CursorAppAuthIdentity? {
        try? CursorAppAuthIdentity(jwt: accessToken)
    }

    func isUsable(now: Date = Date()) -> Bool {
        guard let identity, let expiresAt = identity.expiresAt else { return false }
        return !identity.userID.isEmpty && expiresAt.timeIntervalSince(now) > 60
    }

    func cookieHeader() throws -> String {
        let identity = try CursorAppAuthIdentity(jwt: accessToken)
        guard !identity.userID.isEmpty else { throw CursorAppAuthError.missingUserID }
        return "WorkosCursorSessionToken=\(identity.userID)%3A%3A\(accessToken)"
    }
}

struct CursorAppAuthIdentity: Sendable, Equatable {
    let userID: String
    let email: String?
    let expiresAt: Date?

    init(jwt: String) throws {
        let components = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2 else { throw CursorAppAuthError.invalidJWT }

        var payload = String(components[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw CursorAppAuthError.invalidJWT
        }

        let subject = (object["sub"] as? String) ?? ""
        let candidate = subject.split(separator: "|", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard !candidate.isEmpty,
              candidate.unicodeScalars.allSatisfy(allowed.contains)
        else {
            throw CursorAppAuthError.missingUserID
        }

        self.userID = candidate
        self.email = (object["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.expiresAt = (object["exp"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
    }
}

enum CursorAppAuthError: Error {
    case invalidJWT
    case missingUserID
    case sqlite(String)
}

/// What Cursor.app's stored sign-in looks like to Vibe Bar.
enum CursorAppStoredSession: Sendable, Equatable {
    /// A readable, unexpired JWT.
    case usable(CursorAppAuthSession)
    /// The store detected a wrapped token. Only the account-events probe
    /// can request Keychain access to unwrap it.
    case encrypted
    /// No database, no token, or an expired / unreadable one.
    case unavailable
}

/// Opens Cursor.app's global-state SQLite database strictly read-only.
struct CursorAppAuthStore: Sendable {
    private let dbPath: String

    init(
        homeDirectory: String = RealHomeDirectory.path,
        dbPath: String? = nil
    ) {
        self.dbPath = dbPath ?? URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
            .path
    }

    func loadSession(now: Date = Date()) throws -> CursorAppAuthSession? {
        if case .usable(let session) = try loadStoredSession(now: now) { return session }
        return nil
    }

    /// `loadSession`, telling an encrypted token apart from a missing one.
    func loadStoredSession(now: Date = Date()) throws -> CursorAppStoredSession {
        guard let token = try storedToken() else { return .unavailable }
        let session = CursorAppAuthSession(accessToken: token)
        if session.isUsable(now: now) { return .usable(session) }
        return Self.isEncryptedAtRest(token) ? .encrypted : .unavailable
    }

    func storedToken() throws -> String? {
        guard FileManager.default.fileExists(atPath: dbPath),
              let token = try value(for: "cursorAuth/accessToken")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        return token
    }

    /// The shape Cursor writes when it encrypts its token at rest: three or
    /// more colon-separated, non-empty parts, the last a base64 blob, and
    /// none of the JWT's dot-separated segments. Shape only — nothing here
    /// tries to decrypt it.
    static func isEncryptedAtRest(_ token: String) -> Bool {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.allSatisfy({ !$0.isEmpty }),
              !token.contains("."), let last = parts.last, last.count >= 16
        else { return false }
        var payload = String(last)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        return Data(base64Encoded: payload) != nil
    }

    private func value(for key: String) throws -> String? {
        let files = FileManager.default
        let sharedMemoryPath = dbPath + "-shm"
        if files.fileExists(atPath: dbPath + "-wal"), !files.fileExists(atPath: sharedMemoryPath) {
            // SQLite may create a WAL index on some system builds even
            // with readonly_shm. Read the checkpoint directly in this case.
            return try value(for: key, immutable: true)
        }
        do {
            return try value(for: key, immutable: false)
        } catch {
            // Without a readable WAL index, immutable mode reads the last
            // checkpoint without constructing a shared-memory sidecar.
            guard !files.fileExists(atPath: sharedMemoryPath) else { throw error }
            return try value(for: key, immutable: true)
        }
    }

    private func value(for key: String, immutable: Bool) throws -> String? {
        var database: OpaquePointer?
        let databaseURL = URL(fileURLWithPath: dbPath, isDirectory: false).absoluteURL
        // Prevent SQLite from opening the other process's WAL index for
        // writes. With no SHM, the immutable fallback can use the last
        // checkpoint without reading pending WAL changes.
        let query = immutable ? "mode=ro&immutable=1" : "mode=ro&readonly_shm=1"
        let filename = "\(databaseURL.absoluteString)?\(query)"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        guard sqlite3_open_v2(filename, &database, flags, nil) == SQLITE_OK else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(database)
            throw CursorAppAuthError.sqlite(message)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 250)

        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw CursorAppAuthError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, cursorSQLiteTransient)

        switch sqlite3_step(statement) {
        case SQLITE_DONE:
            return nil
        case SQLITE_ROW:
            switch sqlite3_column_type(statement, 0) {
            case SQLITE_TEXT:
                guard let bytes = sqlite3_column_text(statement, 0) else { return nil }
                return String(cString: bytes)
            case SQLITE_BLOB:
                guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                return String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .utf16LittleEndian)
            default:
                return nil
            }
        default:
            throw CursorAppAuthError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
    }
}

private let cursorSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
