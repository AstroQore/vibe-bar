import Foundation

/// Google AntiGravity (local language-server) live-quota adapter.
///
/// Auth flow has no remote credential — it discovers the locally
/// running AntiGravity language-server process, parses its CSRF tokens
/// and ports, then POSTs to a localhost HTTPS endpoint protected by
/// `X-Codeium-Csrf-Token`. The discovery + transport now live in the
/// shared `AntigravityLanguageServerClient`; this adapter reads the
/// grouped `RetrieveUserQuotaSummary` payload for the four real quota
/// lanes and uses `GetUserStatus` only to attach account identity and
/// keep the model-label cache fresh. The cost-scanner reuses the client
/// for the `GetCascadeTrajectoryGeneratorMetadata` call.
public struct AntigravityQuotaAdapter: QuotaAdapter {
    public let tool: ToolType = .antigravity

    private let timeout: TimeInterval
    private let now: @Sendable () -> Date
    private let usageModeProvider: @Sendable () -> AntigravityUsageMode

    public init(
        timeout: TimeInterval = 8,
        now: @escaping @Sendable () -> Date = { Date() },
        usageMode: (@Sendable () -> AntigravityUsageMode)? = nil
    ) {
        self.timeout = timeout
        self.now = now
        self.usageModeProvider = usageMode ?? { Self.resolveUsageMode() }
    }

    private static let userStatusPath =
        "/exa.language_server_pb.LanguageServerService/GetUserStatus"
    private static let quotaSummaryPath =
        "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"

