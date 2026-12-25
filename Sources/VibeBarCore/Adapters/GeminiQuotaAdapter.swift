import Foundation

/// Google Gemini partial-primary usage adapter.
///
/// Live quota is intentionally Web-only: imported `gemini.google.com`
/// cookies are routed through `GeminiWebQuotaFetcher`. Local Gemini CLI
/// telemetry and chat-history files still feed historical cost/usage
/// scanning, but `~/.gemini/oauth_creds.json` is no longer used for
/// quota fetching.
public struct GeminiQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .gemini

    /// How often a `.needsLogin` may spend one extra retry on an unchanged
    /// cookie header. See `forcedReimportGate` for why that retry exists.
    static let forcedReimportInterval: TimeInterval = 3_600

    private let session: URLSession
    private let recipeURL: URL
    private let now: @Sendable () -> Date
    private let cookieHeader: @Sendable () throws -> String
    private let browserCookieImporter: @Sendable () -> [GeminiBrowserCookieImporter.Result]
    private let storeCookieHeader: @Sendable (String) -> Void
    private let webFallback: (@Sendable (AccountIdentity, String) async throws -> AccountQuota)?
    /// Reference type on purpose: the adapter is a value, `QuotaService` keeps
    /// one instance for the process lifetime, and this rate limit is a
    /// within-session guard rather than user state — nothing here reaches disk.
    private let forcedReimportGate = GeminiForcedReimportGate()

    public init(
        session: URLSession = .shared,
        homeDirectory: String = RealHomeDirectory.path,
        now: @escaping @Sendable () -> Date = { Date() },
        cookieHeader: @escaping @Sendable () throws -> String = {
            try GeminiWebCookieStore.readCookieHeader()
        },
        browserCookieImporter: @escaping @Sendable () -> [GeminiBrowserCookieImporter.Result] = {
            GeminiBrowserCookieImporter.importCandidatesFromBrowsers(allowKeychainPrompt: false)
        },
        storeCookieHeader: @escaping @Sendable (String) -> Void = { header in
            try? GeminiWebCookieStore.writeCookieHeader(header, source: .browser)
        },
        webFallback: (@Sendable (AccountIdentity, String) async throws -> AccountQuota)? = nil
    ) {
        self.storeCookieHeader = storeCookieHeader
        self.session = session
        self.recipeURL = GeminiWebUsageRecipeStore.fileURL(homeDirectory: homeDirectory)
        self.now = now
        self.cookieHeader = cookieHeader
        self.browserCookieImporter = browserCookieImporter
        self.webFallback = webFallback
    }

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        guard account.source == .webCookie else {
            throw QuotaError.unknown("Gemini live quota supports only imported gemini.google.com cookies.")
        }
        let header: String
        do {
            header = try cookieHeader()
        } catch {
            throw QuotaError.noCredential
        }
        let fetcher = GeminiWebQuotaFetcher(session: session, now: now) { [recipeURL] in
            GeminiWebUsageRecipeStore.load(from: recipeURL)
        }
        let snapshot: GeminiWebQuotaSnapshot
        do {
            snapshot = try await fetcher.fetch(cookieHeader: header)
        } catch let initialError {
            if initialError as? QuotaError == GeminiWebQuotaFetcher.trafficVerificationError {
                throw initialError
            }
            // Google rotates the browser session more often than Vibe Bar's
            // persisted Keychain copy. Refresh it directly from an installed
            // browser once before surfacing a login error; this keeps the
            // source purely gemini.google.com and never falls back to CLI
            // OAuth quota.
            //
            // Every readable store is a candidate, not just the first: a
            // second browser or an old profile often holds a Google session
            // that has since been signed out, and it can sort ahead of the
            // one still in use. A candidate answered `.needsLogin` is set
            // aside for an hour so a dead store costs one request per hour
            // rather than one per refresh.
            let candidates = browserCookieImporter()
            SafeLog.net("Gemini stored session failed (\((initialError as? QuotaError)?.logSafeMessage ?? "error")); \(candidates.count) browser session(s) to try")
            let currentTime = now()
            var calibrationLoginError: Error?
            for imported in candidates where imported.header != header {
                guard !forcedReimportGate.isRejected(
                    imported.header,
                    now: currentTime,
                    interval: Self.forcedReimportInterval
                ) else { continue }
                do {
                    let refreshed = try await fetcher.fetch(cookieHeader: imported.header)
                    storeCookieHeader(imported.header)
                    return quota(from: refreshed, for: account)
                } catch {
                    if isRecoverableLoginFailure(error) {
                        forcedReimportGate.reject(imported.header, now: currentTime)
                        continue
                    }
                    if shouldCalibrate(error), let webFallback {
                        do {
                            let calibrated = try await webFallback(account, imported.header)
                            storeCookieHeader(imported.header)
                            return calibrated
                        } catch QuotaError.needsLogin {
                            forcedReimportGate.reject(imported.header, now: currentTime)
                            calibrationLoginError = QuotaError.needsLogin
                            continue
                        }
                    }
                    throw error
                }
            }
            let imported = candidates.first { $0.header == header } ?? candidates.first
            // The header-changed short circuit above is the only self-heal
            // there was, and `AppEnvironment` skips its background importer
            // whenever *any* header exists — so an account that started
            // answering `.needsLogin` had no path back on its own. `/usage`
            // also serves a logged-out shell for a session that is still
            // valid (edge-cached or soft rate limited), which lands here
            // looking identical. Spend one extra attempt an hour on it; a
            // transient shell recovers, and a genuinely dead cookie costs two
            // requests per hour instead of two per refresh.
            if let imported,
               isRecoverableLoginFailure(initialError),
               forcedReimportGate.consume(
                   accountId: account.id,
                   now: now(),
                   interval: Self.forcedReimportInterval
               ),
               let refreshed = try? await fetcher.fetch(cookieHeader: imported.header) {
                storeCookieHeader(imported.header)
                return quota(from: refreshed, for: account)
            }
            if shouldCalibrate(initialError), let webFallback {
                return try await webFallback(account, header)
            }
            throw calibrationLoginError ?? initialError
        }
        return quota(from: snapshot, for: account)
    }

    public static func isGoogleSignInURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host?.lowercased() == "accounts.google.com" else { return false }
        let path = url.path.lowercased().split(separator: "/")
        return path.contains("signin") || path.contains("servicelogin")
            || path.contains("accountchooser") || path.contains("interactivelogin")
    }

    private func quota(
        from snapshot: GeminiWebQuotaSnapshot,
        for account: AccountIdentity
    ) -> AccountQuota {
        return AccountQuota(
            accountId: account.id,
            tool: .gemini,
            buckets: snapshot.buckets,
            plan: snapshot.planName ?? account.plan,
            email: snapshot.email,
            queriedAt: now(),
            error: nil
        )
    }

    private func isRecoverableLoginFailure(_ error: Error) -> Bool {
        (error as? QuotaError) == .needsLogin
    }

    private func shouldCalibrate(_ error: Error) -> Bool {
        guard let quotaError = error as? QuotaError else { return false }
        switch quotaError {
        case .parseFailure:
            return true
        case .network(let message):
            // Transport failures should surface immediately. Only an HTTP
            // response from the private RPC itself indicates a likely rotated
            // route/argument that WebKit can learn.
            return message.contains("Gemini Web batchexecute HTTP")
        case .noCredential, .needsLogin, .credentialRejected,
             .accessProtection, .httpStatus, .rateLimited, .exitRegionBlocked, .openCodeGoSubscriptionRequired, .cursorSessionEncrypted, .notImplemented, .unknown:
            return false
        }
    }
}

