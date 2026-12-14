import Foundation

// MARK: - Speed kind

/// How much a request's output speed can be trusted, from the timing the
/// session log gave it (`UsageRequestTiming`).
///
/// - `measured`: the reply was written over observable time — its first block
///   came well before its last — so output ÷ (sent → last block) is the
///   figure the log supports.
/// - `estimated`: there is a duration but no usable first block, so the whole
///   span is used without knowing how much of it was waiting (shown `≈`).
/// - `lowerBound`: the reply landed in one write, so the span is mostly time
///   before the first token and the true speed is at least this (shown `≥`).
public enum UsageRequestSpeedKind: String, Sendable, Equatable, CaseIterable {
    case measured
    case estimated
    case lowerBound = "lower_bound"

    /// `nil` when the row has no speed at all (no duration, too short, or no
    /// output) — the same gate as `UsageRequestTiming.outputTokensPerSecond`.
    public static func classify(output: Int64, durationMs: Int64?, firstTokenMs: Int64?) -> UsageRequestSpeedKind? {
        guard let durationMs,
              UsageRequestTiming.outputTokensPerSecond(output: output, durationMs: durationMs) != nil
        else { return nil }
        guard let firstTokenMs, firstTokenMs >= 0, firstTokenMs <= durationMs else { return .estimated }
        return durationMs - firstTokenMs >= UsageRequestTiming.minimumSpeedDurationMs ? .measured : .lowerBound
    }

    /// The mark drawn before the figure.
    public var prefix: String {
        switch self {
        case .measured: ""
        case .estimated: "≈"
        case .lowerBound: "≥"
        }
    }
}

public extension UsageRequestRow {
    var speedKind: UsageRequestSpeedKind? {
        UsageRequestSpeedKind.classify(output: output, durationMs: durationMs, firstTokenMs: firstTokenMs)
    }
}

// MARK: - Search

/// What the request log knows about a session id: its title and folder, from
/// the session index. Rows whose harness writes no session id (Codex,
/// ChatGPT Work) cannot be matched by title.
public struct UsageRequestSessionInfo: Sendable, Equatable {
    public var title: String?
    public var projectPath: String?

    public init(title: String?, projectPath: String?) {
        self.title = title
        self.projectPath = projectPath
    }
}

/// A search over the request log, resolved once against what the page
/// already holds so that matching a row costs set lookups.
///
/// A row matches when the text appears in its model (raw id or canonical
/// name), its harness, its session id, or its session's title or folder.
/// Projects are matched against the range's project options and read as a
/// second, project-filtered stream (`UsageRequestMerger`), because the
/// request row carries no project of its own and Codex rows no session.
public struct UsageRequestSearchPlan: Sendable, Equatable {
    public var needle: String
    /// Raw model ids whose id or canonical name contains the text.
    public var models: Set<String>
    /// Folded project keys whose name or path contains the text.
    public var projects: [String]
    /// Session ids whose title or folder contains the text.
    public var sessionIDs: Set<String>
    /// Harnesses whose name contains the text.
    public var harnesses: Set<Harness>

    public static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    public init?(
        text: String,
        models: [String],
        projects: [UsageDashboardSnapshot.ProjectOption],
        sessions: [String: UsageRequestSessionInfo]
    ) {
        let needle = Self.normalized(text)
        guard !needle.isEmpty else { return nil }
        self.needle = needle
        func hit(_ value: String?) -> Bool {
            guard let value, !value.isEmpty else { return false }
            return Self.normalized(value).contains(needle)
        }
        self.models = Set(models.filter { hit($0) || hit(UsageModelNaming.canonicalDisplayName($0)) })
        self.projects = projects
            .filter { hit($0.name) || hit($0.path) }
            .map { UsageDashboardAggregator.projectKey($0.path) }
            .sorted()
        self.sessionIDs = Set(sessions.compactMap { id, info in
            hit(info.title) || hit(info.projectPath.map(UsageProjectIdentity.displayName(for:))) ? id : nil
        })
        self.harnesses = Set(Harness.allCases.filter { hit($0.displayName) || hit($0.rawValue) })
    }

    public func matches(_ row: UsageRequestRow) -> Bool {
        if models.contains(row.model) || harnesses.contains(row.harness) { return true }
        if Self.normalized(row.model).contains(needle) { return true }
        if let session = row.sessionId {
            if sessionIDs.contains(session) { return true }
            if Self.normalized(session).contains(needle) { return true }
        }
        return false
    }
}

// MARK: - Merged reading

