import Foundation

/// The model layer's daily counters and its last error, persisted in
/// `~/.vibebar/model_usage.json`.
///
/// Counts and categories only. No prompt, response, key, URL or model
/// output is ever part of this value, so nothing in the file can leak what
/// was sent.
public struct ModelUsageState: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// Local calendar day the counters belong to, `yyyy-MM-dd`.
    public var day: String
    /// Requests sent today, failed ones included.
    public var requests: Int
    /// Input plus output tokens the providers reported today.
    public var tokens: Int
    /// Calls refused today because a budget was spent.
    public var refusedByBudget: Int
    public var lastError: LastError?

    public struct LastError: Codable, Equatable, Sendable {
        /// `ModelCallError.category`.
        public var category: String
        public var status: Int?
        public var at: Date
        /// `ModelUse.rawValue` of the failed call, or `test`.
        public var use: String

        public init(category: String, status: Int?, at: Date, use: String) {
            self.category = category
            self.status = status
            self.at = at
            self.use = use
        }
    }

    public init(
        day: String,
        requests: Int = 0,
        tokens: Int = 0,
        refusedByBudget: Int = 0,
        lastError: LastError? = nil
    ) {
        self.version = Self.currentVersion
        self.day = day
        self.requests = requests
        self.tokens = tokens
        self.refusedByBudget = refusedByBudget
        self.lastError = lastError
    }

    /// The same state carried into `day`: counters reset on a new day, the
    /// last error kept so the Settings page can still say what happened.
    public func rolledOver(to day: String) -> ModelUsageState {
        guard day != self.day else { return self }
        return ModelUsageState(day: day, lastError: lastError)
    }

    /// `yyyy-MM-dd` in the given time zone. POSIX locale: this is a file
    /// key, not something a person reads.
    public static func dayKey(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// Reads and writes `model_usage.json` through `LastGoodStateFile` (0600,
/// atomic, the previous good generation kept as `.bak`), skipping a write
/// whose bytes would not change.
///
/// The counters cannot be rebuilt — they are what keeps today's budget — so
/// this follows the state-file rule in AGENTS.md § 5: a file that is there
/// but cannot be read (and has no usable `.bak`) is *unknown*, not empty.
/// `load()` reports it as `.unreadable` and suspends writing; the gateway then
/// refuses budgeted calls for the rest of that day instead of starting from
/// zero, and the file is left exactly as it is until `resumeWrites()` (a new
/// day). When writing does resume, the unreadable file is quarantined as
/// `.bad-<time>` before it is replaced, never silently overwritten.
public final class ModelUsageStateStore: @unchecked Sendable {
    public static let fileName = "model_usage.json"
    /// The file is a few hundred bytes; anything far larger is corrupt.
    static let maxBytes = 64 * 1024

    public let url: URL
    private let base: URL
    private let lock = NSLock()
    private var file: LastGoodStateFile
    private var lastWritten: ModelUsageState?
    private var writesSuspended = false
    /// How many times the file was actually written. Tests use it to prove
    /// an unchanged state costs no disk write.
    public private(set) var writeCount = 0

    public convenience init() {
        self.init(homeDirectory: RealHomeDirectory.path)
    }

    /// Explicit-home variant, for tests and demo trees (AGENTS.md § 6.4).
    public init(homeDirectory: String) {
        self.base = VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
        self.url = base.appendingPathComponent(Self.fileName)
        self.file = LastGoodStateFile(url: url, maxBytes: Self.maxBytes)
    }

    /// `.missing` is a legitimate fresh start; `.unreadable` suspends writes
    /// until `resumeWrites()`.
    public func load() -> StateFileRead<ModelUsageState> {
        lock.lock()
        defer { lock.unlock() }
        let result = file.read { try Self.decoder.decode(ModelUsageState.self, from: $0) }
        switch result {
        case let .loaded(state), let .recovered(state):
            lastWritten = state
            writesSuspended = false
        case .missing:
            writesSuspended = false
        case .unreadable:
            writesSuspended = true
        }
        return result
    }

    /// `true` while the file on disk is unknown and must not be replaced.
    public var isWriteSuspended: Bool {
        lock.lock()
        defer { lock.unlock() }
        return writesSuspended
    }

    /// Allows writes again after an `.unreadable` load. The next write
    /// quarantines the unreadable file (`LastGoodStateFile`) and replaces it.
    public func resumeWrites() {
        lock.lock()
        writesSuspended = false
        lock.unlock()
    }

    /// Writes `state` unless it equals what was last read or written, or the
    /// file is unknown. Best effort: a state file that cannot be written must
    /// never fail the call it describes.
    public func save(_ state: ModelUsageState) {
        lock.lock()
        defer { lock.unlock() }
        guard !writesSuspended, state != lastWritten else { return }
        do {
            let data = try Self.encoder.encode(state)
            try VibeBarLocalStore.ensureDirectory(base)
            try file.write(data) { (try? Self.decoder.decode(ModelUsageState.self, from: $0)) != nil }
            lastWritten = state
            writeCount += 1
        } catch {
            SafeLog.warn("model usage state not persisted: \(SafeLog.sanitize(String(describing: type(of: error))))")
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