/// Per-account clock for the adapter's forced `.needsLogin` retry. In memory
/// only, and never consulted for anything a user can see.
final class GeminiForcedReimportGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastForcedAt: [String: Date] = [:]
    private var rejectedAt: [String: Date] = [:]

    /// Remember that the live endpoint answered this header as logged out.
    func reject(_ header: String, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        rejectedAt[header] = now
    }

    /// Whether `header` was rejected within `interval`. Expiry matters: the
    /// same header can be served a logged-out shell transiently.
    func isRejected(_ header: String, now: Date, interval: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let at = rejectedAt[header] else { return false }
        if now.timeIntervalSince(at) < interval { return true }
        rejectedAt.removeValue(forKey: header)
        return false
    }

    /// Returns true at most once per `interval` per account, recording the
    /// attempt as it does.
    func consume(accountId: String, now: Date, interval: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let last = lastForcedAt[accountId], now.timeIntervalSince(last) < interval {
            return false
        }
        lastForcedAt[accountId] = now
        return true
    }
}

// MARK: - Response parsing

enum GeminiResponseParser {
    struct Snapshot {
        var buckets: [QuotaBucket]
        var planName: String?
        var email: String?
    }

    static func parse(data: Data, email: String?, now: Date) throws -> Snapshot {
        let response: GeminiAPIResponse
        do {
            response = try JSONDecoder().decode(GeminiAPIResponse.self, from: data)
        } catch {
            throw QuotaError.parseFailure("Gemini quota response not parseable: \(error.localizedDescription)")
        }

        guard let raw = response.buckets, !raw.isEmpty else {
            throw QuotaError.parseFailure("Gemini returned no quota buckets.")
        }

        // Group by model. For each model, keep the row with the
        // lowest remainingFraction — that's typically the input-token
        // bucket and is the user's actual bottleneck.
        var byModel: [String: (fraction: Double, resetString: String?)] = [:]
        for bucket in raw {
            guard let modelId = bucket.modelId,
                  let fraction = bucket.remainingFraction else { continue }
            if let existing = byModel[modelId], existing.fraction <= fraction { continue }
            byModel[modelId] = (fraction, bucket.resetTime)
        }

        // Gemini's reset times can come in either ISO8601 with or
        // without fractional seconds. Try both formatters.
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plainISO = ISO8601DateFormatter()
        plainISO.formatOptions = [.withInternetDateTime]

        let buckets = byModel
            .sorted { $0.key < $1.key }
            .map { (modelId: String, info: (fraction: Double, resetString: String?)) in
                let resetAt = info.resetString.flatMap { raw in
                    withFractional.date(from: raw) ?? plainISO.date(from: raw)
                }
                return QuotaBucket(
                    id: modelId,
                    title: prettyModelName(modelId),
                    shortLabel: shortLabel(for: modelId),
                    usedPercent: max(0, min(100, (1 - info.fraction) * 100)),
                    resetAt: resetAt,
                    rawWindowSeconds: nil,
                    groupTitle: prettyModelName(modelId)
                )
            }

        return Snapshot(buckets: buckets, planName: nil, email: email)
    }