/// Reads newest-first request pages from one or more keyset streams and hands
/// back their union, newest first, each row once.
///
/// A stream may carry a predicate (the search's per-row match); its pages are
/// filtered as they arrive. A row is emitted only when no stream could still
/// produce a newer one: each stream's pages are descending, so a stream that
/// has read down to position *p* can only yield rows older than *p*. The scan
/// budget bounds how many rows one call reads, so a needle that matches
/// nothing in a six-figure log returns after a bounded read and the caller
/// can offer "load more".
public actor UsageRequestMerger {
    public typealias Fetch = @Sendable (_ stream: Int, _ after: UsageRequestCursor?) async throws -> UsageRequestPage

    public struct Stream: Sendable {
        public var predicate: (@Sendable (UsageRequestRow) -> Bool)?

        public init(predicate: (@Sendable (UsageRequestRow) -> Bool)? = nil) {
            self.predicate = predicate
        }
    }

    private struct State {
        var predicate: (@Sendable (UsageRequestRow) -> Bool)?
        var buffer: [UsageRequestRow] = []
        var cursor: UsageRequestCursor?
        var started = false
        var exhausted = false
    }

    private var states: [State]
    private let fetch: Fetch
    private let pageSize: Int
    private var emitted: Set<Int64> = []

    public init(streams: [Stream], pageSize: Int = 500, fetch: @escaping Fetch) {
        self.states = streams.map { State(predicate: $0.predicate) }
        self.fetch = fetch
        self.pageSize = pageSize
    }

    /// Rows read from the ledger so far, across every stream.
    public private(set) var scannedRows = 0

    public var hasMore: Bool {
        states.contains { !$0.buffer.isEmpty || !$0.exhausted }
    }

    /// How far back the search has read every stream: every row newer than
    /// this has been read and tested. Nil before every live stream has read
    /// a page, or once all of them ran out (nothing is left unread).
    public var searchedBackTo: Date? {
        var newest: Int64?
        for state in states where !state.exhausted {
            guard state.started, let cursor = state.cursor else { return nil }
            newest = max(newest ?? cursor.ts, cursor.ts)
        }
        return newest.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    static func key(_ row: UsageRequestRow) -> UsageRequestCursor {
        UsageRequestCursor(ts: Int64(row.date.timeIntervalSince1970.rounded(.down)), id: row.id)
    }

    static func isNewer(_ lhs: UsageRequestCursor, than rhs: UsageRequestCursor) -> Bool {
        lhs.ts == rhs.ts ? lhs.id > rhs.id : lhs.ts > rhs.ts
    }

    /// Up to `count` more rows. Stops early once `scanBudget` rows have been
    /// read in this call; `hasMore` then says whether to call again.
    public func next(count: Int, scanBudget: Int = .max) async throws -> [UsageRequestRow] {
        var out: [UsageRequestRow] = []
        var scannedThisCall = 0
        while out.count < count {
            try Task.checkCancellation()
            var best: (stream: Int, key: UsageRequestCursor)?
            for (index, state) in states.enumerated() {
                guard let head = state.buffer.first else { continue }
                let key = Self.key(head)
                if best.map({ Self.isNewer(key, than: $0.key) }) ?? true { best = (index, key) }
            }
            // A stream with nothing buffered that has not run out must read
            // on while it could still hold something newer than the best head.
            let pending = states.indices.first { index in
                let state = states[index]
                guard state.buffer.isEmpty, !state.exhausted else { return false }
                guard state.started, let cursor = state.cursor, let best else { return true }
                return Self.isNewer(cursor, than: best.key)
            }
            if let pending {
                if scannedThisCall >= scanBudget { break }
                let page = try await fetch(pending, states[pending].cursor)
                scannedThisCall += max(1, page.rows.count)
                scannedRows += page.rows.count
                var state = states[pending]
                state.started = true
                state.cursor = page.nextCursor
                state.exhausted = page.nextCursor == nil
                state.buffer.append(contentsOf: state.predicate.map { predicate in page.rows.filter(predicate) } ?? page.rows)
                states[pending] = state
                continue
            }
            guard let best else { break }
            let row = states[best.stream].buffer.removeFirst()
            if emitted.insert(row.id).inserted { out.append(row) }
        }
        return out
    }
}

// MARK: - CSV export

/// One exported request with what the page resolved for it.
public struct UsageRequestExportRow: Sendable, Equatable {
    public var row: UsageRequestRow
    public var sessionTitle: String?
    public var projectPath: String?

    public init(row: UsageRequestRow, sessionTitle: String? = nil, projectPath: String? = nil) {
        self.row = row
        self.sessionTitle = sessionTitle
        self.projectPath = projectPath
    }
}

/// The request log as RFC 4180 CSV.
///
/// The header row is a set of stable identifiers, not translated, so a sheet
/// built on one export keeps working on the next. Free text — titles and
/// paths — has e-mail addresses masked through `EmailMasker` and the home
/// directory written as `~`, the same rule as the Markdown session export.
/// A text cell that a spreadsheet would read as a formula is prefixed with
/// `'`. The document starts with a UTF-8 byte-order mark so a spreadsheet
/// app opens non-ASCII titles as UTF-8.
public enum UsageRequestCSV {
    public static let columns = [
        "timestamp", "harness", "model", "project", "session_title", "session_id",
        "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "total_tokens",
        "cost_usd", "service_tier", "duration_ms", "first_token_ms",
        "output_tokens_per_second", "speed_kind", "status",
    ]

    /// Exports stop here; the caller says so.
    public static let rowLimit = 200_000

    public static func document(_ rows: [UsageRequestExportRow], homeDirectory: String, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        let hasDevices = rows.contains { $0.row.deviceID != nil }
        let header = hasDevices ? columns + ["device"] : columns
        var lines = [header.joined(separator: ",")]
        lines.reserveCapacity(rows.count + 1)
        for entry in rows {
            let row = entry.row
            let speed = row.outputTokensPerSecond
            var fields: [String] = [
                formatter.string(from: row.date),
                text(row.harness.displayName, homeDirectory: homeDirectory),
                text(row.model, homeDirectory: homeDirectory),
                text(row.syncedProjectPath ?? entry.projectPath ?? "", homeDirectory: homeDirectory),
                text(entry.sessionTitle ?? "", homeDirectory: homeDirectory),
                text(row.sessionId ?? "", homeDirectory: homeDirectory),
                String(row.freshInput),
                String(row.output),
                String(row.cacheRead),
                String(row.cacheCreation),
                String(row.totalTokens),
                row.costMicros.map(usd) ?? "",
                text(row.serviceTier ?? "", homeDirectory: homeDirectory),
                row.durationMs.map(String.init) ?? "",
                row.firstTokenMs.map(String.init) ?? "",
                speed.map { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? "",
                row.speedKind?.rawValue ?? "",
                row.status?.rawValue ?? "",
            ]
            if hasDevices { fields.append(text(row.deviceID ?? "", homeDirectory: homeDirectory)) }
            lines.append(fields.map(escape).joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Micro-dollars as a plain decimal with six places.
    static func usd(_ micros: Int64) -> String {
        let sign = micros < 0 ? "-" : ""
        let magnitude = micros.magnitude
        let fraction = String(magnitude % 1_000_000)
        return "\(sign)\(magnitude / 1_000_000).\(String(repeating: "0", count: 6 - fraction.count))\(fraction)"
    }

    /// A free-text cell: e-mails masked, home written as `~`, a leading
    /// formula character neutralised.
    public static func text(_ value: String, homeDirectory: String) -> String {
        var value = maskingEmails(in: value)
        if !homeDirectory.isEmpty {
            value = SessionMarkdownExport.abbreviatingHome(value, homeDirectory: homeDirectory)
        }
        if let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) {
            value = "'" + value
        }
        return value
    }

    /// Quote a field when it holds a comma, a quote or a line break.
    public static func escape(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static let emailPattern = try? NSRegularExpression(
        pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}"
    )

    /// Every e-mail address inside `text`, masked by `EmailMasker`.
    public static func maskingEmails(in text: String) -> String {
        guard text.contains("@"), let pattern = emailPattern else { return text }
        let source = text as NSString
        var output = ""
        var cursor = 0
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            output += EmailMasker.mask(source.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        output += source.substring(from: cursor)
        return output
    }

    /// `vibe-bar-requests-YYYY-MM-DD.csv`, the date in POSIX form.
    public static func suggestedFileName(now: Date, calendar: Calendar = UsageDashboardCalendar.local) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return "vibe-bar-requests-\(formatter.string(from: now)).csv"
    }
}

// MARK: - Cancellable export write

/// A cancellation a synchronous write can poll from any thread: set from a
/// task's cancellation handler, read between the write's steps.
public final class UsageExportCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

extension UsageRequestCSV {
    /// Writes `text` to the file the user chose, and only if the export is
    /// still wanted once it is fully written.
    ///
    /// The document goes to a hidden temporary file beside `url` first (same
    /// directory, so the final step is a rename on one volume); then
    /// `isCancelled` is asked, and only an export still wanted is moved over
    /// `url` in one step. A cancelled export removes its temporary file and
    /// throws `CancellationError`, leaving `url` as it was. Once the move has
    /// happened the file is in place: a cancellation after that is too late,
    /// and the caller reports the export as saved.
    public static func write(_ text: String, to url: URL, isCancelled: () -> Bool) throws {
        let fileManager = FileManager.default
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).partial")
        do {
            try Data(text.utf8).write(to: temporary, options: .withoutOverwriting)
            if isCancelled() { throw CancellationError() }
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }
}