    public func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        // The planner collapses every mode to `[.localProbe]` until the
        // Antigravity Cloud spike flips `antigravityWebSourceAvailable`
        // (see `PrimaryProviderSourcePlanner`). The loop is the seam that
        // keeps adding the web source a one-line change.
        var lastError: Error = QuotaError.noCredential
        for source in AntigravitySourcePlanner.resolve(mode: usageModeProvider())
        where source == .localProbe {
            do {
                return try await fetchWithLocalSources(for: account)
            } catch {
                lastError = error
            }
        }
        throw mapURLError(lastError)
    }

    private func fetchWithLocalProbe() async throws -> AntigravityResponseParser.Snapshot {
        let client = AntigravityLanguageServerClient(timeout: timeout)
        let endpoints = try await client.connectedEndpoints()
        var lastError: Error?
        var bestSnapshot: AntigravityResponseParser.Snapshot?
        for endpoint in endpoints {
            do {
                let snapshot = try await Self.fetchLocalSnapshot { path, body in
                    try await client.postLocal(endpoint: endpoint, path: path, body: body)
                }
                // A complete answer ends the walk; there is nothing a further
                // endpoint could add.
                if Self.hasCompleteSharedQuota(snapshot.buckets) { return snapshot }
                if bestSnapshot.map({ snapshot.buckets.count > $0.buckets.count }) ?? true {
                    bestSnapshot = snapshot
                }
            } catch {
                lastError = error
                continue
            }
        }
        if let bestSnapshot { return bestSnapshot }
        throw mapError(lastError)
    }

    /// Prefer the desktop language server when it has all four shared lanes;
    /// otherwise ask the installed `agy` CLI for its richer local summary.
    /// A partial desktop result remains the fallback if `agy` is unavailable.
    ///
    /// Both sources speak `AntigravityResponseParser.Snapshot`, so the merge
    /// happens there and exactly once — see `Snapshot.merging`.
    private func fetchWithLocalSources(for account: AccountIdentity) async throws -> AccountQuota {
        var desktop: AntigravityResponseParser.Snapshot?
        var desktopError: Error?
        do {
            let snapshot = try await fetchWithLocalProbe()
            if Self.hasCompleteSharedQuota(snapshot.buckets) {
                return accountQuota(snapshot: snapshot, account: account)
            }
            desktop = snapshot
        } catch {
            desktopError = error
        }

        do {
            let cli = try await AntigravityCLIQuotaFetcher.fetch()
            return accountQuota(snapshot: Self.mergingCLI(cli, into: desktop), account: account)
        } catch let cliError {
            if let desktop { return accountQuota(snapshot: desktop, account: account) }
            throw Self.preferredLocalSourceError(
                desktopError: desktopError.map { mapError($0) },
                cliError: mapError(cliError)
            )
        }
    }

    /// A missing desktop process is expected and must not hide an actionable
    /// error from the installed CLI. Neither may a desktop build that keeps
    /// its token private, unless there is no CLI to ask instead. Any other
    /// desktop failure still wins because it came from the preferred source.
    static func preferredLocalSourceError(
        desktopError: QuotaError?,
        cliError: QuotaError
    ) -> QuotaError {
        guard let desktopError, desktopError != .noCredential else { return cliError }
        if desktopError == AntigravityLanguageServerClient.tokenUnavailableError, cliError != .noCredential {
            return cliError
        }
        return desktopError
    }

    static func mergingCLI(_ cli: AntigravityResponseParser.Snapshot,
                           into desktop: AntigravityResponseParser.Snapshot?) -> AntigravityResponseParser.Snapshot {
        guard let desktop else { return cli }
        var merged = desktop.merging(cli)
        let desktopIDs = Set(desktop.buckets.map(\.id))
        merged.emailCoversAllBuckets = !merged.buckets.contains { !desktopIDs.contains($0.id) }
        return merged
    }

    private func accountQuota(
        snapshot: AntigravityResponseParser.Snapshot,
        account: AccountIdentity
    ) -> AccountQuota {
        // Keep the id → label map fresh so the cost scanner can resolve
        // placeholder model ids to real names and rates.
        AntigravityModelLabelStore.merge(snapshot.modelLabels)
        var quota = AccountQuota(
            accountId: account.id,
            tool: .antigravity,
            buckets: snapshot.buckets,
            plan: snapshot.planName,
            email: snapshot.email,
            queriedAt: now(),
            error: nil
        )
        quota.emailCoversAllBuckets = snapshot.emailCoversAllBuckets
        return quota
    }

    static func hasCompleteSharedQuota(_ buckets: [QuotaBucket]) -> Bool {
        Set(buckets.map(\.id)).isSuperset(of: QuotaSummarySlot.displayOrder.map(\.id))
    }

    /// Fetch the grouped quota payload first, then attach identity on a
    /// best-effort basis. Keeping this seam independent from process discovery
    /// makes the endpoint contract and request order unit-testable.
    static func fetchLocalSnapshot(
        request: (_ path: String, _ body: Data) async throws -> Data
    ) async throws -> AntigravityResponseParser.Snapshot {
        var quotaSnapshot: AntigravityResponseParser.Snapshot?
        var quotaError: Error?
        do {
            let quotaData = try await request(
                Self.quotaSummaryPath,
                Data(#"{"forceRefresh":true}"#.utf8)
            )
            quotaSnapshot = try AntigravityResponseParser.parseQuotaSummary(data: quotaData)
        } catch {
            // When a weekly pool is exhausted some server builds omit the
            // entire summary group. GetUserStatus can still expose the live
            // per-model five-hour lane, so do not return before asking it.
            quotaError = error
        }

        let identitySnapshot: AntigravityResponseParser.Snapshot?
        do {
            let identityData = try await request(Self.userStatusPath, Data("{}".utf8))
            identitySnapshot = try AntigravityResponseParser.parseUserStatus(data: identityData)
        } catch {
            // Quotas remain useful when this older endpoint is unavailable.
            identitySnapshot = nil
        }
        if let quotaSnapshot { return quotaSnapshot.merging(identitySnapshot) }
        if let identitySnapshot, !identitySnapshot.buckets.isEmpty { return identitySnapshot }
        throw quotaError ?? QuotaError.parseFailure("Antigravity returned no usable quota lanes.")
    }

    /// Reads the persisted `antigravityUsageMode` setting from disk.
    /// Internal (not `private`) so the public init's default argument
    /// can reference it.
    static func resolveUsageMode() -> AntigravityUsageMode {
        let appSettings = (try? VibeBarLocalStore.readJSON(
            AppSettings.self,
            from: VibeBarLocalStore.settingsURL
        )) ?? .default
        return appSettings.antigravityUsageMode
    }

    /// Whether a process-list line looks like an AntiGravity language
    /// server. Thin delegate to `AntigravityLanguageServerClient` so the
    /// parser tests keep their original `AntigravityQuotaAdapter` entry
    /// point now that the probe logic lives in the shared client.
    static func matchesAntigravityProcess(lowercasedCommand command: String) -> Bool {
        AntigravityLanguageServerClient.matchesAntigravityProcess(lowercasedCommand: command)
    }

    private func mapError(_ error: Error?) -> QuotaError {
        if let qe = error as? QuotaError { return qe }
        return QuotaError.network(error?.localizedDescription ?? "Antigravity unreachable.")
    }
}

