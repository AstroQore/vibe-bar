import CryptoKit
import Foundation

/// Reads chatgpt.com's daily Codex usage analytics
/// (`/backend-api/wham/usage/daily-token-usage-breakdown`) with the same
/// bearer credential and headers `CodexQuotaAdapter` sends to `/wham/usage`.
/// It never reads a credential itself and never uses a cookie: the adapter
/// hands it the token it already resolved (and refreshed) for the quota.
public enum CodexUsageBreakdownFetcher {
    static let endpoint = "https://chatgpt.com/backend-api/wham/usage/daily-token-usage-breakdown"
    /// The longest range chatgpt.com's own page asks for.
    public static let dayRange = 30
    static let maxResponseBytes = 2 * 1024 * 1024

    public static func request(accessToken: String, accountId: String?, now: Date) -> URLRequest {
        let (start, end) = range(now: now)
        var components = URLComponents(string: endpoint)!
        components.queryItems = [
            URLQueryItem(name: "start_date", value: start),
            URLQueryItem(name: "end_date", value: end),
            URLQueryItem(name: "group_by", value: "day")
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.timeoutInterval = 15
        return request
    }

    /// Inclusive UTC calendar days: the last `dayRange` days, today included.
    static func range(now: Date) -> (start: String, end: String) {
        (CodexUsageBreakdownSummarizer.utcDay(now.addingTimeInterval(-Double(dayRange - 1) * 86_400)),
         CodexUsageBreakdownSummarizer.utcDay(now))
    }

    public static func fetch(
        accessToken: String,
        accountId: String?,
        session: URLSession,
        now: Date = Date()
    ) async throws -> CodexUsageBreakdownPayload {
        let request = request(accessToken: accessToken, accountId: accountId, now: now)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            SafeLog.net("Codex usage breakdown fetch failed: \(SafeLog.sanitize(error.localizedDescription))")
            throw mapURLError(error)
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case .some(200): break
        case .some(401), .some(403): throw QuotaError.needsLogin
        case .some(429): throw QuotaError.rateLimited
        case .some(let code): throw QuotaError.unknown("HTTP \(code)")
        case .none: throw QuotaError.unknown("no HTTP response")
        }
        guard data.count <= maxResponseBytes else { throw QuotaError.parseFailure("usage breakdown too large") }
        let (start, end) = range(now: now)
        return try CodexUsageBreakdownParser.parse(data: data, startDate: start, endDate: end)
    }
}

