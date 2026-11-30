import Foundation
import SQLite3
import AgentSessionKit

/// What one AntiGravity conversation database says about itself beyond the
/// list row the session library builds: how many prompts and tool calls it
/// holds, when its first and last steps were written, and what its model
/// requests used.
///
/// AntiGravity has no structure parser (its steps are an undocumented
/// protobuf), so the Sessions page's masthead had nothing but the row's
/// dates to show. These facts are read once per selection, off the main
/// actor, by `SessionDetailStatsService`; every field is a count or a date —
/// no step text is kept.
public struct AntigravitySessionFacts: Sendable, Hashable {
    /// User-input steps (`step_type` 14).
    public var promptCount: Int
    /// Tool calls the agent's responses asked for.
    public var toolCallCount: Int
    /// The `run_command` calls among them.
    public var commandCount: Int
    /// Action steps that recorded an error.
    public var failedToolCount: Int
    /// The first and last step's own creation time.
    public var firstStepAt: Date?
    public var lastStepAt: Date?
    /// `gen_metadata`'s model requests, summed — the fallback when the usage
    /// ledger has no rows for the conversation yet.
    public var requestUsage: SessionStructure.TokenUsage
    /// Raw model ids those requests named (placeholder ids included), in
    /// first-seen order.
    public var requestModels: [String]

    public init(
        promptCount: Int = 0,
        toolCallCount: Int = 0,
        commandCount: Int = 0,
        failedToolCount: Int = 0,
        firstStepAt: Date? = nil,
        lastStepAt: Date? = nil,
        requestUsage: SessionStructure.TokenUsage = .zero,
        requestModels: [String] = []
    ) {
        self.promptCount = promptCount
        self.toolCallCount = toolCallCount
        self.commandCount = commandCount
        self.failedToolCount = failedToolCount
        self.firstStepAt = firstStepAt
        self.lastStepAt = lastStepAt
        self.requestUsage = requestUsage
        self.requestModels = requestModels
    }
}

/// Reads `AntigravitySessionFacts` from a conversation database, through
/// `LiveSQLiteReader` (read-only, WAL replayed, never written — the same
/// rule as `AntigravityLiveDatabaseReader`).
///
/// The schema, as AntiGravity's 2026 builds write it:
///
/// - `steps(idx, step_type, status, metadata, error_details, step_payload, …)`.
///   `metadata` field 1 is the step's creation `Timestamp`. A user turn is
///   `step_type` 14; an agent response is 15, and its payload's field 20
///   holds the response, whose repeated field 7 is one tool call each
///   (field 2: the tool's name). Every tool then runs as a step of its own
///   type, which is why the calls are counted on the response rather than
///   by guessing which of those types are tools.
/// - `gen_metadata(idx, data)`: one model request per row, decoded by the
///   session library's `decodeTurn`.
public enum AntigravitySessionFactsReader {
    static let userStepType = 14
    static let responseStepType = 15
    /// Step types that are neither a tool nor a tool's result: the user, the
    /// agent's response, an error notice and two bookkeeping kinds.
    static let nonActionStepTypes: Set<Int> = [14, 15, 17, 23, 98]
    static let commandToolName = "run_command"