// MARK: - Response parsing

enum AntigravityResponseParser {
    struct Snapshot {
        var buckets: [QuotaBucket]
        var planName: String?
        var email: String?
        /// `modelOrAlias.model → label` for every config (e.g.
        /// `MODEL_PLACEHOLDER_M132 → "Gemini 3.5 Flash (High)"`),
        /// regardless of whether the config carried quota. Fed into
        /// `AntigravityModelLabelStore` so the cost scanner can resolve
        /// real model names and rates.
        var modelLabels: [String: String] = [:]
        var emailCoversAllBuckets = true

        /// The one merge policy for this provider, used both to fold
        /// `GetUserStatus` into the quota summary and to fold the `agy` CLI's
        /// summary into a partial desktop one.
        ///
        /// The receiver is authoritative in every field — the quota summary
        /// outranks `GetUserStatus`'s per-model 5-hour fallback, and the
        /// desktop language server outranks the CLI. `other` only fills gaps:
        /// lanes the receiver is missing, and identity fields it left nil.
        /// The result is always in `QuotaSummarySlot.displayOrder`, which is
        /// also the only place these four lane ids are spelled out.
        func merging(_ other: Snapshot?) -> Snapshot {
            guard let other else { return self }
            var mergedBuckets = buckets
            let existingIds = Set(mergedBuckets.map(\.id))
            mergedBuckets.append(contentsOf: other.buckets.filter { !existingIds.contains($0.id) })
            return Snapshot(
                buckets: QuotaSummarySlot.displayOrder.compactMap { slot in
                    mergedBuckets.first { $0.id == slot.id }
                },
                planName: planName ?? other.planName,
                email: email ?? other.email,
                // Labels are additive: both sources describe the same model
                // catalog, and every one we learn helps the cost scanner
                // resolve a placeholder id.
                modelLabels: other.modelLabels.merging(modelLabels) { _, mine in mine }
            )
        }
    }

    /// Parse Antigravity 2.x's grouped quota summary into the four stable
    /// Vibe Bar lanes. Unknown cadences/groups and buckets without a usable
    /// remaining fraction are deliberately omitted instead of being reported
    /// as exhausted.
    static func parseQuotaSummary(data: Data) throws -> Snapshot {
        let response: AntigravityQuotaSummaryResponse
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            response = try decoder.decode(AntigravityQuotaSummaryResponse.self, from: data)
        } catch {
            throw QuotaError.parseFailure("Antigravity quota summary not parseable: \(error.localizedDescription)")
        }
        if let code = response.code, code.isError {
            throw QuotaError.network("Antigravity: \(response.message ?? code.label)")
        }

        guard let groups = response.resolvedGroups, !groups.isEmpty else {
            throw QuotaError.parseFailure("Antigravity quota summary had no groups.")
        }

        var bucketsBySlot: [QuotaSummarySlot: QuotaBucket] = [:]
        for group in groups {
            for payload in group.buckets ?? [] {
                guard payload.disabled != true,
                      let groupKind = quotaGroupKind(groupName: group.displayName, bucketId: payload.bucketId),
                      let cadence = quotaCadence(for: payload),
                      let remainingFraction = payload.resolvedRemainingFraction,
                      remainingFraction.isFinite
                else { continue }

                let slot = QuotaSummarySlot(group: groupKind, cadence: cadence)
                let candidate = quotaBucket(
                    slot: slot,
                    remainingFraction: remainingFraction,
                    resetAt: payload.resetTime.flatMap(parseDate)
                )
                if let current = bucketsBySlot[slot], current.usedPercent >= candidate.usedPercent {
                    continue
                }
                bucketsBySlot[slot] = candidate
            }
        }

