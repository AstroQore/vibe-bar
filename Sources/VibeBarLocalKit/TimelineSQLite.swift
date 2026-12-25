import Foundation
import SQLite3

/// Minimal SQLite plumbing shared by the two usage-timeline stores.
///
/// Not an actor: each store actor owns exactly one instance, so all access is
/// already serialized. The connection is opened with FULLMUTEX anyway so a
/// stray hop can never corrupt the handle.
package final class TimelineSQLite {
    package let handle: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    package convenience init?(url: URL, readOnly: Bool = false, noFollow: Bool = false) {
        self.init(path: url.path, readOnly: readOnly, noFollow: noFollow)
    }

    /// An empty path opens an anonymous temporary database.
    package init?(path: String, readOnly: Bool = false, noFollow: Bool = false) {
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        var opened: OpaquePointer?
        guard sqlite3_open_v2(
            path,
            &opened,
            access | SQLITE_OPEN_FULLMUTEX | (noFollow ? SQLITE_OPEN_NOFOLLOW : 0),
            nil
        ) == SQLITE_OK, let opened else {
            if opened != nil { sqlite3_close_v2(opened) }
            return nil
        }
        sqlite3_busy_timeout(opened, 5_000)
        handle = opened
    }

    package func close() {
        sqlite3_close_v2(handle)
    }

    @discardableResult
    package func exec(_ sql: String) -> Bool {
        sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK
    }

    package func prepare(_ sql: String) -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            if statement != nil { sqlite3_finalize(statement) }
            return nil
        }
        return statement
    }

    package func readUserVersion() -> Int32? {
        guard let statement = prepare("PRAGMA user_version") else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(statement, 0)
    }

    package var userVersion: Int32 {
        get { readUserVersion() ?? 0 }
        set { exec("PRAGMA user_version = \(newValue)") }
    }

    @discardableResult
    package func bindBlob(_ statement: OpaquePointer, _ index: Int32, _ value: Data) -> Bool {
        if value.isEmpty { return sqlite3_bind_zeroblob(statement, index, 0) == SQLITE_OK }
        return value.withUnsafeBytes {
            sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient) == SQLITE_OK
        }
    }

    package func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(statement, index, value, -1, transient)
    }

    package func bindDouble(_ statement: OpaquePointer, _ index: Int32, _ value: Double) {
        sqlite3_bind_double(statement, index, value)
    }

    package func bindOptionalDouble(_ statement: OpaquePointer, _ index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    package func bindOptionalInt(_ statement: OpaquePointer, _ index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int64(statement, index, Int64(value))
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    package func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let raw = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: raw)
    }

    package func columnOptionalDouble(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL
            ? nil
            : sqlite3_column_double(statement, index)
    }

    package func columnOptionalInt(_ statement: OpaquePointer, _ index: Int32) -> Int? {
        sqlite3_column_type(statement, index) == SQLITE_NULL
            ? nil
            : Int(sqlite3_column_int64(statement, index))
    }
}
