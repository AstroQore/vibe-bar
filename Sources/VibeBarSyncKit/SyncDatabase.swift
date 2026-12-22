import Darwin
import Foundation
import SQLite3

public enum SyncStoreError: Error, Equatable, Sendable {
    case schema(Int32)
    case sqlite(Int32)
    case identityInUse
    case disabled
}

/// Owned by SyncStore. Statements and connection never cross its executor.
public final class SyncDatabase {
    public enum Value {
        case null
        case int(Int64)
        case text(String)
        case bytes(Data)

        public var text: String? { if case let .text(value) = self { return value }; return nil }
        public var int: Int64? { if case let .int(value) = self { return value }; return nil }
        public var bytes: Data? { if case let .bytes(value) = self { return value }; return nil }
    }

    private let handle: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL, flags: Int32) throws {
        var handle: OpaquePointer?
        // macOS temporary directories may be reached through /var. Resolve
        // the parent, leaving the database filename for SQLite's no-follow check.
        let parent = url.deletingLastPathComponent().path
        guard let resolved = realpath(parent, nil) else { throw SyncStoreError.sqlite(errno) }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/" + url.lastPathComponent
        let status = sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil)
        guard status == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw SyncStoreError.sqlite(status)
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit { sqlite3_close_v2(handle) }

    public func exec(_ sql: String) throws {
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw SyncStoreError.sqlite(status) }
    }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    public func run(_ sql: String, _ values: [Value] = []) throws {
        try rows(sql, values) { _ in }
    }

    public func all(_ sql: String, _ values: [Value] = []) throws -> [[Value]] {
        var result: [[Value]] = []
        try rows(sql, values) { result.append($0) }
        return result
    }

    public func rows(_ sql: String, _ values: [Value], receive: ([Value]) throws -> Void) throws {
        var opened: OpaquePointer?
        let status = sqlite3_prepare_v2(handle, sql, -1, &opened, nil)
        guard status == SQLITE_OK, let statement = opened else {
            if let opened { sqlite3_finalize(opened) }
            throw SyncStoreError.sqlite(status)
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .null: result = sqlite3_bind_null(statement, index)
            case let .int(value): result = sqlite3_bind_int64(statement, index, value)
            case let .text(value): result = sqlite3_bind_text(statement, index, value, Int32(value.utf8.count), transient)
            case let .bytes(value):
                result = value.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0) : value.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient)
                }
            }
            guard result == SQLITE_OK else { throw SyncStoreError.sqlite(result) }
        }
        while true {
            let status = sqlite3_step(statement)
            switch status {
            case SQLITE_DONE: return
            case SQLITE_ROW:
                let columns = (0..<sqlite3_column_count(statement)).map { index -> Value in
                    let length = Int(sqlite3_column_bytes(statement, index))
                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_INTEGER: return .int(sqlite3_column_int64(statement, index))
                    case SQLITE_TEXT:
                        guard let utf8 = sqlite3_column_text(statement, index) else { return .null }
                        return .text(String(decoding: UnsafeBufferPointer(start: utf8, count: length), as: UTF8.self))
                    case SQLITE_BLOB:
                        guard let bytes = sqlite3_column_blob(statement, index) else { return .bytes(Data()) }
                        return .bytes(Data(bytes: bytes, count: length))
                    default: return .null
                    }
                }
                try receive(columns)
            default: throw SyncStoreError.sqlite(status)
            }
        }
    }
}

public final class SyncIdentityLock {
    private let fd: Int32

    public init(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw SyncStoreError.sqlite(errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            throw code == EWOULDBLOCK ? SyncStoreError.identityInUse : SyncStoreError.sqlite(code)
        }
        self.fd = fd
    }

    deinit { close(fd) }
}