        let buckets = QuotaSummarySlot.displayOrder.compactMap { bucketsBySlot[$0] }
        guard !buckets.isEmpty else {
            throw QuotaError.parseFailure("Antigravity quota summary had no usable 5-hour or weekly buckets.")
        }
        return Snapshot(buckets: buckets, planName: nil, email: nil)
    }

    /// Parse the JSON `agy --print /usage --output-format json` writes. A
    /// signed-out or failing CLI answers with a non-success status and no
    /// usage payload.
    static func parseCLIUsage(data: Data) throws -> Snapshot {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let output = try? decoder.decode(AntigravityCLIUsageOutput.self, from: data) else {
            throw QuotaError.parseFailure("agy /usage output was not the expected JSON.")
        }
        guard let groups = output.command?.data?.groups else {
            if let status = output.status, status != "SUCCESS" {
                let detail = output.error ?? output.response ?? status
                if detail.localizedCaseInsensitiveContains("sign") || detail.localizedCaseInsensitiveContains("auth") {
                    throw QuotaError.needsLogin
                }
                throw QuotaError.network("agy /usage: \(SafeLog.sanitize(detail))")
            }
            throw QuotaError.parseFailure("agy /usage returned no quota groups.")
        }

        var bucketsBySlot: [QuotaSummarySlot: QuotaBucket] = [:]
        for group in groups {
            for bucket in group.buckets ?? [] {
                guard let groupKind = quotaGroupKind(groupName: group.name, bucketId: bucket.id),
                      let remainingFraction = bucket.remainingFraction, remainingFraction.isFinite
                else { continue }
                let cadence: QuotaSummaryCadence
                switch bucket.window {
                case "5h": cadence = .fiveHour
                case "weekly": cadence = .weekly
                default: continue
                }
                let slot = QuotaSummarySlot(group: groupKind, cadence: cadence)
                // An untouched pool reports the Unix epoch as its reset time.
                let resetAt = bucket.resetTime.flatMap(parseDate).flatMap {
                    $0.timeIntervalSince1970 > 0 ? $0 : nil
                }
                var merged = quotaBucket(slot: slot, remainingFraction: remainingFraction, resetAt: resetAt)
                if let current = bucketsBySlot[slot] {
                    // A change in the highest-usage row must not move the clock.
                    merged.usedPercent = max(current.usedPercent, merged.usedPercent)
                    merged.resetAt = [current.resetAt, resetAt].compactMap { $0 }.max()
                }
                bucketsBySlot[slot] = merged
            }
        }
        let buckets = QuotaSummarySlot.displayOrder.compactMap { bucketsBySlot[$0] }
        guard !buckets.isEmpty else {
            throw QuotaError.parseFailure("agy /usage had no usable 5-hour or weekly buckets.")
        }
        return Snapshot(buckets: buckets, planName: nil, email: nil)
    }

    static func parseUserStatus(data: Data) throws -> Snapshot {
        let response: AntigravityAPIResponse
        do {
            response = try JSONDecoder().decode(AntigravityAPIResponse.self, from: data)
        } catch {
            throw QuotaError.parseFailure("Antigravity response not parseable: \(error.localizedDescription)")
        }
        if let code = response.code, code.isError {
            throw QuotaError.network("Antigravity: \(response.message ?? code.label)")
        }
        guard let userStatus = response.userStatus else {
            throw QuotaError.parseFailure("Antigravity response had no userStatus envelope.")
        }

        var modelLabels: [String: String] = [:]
        var fallbackFiveHourBuckets: [QuotaSummaryGroupKind: QuotaBucket] = [:]
        for config in userStatus.cascadeModelConfigData?.clientModelConfigs ?? [] {
            if let rawModel = config.modelOrAlias?.model {
                let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { modelLabels[trimmed] = config.label }
            }
            // RetrieveUserQuotaSummary can omit a group's 5-hour lane when
            // its weekly pool is exhausted. GetUserStatus still exposes the
            // same live 5-hour state on each model config, so retain one
            // conservative group-level candidate as a fallback. Summary rows
            // remain authoritative and win during `mergingIdentity`.
            guard let quota = config.quotaInfo,
                  let remainingFraction = quota.remainingFraction,
                  remainingFraction.isFinite,
                  let group = quotaGroupKind(
                      groupName: config.label,
                      bucketId: config.modelOrAlias?.model
                  )
            else { continue }
            let slot = QuotaSummarySlot(group: group, cadence: .fiveHour)
            let candidate = quotaBucket(
                slot: slot,
                remainingFraction: remainingFraction,
                resetAt: quota.resetTime.flatMap(parseDate)
            )
            if let current = fallbackFiveHourBuckets[group],
               current.usedPercent >= candidate.usedPercent {
                continue
            }
            fallbackFiveHourBuckets[group] = candidate
        }

        let plan = userStatus.userTier?.preferredName ?? userStatus.planStatus?.planInfo?.preferredName
        let fallbackBuckets = QuotaSummarySlot.displayOrder.compactMap { slot -> QuotaBucket? in
            guard slot.cadence == .fiveHour else { return nil }
            return fallbackFiveHourBuckets[slot.group]
        }
        return Snapshot(
            buckets: fallbackBuckets,
            planName: plan,
            email: userStatus.email,
            modelLabels: modelLabels
        )
    }

    static func parseDate(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: raw) { return d }
        if let seconds = Double(raw) {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    private static func quotaGroupKind(groupName: String?, bucketId: String?) -> QuotaSummaryGroupKind? {
        let value = "\(groupName ?? "") \(bucketId ?? "")".lowercased()
        if value.contains("gemini") { return .gemini }
        if value.contains("claude") || value.contains("gpt") || value.contains("3p-") {
            return .claudeGPT
        }
        return nil
    }

    private static func quotaCadence(for bucket: AntigravityQuotaSummaryBucket) -> QuotaSummaryCadence? {
        var candidates: Set<String> = []
        for rawValue in [bucket.bucketId, bucket.displayName, bucket.window].compactMap({ $0 }) {
            let normalized = rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: "-")
            guard !normalized.isEmpty else { continue }
            candidates.insert(normalized)
            if normalized.hasSuffix(" limit") {
                candidates.insert(String(normalized.dropLast(" limit".count)))
            }
        }
        let expanded = candidates.reduce(into: candidates) { result, candidate in
            for alias in sessionCadenceAliases.union(["weekly"])
                where candidate.hasSuffix("-\(alias)")
            {
                result.insert(alias)
            }
        }
        if !expanded.isDisjoint(with: sessionCadenceAliases) { return .fiveHour }
        if expanded.contains("weekly") { return .weekly }
        return nil
    }

    private static let sessionCadenceAliases: Set<String> = [
        "session", "5h", "5-hour", "five hour", "five-hour"
    ]

    private static func quotaBucket(
        slot: QuotaSummarySlot,
        remainingFraction: Double,
        resetAt: Date?
    ) -> QuotaBucket {
        let remaining = max(0, min(1, remainingFraction))
        return QuotaBucket(
            id: slot.id,
            title: slot.cadence == .fiveHour ? "5 Hours" : "Weekly",
            shortLabel: slot.shortLabel,
            usedPercent: (1 - remaining) * 100,
            resetAt: resetAt,
            rawWindowSeconds: slot.cadence == .fiveHour ? 18_000 : 604_800,
            groupTitle: slot.group.title
        )
    }
}

