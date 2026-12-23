import Foundation
import SQLite3
import AgentSessionKit

struct AntigravityFoldHistory: Sendable {
    let source: String
    var dates: [String: Date] = [:]
    struct Remaining: Sendable {
        var requests, input, output, cache: Int
        var correctedOutput = 0
        mutating func consume(_ item: Candidate) -> Bool {
            // Pre-v4 projections added reasoning and visible output to
            // the inclusive output total and differenced cache hits. An
            // exact match on those two fields would reject a folded turn.
            guard requests > 0, input >= item.input, output >= item.output else { return false }
            if requests == 1 {
                guard input == item.input, output - item.output <= item.output + correctedOutput else { return false }
            }
            requests -= 1
            input -= item.input
            correctedOutput += item.output
            output -= item.output
            cache = max(0, cache - item.cache)
            return true
        }
    }
    var legacyDays: [Date: Remaining] = [:]

    /// Only provisional winners survive between recovery batches. No
    /// plaintext identifiers or session content leave the source database.
    struct Candidate: Sendable, Codable, Equatable {
        let file, source, hash: String
        let day, step: Date
        let input, output, cache: Int

        init(file: String, session: String, turn: AntigravitySessionReader.Turn, step: Date) {
            self.file = file
            self.source = PrivacyPreservingHash.fileComponent(prefix: "ag-session", rawValue: session)
            self.hash = turn.requestId.flatMap { $0.isEmpty ? nil : $0 }.map {
                AntigravityFoldHistory.key(PrivacyPreservingHash.fileComponent(prefix: "ag-session", rawValue: session), $0)
            } ?? ""
            self.day = Calendar.current.startOfDay(for: turn.date)
            self.step = step
            input = turn.inputTokens
            output = CostUsageScanner.antigravityOutputTokens(turn)
            cache = turn.cacheReadTokens
        }
    }

    // Compete against earlier batches as well as this one. For an equal
    // amount, opening databases in a different order cannot change the winner.
    mutating func recover(_ candidates: [Candidate]) -> [Candidate] {
        let ordered = candidates.sorted {
            if $0.step != $1.step { return $0.step < $1.step }
            if $0.source != $1.source { return $0.source < $1.source }
            return $0.hash < $1.hash
        }
        return ordered.filter { legacyDays[$0.day]?.consume($0) == true }
    }

    static func key(_ source: String, _ id: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "ag-fold", rawValue: source + ":" + id)
    }

    func date(for id: String?) -> Date? {
        guard !dates.isEmpty, let id else { return nil }
        return dates[Self.key(source, id)]
    }
}

/// Reads an AntiGravity conversation database's `gen_metadata` turns the
/// way a live store must be read.
///
/// The session library's reader opens the file `immutable=1`, which tells
/// SQLite there is no journal to replay: every turn still sitting in the
/// conversation's `-wal` — all of a conversation the IDE has not
/// checkpointed yet, which is the one being worked in — is invisible to it.
/// `LiveSQLiteReader` opens the store read-only (a reader that replays the
/// WAL, never writes it and never checkpoints it), and falls back to a
/// private snapshot of the file and its journal siblings. The library decodes token
/// counters. For turns without an absolute
/// generation timestamp, a matching model step can supply the request date.
enum AntigravityLiveDatabaseReader {
    enum ReadError: Error {
        case unreadable
    }