    static func prettyModelName(_ id: String) -> String {
        let lower = id.lowercased()
        let version = extractGeminiVersion(from: lower)
        let suffix = version.isEmpty ? "" : " \(version)"
        if lower.contains("flash-lite") { return "Flash Lite\(suffix)" }
        if lower.contains("flash")      { return "Flash\(suffix)" }
        if lower.contains("pro")        { return "Pro\(suffix)" }
        if lower.contains("ultra")      { return "Ultra\(suffix)" }
        return id
    }

    static func shortLabel(for id: String) -> String {
        let lower = id.lowercased()
        let version = extractGeminiVersion(from: lower)
        let suffix = version.isEmpty ? "" : " \(version)"
        if lower.contains("flash-lite") { return "Lite\(suffix)" }
        if lower.contains("flash")      { return "Flash\(suffix)" }
        if lower.contains("pro")        { return "Pro\(suffix)" }
        if lower.contains("ultra")      { return "Ultra\(suffix)" }
        return id
    }

    /// Best-effort version extractor for Gemini model identifiers.
    /// Handles `"gemini-2.5-flash-lite"`, `"gemini-3-pro"`,
    /// `"models/gemini-3.0-pro"` → `"2.5"` / `"3"` / `"3.0"`. Returns
    /// `""` when no version segment is recognisable so callers can
    /// fall back to the plain family name.
    static func extractGeminiVersion(from id: String) -> String {
        let pattern = #"gemini[-_/]?(\d+(?:\.\d+)?)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)),
              let range = Range(match.range(at: 1), in: id) else {
            return ""
        }
        return String(id[range])
    }
}

// MARK: - Wire types

private struct GeminiAPIResponse: Decodable {
    let buckets: [GeminiAPIBucket]?
}

private struct GeminiAPIBucket: Decodable {
    let remainingFraction: Double?
    let resetTime: String?
    let modelId: String?
    let tokenType: String?
}