private enum QuotaSummaryGroupKind: Int, Hashable {
    case gemini
    case claudeGPT

    var title: String {
        switch self {
        case .gemini: return "Gemini Models"
        case .claudeGPT: return "Claude and GPT Models"
        }
    }
}

private enum QuotaSummaryCadence: Int, Hashable {
    case fiveHour
    case weekly
}

private struct QuotaSummarySlot: Hashable {
    let group: QuotaSummaryGroupKind
    let cadence: QuotaSummaryCadence

    static let displayOrder: [QuotaSummarySlot] = [
        QuotaSummarySlot(group: .gemini, cadence: .fiveHour),
        QuotaSummarySlot(group: .gemini, cadence: .weekly),
        QuotaSummarySlot(group: .claudeGPT, cadence: .fiveHour),
        QuotaSummarySlot(group: .claudeGPT, cadence: .weekly)
    ]

    var id: String {
        switch (group, cadence) {
        case (.gemini, .fiveHour): return "gemini_five_hour"
        case (.gemini, .weekly): return "gemini_weekly"
        case (.claudeGPT, .fiveHour): return "claude_gpt_five_hour"
        case (.claudeGPT, .weekly): return "claude_gpt_weekly"
        }
    }

    var shortLabel: String {
        switch (group, cadence) {
        case (.gemini, .fiveHour): return "Gemini 5 Hours"
        case (.gemini, .weekly): return "Gemini Weekly"
        case (.claudeGPT, .fiveHour): return "Claude + GPT 5 Hours"
        case (.claudeGPT, .weekly): return "Claude + GPT Weekly"
        }
    }
}