    public static func read(at url: URL) -> AntigravitySessionFacts? {
        guard url.pathExtension == "db" else { return nil }
        let steps: AntigravitySessionFacts? = LiveSQLiteReader.read(at: url) { database in
            var facts = AntigravitySessionFacts()
            var actionSteps = 0

            let counts = try LiveSQLiteReader.prepare(
                database,
                """
                SELECT step_type, COUNT(*),
                       COALESCE(SUM(CASE WHEN length(error_details) > 0 THEN 1 ELSE 0 END), 0)
                  FROM steps GROUP BY step_type
                """
            )
            defer { sqlite3_finalize(counts) }
            while true {
                let result = sqlite3_step(counts)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
                let type = Int(sqlite3_column_int64(counts, 0))
                let count = Int(sqlite3_column_int64(counts, 1))
                let failed = Int(sqlite3_column_int64(counts, 2))
                if type == userStepType { facts.promptCount += count }
                if !nonActionStepTypes.contains(type) {
                    actionSteps += count
                    facts.failedToolCount += failed
                }
            }

            let responses = try LiveSQLiteReader.prepare(
                database,
                "SELECT step_payload FROM steps WHERE step_type = \(responseStepType) ORDER BY idx"
            )
            defer { sqlite3_finalize(responses) }
            var sawCall = false
            while true {
                let result = sqlite3_step(responses)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
                guard let payload = LiveSQLiteReader.blob(responses, 0) else { continue }
                for name in toolCallNames(inResponsePayload: payload) {
                    sawCall = true
                    facts.toolCallCount += 1
                    if name == commandToolName { facts.commandCount += 1 }
                }
            }
            // A build that moved the call list still ran its tools as steps.
            if !sawCall { facts.toolCallCount = actionSteps }

            facts.firstStepAt = try stepDate(database, order: "ASC")
            facts.lastStepAt = try stepDate(database, order: "DESC")
            return facts
        }
        guard var facts = steps else { return nil }
        if case let .success(turns) = AntigravityLiveDatabaseReader.readTurns(at: url) {
            var models: [String] = []
            for turn in turns {
                facts.requestUsage = facts.requestUsage + SessionStructure.TokenUsage(
                    input: max(0, turn.inputTokens),
                    cacheWrite: 0,
                    cacheRead: max(0, turn.cacheReadTokens),
                    output: CostUsageScanner.antigravityOutputTokens(turn)
                )
                if let model = turn.model ?? turn.routedModel, !model.isEmpty, !models.contains(model) {
                    models.append(model)
                }
            }
            facts.requestModels = models
        }
        return facts
    }

    /// The tool names an agent response asked for: payload field 20, its
    /// repeated field 7, each one's field 2. A call with no readable name
    /// still counts (as an empty name).
    static func toolCallNames(inResponsePayload payload: Data) -> [String] {
        let bytes = [UInt8](payload)
        var names: [String] = []
        for response in ProtobufWireReader.fields(in: bytes) where response.number == 20 {
            guard case let .bytes(responseRange) = response.value else { continue }
            for call in ProtobufWireReader.fields(
                in: bytes, range: responseRange.startIndex..<responseRange.endIndex
            ) where call.number == 7 {
                guard case let .bytes(callRange) = call.value else { continue }
                var name = ""
                for field in ProtobufWireReader.fields(
                    in: bytes, range: callRange.startIndex..<callRange.endIndex
                ) where field.number == 2 {
                    if case let .bytes(text) = field.value, let string = String(bytes: text, encoding: .utf8) {
                        name = string
                        break
                    }
                }
                names.append(name)
            }
        }
        return names
    }

    /// The creation time in a step's `metadata`: field 1, a `Timestamp`
    /// (seconds, nanos).
    static func creationDate(inStepMetadata metadata: Data) -> Date? {
        let bytes = [UInt8](metadata)
        for field in ProtobufWireReader.fields(in: bytes) where field.number == 1 {
            guard case let .bytes(range) = field.value else { continue }
            var seconds: UInt64?
            var nanos: UInt64 = 0
            for part in ProtobufWireReader.fields(in: bytes, range: range.startIndex..<range.endIndex) {
                guard case let .varint(value) = part.value else { continue }
                if part.number == 1 { seconds = value }
                if part.number == 2 { nanos = value }
            }
            // A plausible wall-clock time only: 2001 … 2100.
            guard let seconds, seconds > 978_307_200, seconds < 4_102_444_800 else { continue }
            return Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000)
        }
        return nil
    }

    private static func stepDate(_ database: OpaquePointer, order: String) throws -> Date? {
        // A few rows from the end, in case the edge step carries no metadata.
        let statement = try LiveSQLiteReader.prepare(
            database,
            "SELECT metadata FROM steps ORDER BY idx \(order) LIMIT 8"
        )
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let blob = LiveSQLiteReader.blob(statement, 0), let date = creationDate(inStepMetadata: blob) {
                return date
            }
        }
        return nil
    }
}