    static func readTurns(
        at url: URL, folds: AntigravityFoldHistory? = nil,
        legacy: ((AntigravitySessionReader.Turn, Date) -> Void)? = nil
    ) -> Result<[AntigravitySessionReader.Turn], ReadError> {
        let turns: [AntigravitySessionReader.Turn]? = LiveSQLiteReader.read(at: url) { handle in
            var legacyTurns: [(AntigravitySessionReader.Turn, Date)] = []
            let baseDate = trajectoryBaseDate(handle)
            let statement = try LiveSQLiteReader.prepare(handle, "SELECT idx, data FROM gen_metadata ORDER BY idx")
            defer { sqlite3_finalize(statement) }
            var turns: [AntigravitySessionReader.Turn] = []
            var stepDates: [StepIdentity: Date]?
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
                guard let blob = LiveSQLiteReader.blob(statement, 1), !blob.isEmpty else { continue }
                if let absoluteTurn = AntigravitySessionReader.decodeTurn(blob: blob) {
                    if legacy != nil { legacyTurns.append((absoluteTurn, absoluteTurn.date)) }
                    turns.append(withRoutedModel(absoluteTurn, blob: blob))
                    continue
                }
                if stepDates == nil {
                    stepDates = try modelStepDates(handle)
                }
                // Some desktop builds write a duration in the relative-clock
                // field. It cannot place a request on the calendar. Match both
                // identifiers before replacing the date; legacy stores without
                // a matching model step still use their existing decoder.
                let bytes = [UInt8](blob)
                if let outer = lengthDelimited(bytes, field: 1),
                   let stepID = lengthDelimited(bytes, field: 4),
                   let usage = lengthDelimited(outer, field: 4),
                   let modelMessageID = lengthDelimited(usage, field: 7),
                   let date = stepDates?[StepIdentity(stepID: stepID, modelMessageID: modelMessageID)],
                   // A matched step supplies a clock even without a trajectory
                   // start. Discard the decoder's relative date in this case.
                   let turn = AntigravitySessionReader.decodeTurn(blob: blob, baseDate: date) {
                    if legacy != nil, let old = AntigravitySessionReader.decodeTurn(blob: blob, baseDate: baseDate) {
                        legacyTurns.append((old, date))
                    }
                    turns.append(AntigravitySessionReader.Turn(
                        date: folds?.date(for: turn.requestId) ?? date,
                        inputTokens: turn.inputTokens, outputTokens: turn.outputTokens,
                        cacheReadTokens: turn.cacheReadTokens, cacheCreationTokens: turn.cacheCreationTokens,
                        reasoningTokens: turn.reasoningTokens, visibleOutputTokens: turn.visibleOutputTokens,
                        requestId: turn.requestId, model: turn.model,
                        routedModel: withRoutedModel(turn, blob: blob).routedModel
                    ))
                } else if let turn = AntigravitySessionReader.decodeTurn(blob: blob, baseDate: baseDate) {
                    if legacy != nil { legacyTurns.append((turn, turn.date)) }
                    turns.append(withRoutedModel(turn, blob: blob))
                }
            }
            // Snapshot fallback may retry a failed live read.
            if let legacy { for (turn, step) in legacyTurns { legacy(turn, step) } }
            return turns
        }
        guard let turns else { return .failure(.unreadable) }
        return .success(turns)
    }

    private struct StepIdentity: Hashable {
        var stepID: [UInt8]
        var modelMessageID: [UInt8]
    }

    /// The decoder drops the routed model id (field 19) once it has a label.
    /// The id is the price list's own key, so it is kept beside the label
    /// for a label that names no price row.
    static func withRoutedModel(_ turn: AntigravitySessionReader.Turn, blob: Data) -> AntigravitySessionReader.Turn {
        guard turn.routedModel == nil,
              let routed = AntigravitySessionReader.modelNames(blob: blob).routed, routed != turn.model else { return turn }
        return AntigravitySessionReader.Turn(
            date: turn.date, inputTokens: turn.inputTokens, outputTokens: turn.outputTokens,
            cacheReadTokens: turn.cacheReadTokens, cacheCreationTokens: turn.cacheCreationTokens,
            reasoningTokens: turn.reasoningTokens, visibleOutputTokens: turn.visibleOutputTokens,
            requestId: turn.requestId, model: turn.model, routedModel: routed
        )
    }

    private static func modelStepDates(_ handle: OpaquePointer) throws -> [StepIdentity: Date] {
        // Older conversation databases may not have a model-step table.
        guard let statement = try? LiveSQLiteReader.prepare(handle, "SELECT metadata FROM steps") else { return [:] }
        defer { sqlite3_finalize(statement) }
        var dates: [StepIdentity: Date] = [:]
        var ambiguous: Set<StepIdentity> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
            guard let blob = LiveSQLiteReader.blob(statement, 0) else { continue }
            let metadata = [UInt8](blob)
            guard let clock = lengthDelimited(metadata, field: 1),
                  let date = timestamp(clock),
                  let stepID = lengthDelimited(metadata, field: 12), !stepID.isEmpty,
                  let model = lengthDelimited(metadata, field: 9),
                  let messageID = lengthDelimited(model, field: 7), !messageID.isEmpty
            else { continue }
            let identity = StepIdentity(stepID: stepID, modelMessageID: messageID)
            if let previous = dates.updateValue(date, forKey: identity), previous != date {
                ambiguous.insert(identity)
            }
        }
        for identity in ambiguous {
            dates.removeValue(forKey: identity)
        }
        return dates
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
        return lengthDelimited(bytes, field: 2).flatMap(timestamp)
    }

    private static func timestamp(_ bytes: [UInt8]) -> Date? {
        guard let seconds = varint(bytes, field: 1), seconds > 0 else { return nil }
        let nanos = varint(bytes, field: 2) ?? 0
        guard nanos < 1_000_000_000 else { return nil }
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