// MARK: - Wire types

private struct AntigravityCLIUsageOutput: Decodable {
    let status: String?
    let response: String?
    let error: String?
    let command: Command?

    struct Command: Decodable {
        let data: Payload?
    }

    struct Payload: Decodable {
        let groups: [Group]?
    }

    struct Group: Decodable {
        let name: String?
        let buckets: [Bucket]?
    }

    struct Bucket: Decodable {
        let id: String?
        let window: String?
        let remainingFraction: Double?
        let resetTime: String?
    }
}

private struct AntigravityQuotaSummaryResponse: Decodable {
    let code: AntigravityCodeValue?
    let message: String?
    let response: AntigravityQuotaSummaryPayload?
    let summary: AntigravityQuotaSummaryPayload?
    let groups: [AntigravityQuotaSummaryGroup]?

    var resolvedGroups: [AntigravityQuotaSummaryGroup]? {
        response?.groups ?? summary?.groups ?? groups
    }
}

private struct AntigravityQuotaSummaryPayload: Decodable {
    let groups: [AntigravityQuotaSummaryGroup]?
}

private struct AntigravityQuotaSummaryGroup: Decodable {
    let displayName: String?
    let buckets: [AntigravityQuotaSummaryBucket]?
}

private struct AntigravityQuotaSummaryBucket: Decodable {
    let bucketId: String?
    let displayName: String?
    let window: String?
    let remainingFraction: Double?
    let remaining: AntigravityQuotaSummaryRemaining?
    let resetTime: String?
    let disabled: Bool?

    var resolvedRemainingFraction: Double? {
        remainingFraction ?? remaining?.remainingFraction
    }
}

private struct AntigravityQuotaSummaryRemaining: Decodable {
    let remainingFraction: Double?

    private enum CodingKeys: String, CodingKey {
        case remainingFraction
        case oneofCase = "case"
        case value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try container.decodeIfPresent(Double.self, forKey: .remainingFraction) {
            remainingFraction = value
        } else if try container.decodeIfPresent(String.self, forKey: .oneofCase) == "remainingFraction" {
            remainingFraction = try container.decodeIfPresent(Double.self, forKey: .value)
        } else {
            remainingFraction = nil
        }
    }
}

private struct AntigravityAPIResponse: Decodable {
    let code: AntigravityCodeValue?
    let message: String?
    let userStatus: AntigravityUserStatus?
}

private struct AntigravityUserStatus: Decodable {
    let email: String?
    let planStatus: AntigravityPlanStatus?
    let cascadeModelConfigData: AntigravityModelConfigData?
    let userTier: AntigravityUserTier?
}

private struct AntigravityUserTier: Decodable {
    let id: String?
    let name: String?
    var preferredName: String? {
        ProviderPlanDisplay.googleAIPlanName(tierId: id, reportedName: name)
    }
}

private struct AntigravityPlanStatus: Decodable {
    let planInfo: AntigravityPlanInfo?
}

private struct AntigravityPlanInfo: Decodable {
    let planName: String?
    let planDisplayName: String?
    let displayName: String?
    let productName: String?
    let planShortName: String?

    var preferredName: String? {
        let candidates = [planDisplayName, displayName, productName, planName, planShortName]
        for candidate in candidates {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty { return value }
        }
        return nil
    }
}

private struct AntigravityModelConfigData: Decodable {
    let clientModelConfigs: [AntigravityModelConfig]?
}

private struct AntigravityModelConfig: Decodable {
    let label: String
    let modelOrAlias: AntigravityModelAlias?
    let quotaInfo: AntigravityQuotaInfo?
}

private struct AntigravityModelAlias: Decodable {
    let model: String
}

private struct AntigravityQuotaInfo: Decodable {
    let remainingFraction: Double?
    let resetTime: String?
}

/// AntiGravity's `code` field can be either a number or a string —
/// both shapes encode the same value space.
struct AntigravityCodeValue: Decodable {
    let raw: String

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let int = try? c.decode(Int.self) {
            raw = String(int)
        } else if let str = try? c.decode(String.self) {
            raw = str
        } else {
            raw = "0"
        }
    }

    var label: String {
        raw.lowercased() == "ok" ? "OK" : raw
    }

    var isOK: Bool {
        raw == "0" || raw.lowercased() == "ok"
    }

    var isError: Bool { !isOK }
}