/// The last good daily breakdown per account, and the throttle on reading it.
///
/// Analytics, not a live meter: a quota refresh asks this store, which reads
/// the service at most once per `refreshInterval` per account (and again when
/// the UTC day turns, so today's row exists), backs off for
/// `retryAfterFailure` after a failed read, and otherwise answers from the
/// copy it has. A failure never produces zeros — it produces the kept copy
/// marked stale, or nothing when there has never been one.
///
/// The copy lives in `~/.vibebar/codex_usage_breakdown.json` through
/// `LastGoodStateFile`, keyed by a hash of the account id. Only the service's
/// numbers and enum keys are kept — no token, email or account id.
public actor CodexUsageBreakdownStore {
    public static let shared = CodexUsageBreakdownStore(fileURL: nil)

    static let refreshInterval: TimeInterval = 20 * 60
    static let retryAfterFailure: TimeInterval = 20 * 60
    /// A copy older than this reads as stale even without a failure.
    static let staleAfter: TimeInterval = 2 * 3_600
    static let maxAccounts = 8
    static let maxFileBytes = 8 * 1024 * 1024

    struct Entry: Codable, Equatable {
        var payload: CodexUsageBreakdownPayload
        var fetchedAt: Date
    }

    struct Document: Codable, Equatable {
        var schemaVersion: Int = 1
        var accounts: [String: Entry] = [:]
    }

    public struct Resolved: Sendable, Equatable {
        public let payload: CodexUsageBreakdownPayload
        public let fetchedAt: Date
        public let isStale: Bool
    }

    private let explicitURL: URL?
    private var file: LastGoodStateFile?
    private var document: Document?
    /// The file is there but neither it nor its backup decodes: keep this
    /// session's reads in memory and leave the file alone.
    private var fileUnreadable = false
    /// In memory only: a relaunch may try again at once.
    private var lastAttemptAt: [String: Date] = [:]
    private var lastAttemptFailed: [String: Bool] = [:]

    /// `fileURL: nil` resolves `VibeBarLocalStore.codexUsageBreakdownURL` on
    /// first use, so the demo-home override in force at that time applies.
    public init(fileURL: URL?) {
        explicitURL = fileURL
    }

    public func resolve(
        accountKey: String,
        now: Date = Date(),
        fetch: @Sendable () async throws -> CodexUsageBreakdownPayload
    ) async -> Resolved? {
        let key = Self.hashedKey(accountKey)
        let kept = loadDocument().accounts[key]
        if Self.shouldFetch(kept: kept, lastAttempt: lastAttemptAt[key],
                            lastFailed: lastAttemptFailed[key] ?? false, now: now) {
            lastAttemptAt[key] = now
            do {
                let payload = try await fetch()
                lastAttemptFailed[key] = false
                let entry = Entry(payload: payload, fetchedAt: now)
                store(entry, key: key)
                return Resolved(payload: payload, fetchedAt: now, isStale: false)
            } catch {
                lastAttemptFailed[key] = true
                SafeLog.net("Codex usage breakdown unavailable; keeping the last copy")
            }
        }
        guard let entry = loadDocument().accounts[key] else { return nil }
        let failed = lastAttemptFailed[key] ?? false
        return Resolved(
            payload: entry.payload,
            fetchedAt: entry.fetchedAt,
            isStale: failed || now.timeIntervalSince(entry.fetchedAt) > Self.staleAfter
        )
    }

    static func shouldFetch(kept: Entry?, lastAttempt: Date?, lastFailed: Bool, now: Date) -> Bool {
        // A new UTC day has a row the kept copy cannot have. It skips the
        // ordinary wait once — the next successful read is from today — but
        // never the back-off after a failure.
        let dayTurned = kept.map {
            CodexUsageBreakdownSummarizer.utcDay($0.fetchedAt) != CodexUsageBreakdownSummarizer.utcDay(now)
        } ?? false
        if let lastAttempt, now >= lastAttempt {
            let since = now.timeIntervalSince(lastAttempt)
            if lastFailed {
                if since < retryAfterFailure { return false }
            } else if since < refreshInterval, !dayTurned {
                return false
            }
        }
        guard let kept else { return true }
        if now.timeIntervalSince(kept.fetchedAt) >= refreshInterval || now < kept.fetchedAt { return true }
        return dayTurned
    }

    static func hashedKey(_ accountKey: String) -> String {
        SHA256.hash(data: Data(accountKey.utf8)).map { String(format: "%02x", $0) }.joined().prefix(24).description
    }

    // MARK: - File

    private func stateFile() -> LastGoodStateFile {
        if let file { return file }
        let made = LastGoodStateFile(url: explicitURL ?? VibeBarLocalStore.codexUsageBreakdownURL,
                                     maxBytes: Self.maxFileBytes)
        file = made
        return made
    }

    private func loadDocument() -> Document {
        if let document { return document }
        var file = stateFile()
        let read = file.read { try JSONDecoder().decode(Document.self, from: $0) }
        self.file = file
        fileUnreadable = read.isUnreadable
        let loaded = read.value ?? Document()
        document = loaded
        return loaded
    }

    private func store(_ entry: Entry, key: String) {
        var doc = loadDocument()
        doc.accounts[key] = entry
        if doc.accounts.count > Self.maxAccounts {
            let keep = doc.accounts.sorted { $0.value.fetchedAt > $1.value.fetchedAt }.prefix(Self.maxAccounts)
            doc.accounts = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        document = doc
        guard !fileUnreadable else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(doc) else { return }
        var file = stateFile()
        do {
            try VibeBarLocalStore.ensureDirectory(file.url.deletingLastPathComponent())
            try file.write(data) { (try? JSONDecoder().decode(Document.self, from: $0)) != nil }
        } catch {
            SafeLog.warn("Could not save the Codex usage breakdown: \(SafeLog.sanitize(error.localizedDescription))")
        }
        self.file = file
    }
}
