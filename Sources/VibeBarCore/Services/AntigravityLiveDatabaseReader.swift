import Foundation
import SQLite3
import AgentSessionKit

/// Reads an AntiGravity conversation database's `gen_metadata` turns the
/// way a live store must be read.
///
/// The session library's reader opens the file `immutable=1`, which tells
/// SQLite there is no journal to replay: every turn still sitting in the
/// conversation's `-wal` — all of a conversation the IDE has not
/// checkpointed yet, which is the one being worked in — is invisible to it.
/// `LiveSQLiteReader` opens the store read-only (a reader that replays the
/// WAL, never writes it and never checkpoints it), and falls back to a
/// private snapshot of the file and its journal siblings. The turns are
/// decoded by the library's own `decodeTurn(blob:baseDate:)`.
enum AntigravityLiveDatabaseReader {
    enum ReadError: Error {
        case unreadable
    }

    static func readTurns(at url: URL) -> Result<[AntigravitySessionReader.Turn], ReadError> {
        let turns: [AntigravitySessionReader.Turn]? = LiveSQLiteReader.read(at: url) { handle in
            let baseDate = trajectoryBaseDate(handle)
            let statement = try LiveSQLiteReader.prepare(handle, "SELECT idx, data FROM gen_metadata ORDER BY idx")
            defer { sqlite3_finalize(statement) }
            var turns: [AntigravitySessionReader.Turn] = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
                guard let blob = LiveSQLiteReader.blob(statement, 1), !blob.isEmpty,
                      let turn = AntigravitySessionReader.decodeTurn(blob: blob, baseDate: baseDate)
                else { continue }
                turns.append(turn)
            }
            return turns
        }
        guard let turns else { return .failure(.unreadable) }
        return .success(turns)
    }

    /// The conversation's start (`trajectory_metadata_blob.data`, protobuf
    /// path 2: a Timestamp of seconds and nanos), the base agy's relative
    /// turn offsets are measured from. `nil` when absent.
    static func trajectoryBaseDate(_ handle: OpaquePointer) -> Date? {
        guard let statement = try? LiveSQLiteReader.prepare(
            handle, "SELECT data FROM trajectory_metadata_blob ORDER BY id LIMIT 1"
        ) else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let blob = LiveSQLiteReader.blob(statement, 0)
        else { return nil }
        let bytes = [UInt8](blob)
        guard let time = lengthDelimited(bytes, field: 2),
              let seconds = varint(time, field: 1), seconds > 0
        else { return nil }
        let nanos = varint(time, field: 2) ?? 0
        return Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000)
    }

    // MARK: - Minimal protobuf walk (top level of one message only)

    private static func readVarint(_ bytes: [UInt8], _ index: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count, shift < 64 {
            let byte = bytes[index]
            index += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }

    /// Visits each top-level field; `body` returns `true` to stop.
    private static func walk(_ bytes: [UInt8], _ body: (UInt64, UInt64, ArraySlice<UInt8>?, UInt64?) -> Bool) {
        var index = 0
        while index < bytes.count {
            guard let tag = readVarint(bytes, &index) else { return }
            let field = tag >> 3
            switch tag & 0x7 {
            case 0:
                guard let value = readVarint(bytes, &index) else { return }
                if body(field, 0, nil, value) { return }
            case 1:
                index += 8
            case 2:
                guard let length = readVarint(bytes, &index),
                      length <= UInt64(bytes.count - index)
                else { return }
                let end = index + Int(length)
                if body(field, 2, bytes[index..<end], nil) { return }
                index = end
            case 5:
                index += 4
            default:
                return
            }
        }
    }

    private static func lengthDelimited(_ bytes: [UInt8], field: UInt64) -> [UInt8]? {
        var found: [UInt8]?
        walk(bytes) { number, wire, payload, _ in
            guard number == field, wire == 2, let payload else { return false }
            found = Array(payload)
            return true
        }
        return found
    }

    private static func varint(_ bytes: [UInt8], field: UInt64) -> UInt64? {
        var found: UInt64?
        walk(bytes) { number, wire, _, value in
            guard number == field, wire == 0, let value else { return false }
            found = value
            return true
        }
        return found
    }
}
