import Foundation

/// Everything one projection run reads (`docs/device-sync-usage-summary.md`
/// § 6). Values only: the caller snapshots the sync database and the index
/// once, and the calculator and the reference reconciler both read this.
///
/// The type names carry no `UsageProjection` prefix on purpose: the
/// reference reconciler shares these containers and nothing else, and its
/// independence test forbids that prefix in its sources.
public struct UsageSummaryInput: Sendable {
    public enum Scope: Sendable, Equatable {
        /// The group view and every device view.
        case group
        /// A custom selection of subject ids (device UUIDs and legacy subject
        /// ids). Produces only the selection's aggregate records.
        case custom(Set<String>)
    }

    public struct Pricing: Sendable, Equatable {
        public var revision: String
        public var digest: String
        public init(revision: String, digest: String) {
            self.revision = revision
            self.digest = digest
        }
    }

    public enum DeviceKind: String, Sendable { case full, writer }

    /// A writer's `replaces` marker from its verified `device` record.
    public struct Marker: Sendable, Equatable, Codable {
        public var via: String
        public var hour: Int64
        public init(via: String, hour: Int64) {
            self.via = via
            self.hour = hour
        }
    }

    public struct Device: Sendable {
        public var id: String
        public var kind: DeviceKind
        public var revoked: Bool
        /// Revoked with a `complete: false` roster `last` in `usage` (A6).
        public var unavailable: Bool
        public var deviceHeadVerified: Bool
        public var marker: Marker?
        public var timeZone: String?
        public var name: String?
        public init(id: String, kind: DeviceKind, revoked: Bool = false, unavailable: Bool = false,
                    deviceHeadVerified: Bool = true, marker: Marker? = nil, timeZone: String? = nil,
                    name: String? = nil) {
            self.id = id
            self.kind = kind
            self.revoked = revoked
            self.unavailable = unavailable
            self.deviceHeadVerified = deviceHeadVerified
            self.marker = marker
            self.timeZone = timeZone
            self.name = name
        }
    }

    public struct ModelRow: Sendable, Equatable {
        public var name: String
        public var tokens: Int64
        public var micros: Int64
        public init(name: String, tokens: Int64, micros: Int64) {
            self.name = name
            self.tokens = tokens
            self.micros = micros
        }
    }

    /// `usage_cost_day` as the index keeps it (`SyncCostAuthority.index`).
    public struct CostDay: Sendable, Equatable {
        public var tool: ToolType
        public var day: String
        public var account: String
        public var early: Bool
        public var tokens: Int64
        public var micros: Int64
        public var models: [ModelRow]
        public init(tool: ToolType, day: String, account: String = "", early: Bool = false,
                    tokens: Int64, micros: Int64, models: [ModelRow] = []) {
            self.tool = tool
            self.day = day
            self.account = account
            self.early = early
            self.tokens = tokens
            self.micros = micros
            self.models = models
        }
    }

    /// `usage_token_day` as `SyncTokenAuthority.validate` rebuilds it.
    public struct TokenDay: Sendable, Equatable {
        public var tool: ToolType
        public var day: String
        public var early: Bool
        public var tokens: Int64
        public var previousUTC: Int64
        public var nextUTC: Int64
        public init(tool: ToolType, day: String, early: Bool = false, tokens: Int64,
                    previousUTC: Int64 = 0, nextUTC: Int64 = 0) {
            self.tool = tool
            self.day = day
            self.early = early
            self.tokens = tokens
            self.previousUTC = previousUTC
            self.nextUTC = nextUTC
        }
    }

    /// One `usage_hour` event, with the columns of `usage_remote_events`.
    public struct Event: Sendable, Equatable {
        public var owner: String
        public var wireID: String
        public var recordKey: String
        public var position: Int64
        public var parser: Int64
        public var via: String?
        public var nativeID: String?
        public var tool: ToolType
        public var harness: String
        public var t: Int64
        public var model: String
        public var status: String?
        public var freshInput: Int64
        public var output: Int64
        public var cacheRead: Int64
        public var cacheCreation: Int64
        public var cache1h: Int64
        public var reportedCost: Int64?
        public var basisCost: Int64?
        public var sourceDay: String?
        public var tier: String?
        public init(owner: String, wireID: String, recordKey: String, position: Int64, parser: Int64,
                    via: String? = nil, nativeID: String?, tool: ToolType, harness: String, t: Int64,
                    model: String, status: String? = nil, freshInput: Int64, output: Int64 = 0,
                    cacheRead: Int64 = 0, cacheCreation: Int64 = 0, cache1h: Int64 = 0,
                    reportedCost: Int64? = nil, basisCost: Int64? = nil, sourceDay: String? = nil,
                    tier: String? = nil) {
            self.owner = owner
            self.wireID = wireID
            self.recordKey = recordKey
            self.position = position
            self.parser = parser
            self.via = via
            self.nativeID = nativeID
            self.tool = tool
            self.harness = harness
            self.t = t
            self.model = model
            self.status = status
            self.freshInput = freshInput
            self.output = output
            self.cacheRead = cacheRead
            self.cacheCreation = cacheCreation
            self.cache1h = cache1h
            self.reportedCost = reportedCost
            self.basisCost = basisCost
            self.sourceDay = sourceDay
            self.tier = tier
        }
    }

    public struct Full: Sendable {
        public var costCoverage: Bool
        public var tokenCoverage: Bool
        public var costDays: [CostDay]
        public var tokenDays: [TokenDay]
        public var events: [Event]
        public init(costCoverage: Bool = false, tokenCoverage: Bool = false, costDays: [CostDay] = [],
                    tokenDays: [TokenDay] = [], events: [Event] = []) {
            self.costCoverage = costCoverage
            self.tokenCoverage = tokenCoverage
            self.costDays = costDays
            self.tokenDays = tokenDays
            self.events = events
        }
    }

    /// One forwarded v1 fact (§ 4.8), with its fact hash.
    public struct LegacyFact: Sendable, Equatable {
        public var lid: String
        /// v1 tool vocabulary: `codex`, `claude`, `antigravity`, `grok`.
        public var tool: String
        public var t: Int64
        public var m: String?
        public var input: Int64
        public var output: Int64
        public var cacheRead: Int64
        public var cacheWrite: Int64
        public var reasoning: Int64
        public var toolTokens: Int64
        public var total: Int64?
        public var n: Int64
        public var tier: String?
        public var acct: String
        public var parser: Int64
        public var generation: Int64
        public var ex: String?
        /// `H("vibebar/v2/legacy-usage-fact", fact)`, base64url.
        public var hash: String
        public var json: SyncJSON
    }

    public struct HourRange: Sendable, Equatable {
        public var from: Int64
        public var to: Int64
        public init(from: Int64, to: Int64) {
            self.from = from
            self.to = to
        }
    }

    public struct Gap: Sendable, Equatable {
        public var from: Int64?
        public var to: Int64?
        public var reason: String
        public init(from: Int64?, to: Int64?, reason: String) {
            self.from = from
            self.to = to
            self.reason = reason
        }
    }

    /// `usage_legacy_coverage` (§ 4.9).
    public struct Coverage: Sendable, Equatable {
        public var subject: String
        public var via: String
        public var state: String
        public var firstSequence: Int64?
        public var snapshotSequence: Int64?
        public var importedThrough: Int64?
        public var forwardedThrough: Int64?
        public var pending: [HourRange]
        public var firstT: Int64?
        public var lastT: Int64?
        package var hasRejectedPart = false
        public var factCount: Int64
        public var factsDigest: String
        public var outOfBounds: Int64
        public var gaps: [Gap]
        public init(subject: String, via: String, state: String, firstSequence: Int64? = 1,
                    snapshotSequence: Int64? = nil, importedThrough: Int64? = nil, forwardedThrough: Int64?,
                    pending: [HourRange] = [], firstT: Int64? = nil, lastT: Int64? = nil, factCount: Int64,
                    factsDigest: String, outOfBounds: Int64 = 0, gaps: [Gap] = []) {
            self.subject = subject
            self.via = via
            self.state = state
            self.firstSequence = firstSequence
            self.snapshotSequence = snapshotSequence
            self.importedThrough = importedThrough
            self.forwardedThrough = forwardedThrough
            self.pending = pending
            self.firstT = firstT
            self.lastT = lastT
            self.factCount = factCount
            self.factsDigest = factsDigest
            self.outOfBounds = outOfBounds
            self.gaps = gaps
        }
    }

    /// One importer's visible forwarded history for one producer: the
    /// decoded facts of every valid `usage_legacy_hour` part plus the
    /// coverage record, at one verified head.
    public struct LegacyFeed: Sendable {
        public var importer: String
        public var subject: String
        public var via: String
        public var head: Int64
        public var headHash: String
        public var coverage: Coverage?
        public var facts: [LegacyFact]
        public init(importer: String, subject: String, via: String, head: Int64, headHash: String,
                    coverage: Coverage?, facts: [LegacyFact]) {
            self.importer = importer
            self.subject = subject
            self.via = via
            self.head = head
            self.headHash = headHash
            self.coverage = coverage
            self.facts = facts
        }
    }

    /// A row of `usage_legacy_trusted` (§ 6 step 1).
    public struct TrustedLegacySet: Sendable, Equatable {
        public var importer: String
        public var subject: String
        public var head: Int64
        public var headHash: String
        public var coverage: Coverage
        public var facts: [LegacyFact]
        public init(importer: String, subject: String, head: Int64, headHash: String, coverage: Coverage,
                    facts: [LegacyFact]) {
            self.importer = importer
            self.subject = subject
            self.head = head
            self.headHash = headHash
            self.coverage = coverage
            self.facts = facts
        }
    }

    /// `usage_summary_subject` (§ 4.6) with its owner and digest.
    public struct SubjectRevision: Sendable, Equatable {
        public var owner: String
        public var subject: String
        public var revision: Int64
        public var previous: String?
        public var origin: String
        public var legacyWorkspace: String?
        public var legacyProducer: String?
        public var importer: String?
        public var writer: String?
        public var name: String
        public var timeZone: String
        public var sharing: Bool
        public var digest: String
        public var grant: String? = nil
        public var authorityClaim: String? = nil
        public var operationID: String? = nil
        public var streamHead: Int64? = nil
    }

    /// `usage_summary_handoff` (§ 4.7) with its owner and digest.
    public struct HandoffRecord: Sendable, Equatable {
        public var owner: String
        public var authorityClaim: String
        public var via: String
        public var subject: String
        public var writer: String
        public var binding: String
        public var hour: Int64
        public var start: Int64
        public var sequence: Int64
        public var previousWriter: String?
        public var decision: Int64
        public var resolves: [String]
        public var markerHead: Int64
        public var markerHash: String
        public var digest: String
    }

    /// The last result this projector published, or the one it inherited.
    public struct Reference: Sendable {
        public var days: [UsageSummaryDay]
        public var states: [UsageSummaryState]
        public var unrecoverableThrough: String?
        public var fingerprints: [String: UsageSummaryFingerprint]
        /// Scope snapshots the fingerprints refer to: digest → the sorted ids
        /// of the legacy subjects and full devices that were in the scope
        /// when those days froze (§ 6 step 12, "Later changes are reported").
        public var scopeSnapshots: [String: [String]]
        /// True on the first run of a term: `days` and `states` are the
        /// predecessor's verified result (§ 6 step 12, Inheritance).
        public var inherited: Bool
        public init(days: [UsageSummaryDay] = [], states: [UsageSummaryState] = [],
                    unrecoverableThrough: String? = nil, fingerprints: [String: UsageSummaryFingerprint] = [:],
                    scopeSnapshots: [String: [String]] = [:], inherited: Bool = false) {
            self.days = days
            self.states = states
            self.unrecoverableThrough = unrecoverableThrough
            self.fingerprints = fingerprints
            self.scopeSnapshots = scopeSnapshots
            self.inherited = inherited
        }
        public static let empty = Reference()
    }

    public struct Term: Sendable {
        public var startedAt: Int64
        /// False when the term began with neither a verified local copy nor
        /// verifying predecessor records (§ 6 step 12).
        public var inheritanceVerified: Bool
        public init(startedAt: Int64, inheritanceVerified: Bool) {
            self.startedAt = startedAt
            self.inheritanceVerified = inheritanceVerified
        }
    }

    public var now: Int64
    public var scope: Scope
    public var pricing: Pricing
    public var devices: [Device]
    public var full: [String: Full]
    public var writerEvents: [String: [Event]]
    public var legacyFeeds: [LegacyFeed]
    public var trusted: [TrustedLegacySet]
    public var subjects: [SubjectRevision]
    public var handoffs: [HandoffRecord]
    public var bindingReceipts: [SyncUsageSummary.BindingReceipt] = []
    public var consents: [SyncUsageSummary.Consent] = []
    public var closedGrants: Set<String> = []
    /// Per owner, the claim digests of that owner's valid claims (A1). A
    /// handoff record is valid only under one of them (§ 4.7).
    public var validClaims: [String: Set<String>]
    /// A6 availability is collection-specific, independently of Device.unavailable (usage).
    public var unavailableSummaryOwners: Set<String>
    /// A withdrawal the importer has already acted on, keyed by subject.
    public var observedWithdrawals: [String: String]
    public var reference: Reference
    public var term: Term?

    public init(now: Int64, scope: Scope = .group, pricing: Pricing, devices: [Device] = [],
                full: [String: Full] = [:], writerEvents: [String: [Event]] = [:],
                legacyFeeds: [LegacyFeed] = [], trusted: [TrustedLegacySet] = [],
                subjects: [SubjectRevision] = [], handoffs: [HandoffRecord] = [],
                validClaims: [String: Set<String>] = [:], reference: Reference = .empty, term: Term? = nil,
                unavailableSummaryOwners: Set<String> = [], observedWithdrawals: [String: String] = [:]) {
        self.now = now
        self.scope = scope
        self.pricing = pricing
        self.devices = devices
        self.full = full
        self.writerEvents = writerEvents
        self.legacyFeeds = legacyFeeds
        self.trusted = trusted
        self.subjects = subjects
        self.handoffs = handoffs
        self.validClaims = validClaims
        self.unavailableSummaryOwners = unavailableSummaryOwners
        self.observedWithdrawals = observedWithdrawals
        self.reference = reference
        self.term = term
    }
}

/// What a frozen record was computed from (§ 6 step 12, "Later changes are
/// reported"). Kept by the projector beside the published result; no record
/// of § 4 carries it.
public struct UsageSummaryFingerprint: Sendable, Equatable, Codable {
    /// Full device → digest of its raw cost and token rows for the tool and day.
    public var full: [String: String]
    /// Legacy subject → (`lid` → fact hash) of its counted facts on the day.
    public var legacy: [String: [String: String]]
    /// `writer@subject` for every writer whose counted events entered.
    public var writers: [String]
    /// Applied handoff record digests of the contributing subjects.
    public var handoffs: [String]
    /// The `final_reason` the record was frozen with (`nil` or `late`).
    public var frozenReason: String?
    /// Digest of the scope snapshot taken when the record froze: which legacy
    /// subjects and full devices were members of the scope then, whether or
    /// not they contributed to this day. The member list itself travels once
    /// per snapshot, in `scopeSnapshots`, not in every frozen day.
    public var scope: String?
    public init(full: [String: String] = [:], legacy: [String: [String: String]] = [:], writers: [String] = [],
                handoffs: [String] = [], frozenReason: String? = nil, scope: String? = nil) {
        self.full = full
        self.legacy = legacy
        self.writers = writers
        self.handoffs = handoffs
        self.frozenReason = frozenReason
        self.scope = scope
    }
}

// MARK: - Decoders from verified payloads

extension UsageSummaryInput {
    package static let subjectLabel = "vibebar/v2/usage-summary-subject"
    package static let handoffLabel = "vibebar/v2/usage-summary-handoff"
    package static let factLabel = "vibebar/v2/legacy-usage-fact"
    /// The Unix seconds a decoder accepts: 1970-01-01 through 9999-12-30, the
    /// range of `SyncUsage.validDay` and of the index's event decoder.
    package static let timestamps: ClosedRange<Int64> = 0...253_402_214_399

    package static let legacyTools: Set<String> = ["codex", "claude", "antigravity", "grok"]

    package static func digest(_ label: String, _ value: SyncJSON) -> String? {
        try? SyncUsageSummary.digest(label, value)
    }

    package static func isUUID(_ text: String) -> Bool {
        text.range(of: #"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z"#,
                   options: .regularExpression) != nil
    }

    package static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 43 && (try? SyncCrypto.binary(.string(text), 32)) != nil
    }

    package static func isSubjectID(_ text: String) -> Bool {
        isUUID(text) || (text.hasPrefix("s-") && isDigest(String(text.dropFirst(2))))
    }

    package static func plainText(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= limit
            && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// `YYYY-MM-DDTHH:00:00Z` → Unix seconds, or nil.
    public static func hourValue(_ text: String) -> Int64? {
        guard text.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:00:00Z\z"#, options: .regularExpression) != nil,
              SyncUsage.validDay(String(text.prefix(10))) else { return nil }
        let bytes = Array(text.utf8)
        let hour = Int64((bytes[11] - 48) * 10 + (bytes[12] - 48))
        guard hour < 24, let day = dayValue(String(text.prefix(10))) else { return nil }
        return day + hour * 3600
    }

    /// `YYYY-MM-DD` → Unix seconds of its UTC midnight, or nil.
    public static func dayValue(_ text: String) -> Int64? {
        guard SyncUsage.validDay(text) else { return nil }
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else {
            return nil
        }
        return Int64(date.timeIntervalSince1970)
    }

    /// The legacy subject id of § 4.1.
    public static func subjectID(workspace: String, producer: String) -> String {
        "s-" + SyncCrypto.b64(SyncCrypto.sha(Data("vibebar/v2/usage-subject\0".utf8)
            + SyncCrypto.fields([.text(workspace.lowercased()), .text(producer.lowercased())])))
    }

    /// The legacy id of § 8.2.
    public static func legacyID(workspace: String, producer: String, eventKey: String) -> String {
        SyncCrypto.b64(SyncCrypto.sha(Data("vibebar/v2/legacy-usage-id\0".utf8)
            + SyncCrypto.fields([.text(workspace.lowercased()), .text(producer.lowercased()), .text(eventKey)])))
    }

    /// `facts_digest` of § 4.1 over the given facts.
    public static func factsDigest(_ facts: [LegacyFact]) -> String {
        var data = Data()
        for fact in facts.sorted(by: { $0.lid.utf8.lexicographicallyPrecedes($1.lid.utf8) }) {
            data.append(SyncCrypto.fields([.text(fact.lid), .text(fact.hash)]))
        }
        return SyncCrypto.b64(SyncCrypto.sha(data))
    }

    /// Decodes one fact object; nil on any field error (§ 4.8).
    package static func legacyFact(_ value: SyncJSON, tool: String, hour: Int64, retainPayload: Bool = true) -> LegacyFact? {
        func count(_ key: String, _ maximum: Int64 = 1_000_000_000) -> Int64? {
            guard let number = value[key]?.number, (0...maximum).contains(number) else { return nil }
            return number
        }
        guard value.dictionary != nil, let lid = value["lid"]?.text, isDigest(lid),
              let t = value["t"]?.number, t >= hour, t < hour + 3600,
              let input = count("in"), let output = count("out"), let cacheRead = count("cr"),
              let cacheWrite = count("cw"), let reasoning = count("rs"), let toolTokens = count("tl"),
              let n = count("n", 100_000_000),
              let acct = value["acct"]?.text, plainText(acct, limit: 64),
              let parser = try? value["p"]?.integer(1),
              let generation = try? value["g"]?.integer(1) else { return nil }
        var model: String?
        switch value["m"] {
        case .null?: model = nil
        case let .string(text)?:
            guard SyncUsage.validModel(text) else { return nil }
            model = text
        default: return nil
        }
        var total: Int64?
        switch value["total"] {
        case .null?: total = nil
        case let .int(number)?:
            guard (0...1_000_000_000).contains(number),
                  [input, output, cacheRead, cacheWrite, reasoning, toolTokens].allSatisfy({ $0 == 0 }) else { return nil }
            total = number
        default: return nil
        }
        var tier: String?
        switch value["tier"] {
        case .null?: tier = nil
        case let .string(text)?:
            guard plainText(text, limit: 256) else { return nil }
            tier = text
        default: return nil
        }
        let expected: SyncJSON = tool == "grok" && total != nil ? .string("context_size") : .null
        guard value["ex"] == expected, let hash = digest(factLabel, value) else { return nil }
        return LegacyFact(lid: lid, tool: tool, t: t, m: model, input: input, output: output, cacheRead: cacheRead,
                          cacheWrite: cacheWrite, reasoning: reasoning, toolTokens: toolTokens, total: total, n: n,
                          tier: tier, acct: acct, parser: parser, generation: generation,
                          ex: total != nil && tool == "grok" ? "context_size" : nil, hash: hash, json: retainPayload ? value : .null)
    }

    /// A decoded `usage_legacy_hour` part, or nil when any field fails
    /// (record-level isolation, § 4.1).
    public struct LegacyHourPart: Sendable {
        public var subject: String
        public var via: String
        public var tool: String
        public var hour: Int64
        public var facts: [LegacyFact]
    }

    public static func legacyHour(_ value: SyncJSON) -> LegacyHourPart? {
        guard value["schema"] == .int(1), value["kind"] == .string("usage_legacy_hour"),
              let id = value["id"]?.text, let subject = value["subject"]?.text, isSubjectID(subject),
              subject.hasPrefix("s-"), let via = value["via"]?.text, isUUID(via),
              let tool = value["tool"]?.text, legacyTools.contains(tool),
              let hourText = value["hour"]?.text, let hour = hourValue(hourText),
              let items = value["facts"]?.items else { return nil }
        let parts = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[0] == "v1", parts[1] == via, parts[2] == tool,
              parts[3] == String(hourText.prefix(13)), let part = Int64(parts[4]), part >= 0,
              part <= SyncJSON.limit, String(part) == parts[4] else { return nil }
        var facts: [LegacyFact] = []
        for item in items {
            guard let fact = legacyFact(item, tool: tool, hour: hour) else { return nil }
            if let last = facts.last, !last.lid.utf8.lexicographicallyPrecedes(fact.lid.utf8) { return nil }
            facts.append(fact)
        }
        return LegacyHourPart(subject: subject, via: via, tool: tool, hour: hour, facts: facts)
    }

    public static func coverage(_ value: SyncJSON) -> Coverage? {
        func optionalInt(_ key: String, _ bounds: ClosedRange<Int64> = 0...SyncJSON.limit) -> Int64?? {
            switch value[key] {
            case .null?: return .some(nil)
            case let .int(number)? where bounds.contains(number): return .some(number)
            default: return nil
            }
        }
        let seconds = -SyncJSON.limit...SyncJSON.limit
        let states: Set<String> = ["backfilling", "catching_up", "complete", "gap", "withdrawn"]
        let reasons: Set<String> = ["before_first_sequence", "out_of_bounds", "v1_stuck", "storage_limit"]
        guard value["schema"] == .int(1), value["kind"] == .string("usage_legacy_coverage"),
              let subject = value["subject"]?.text, subject.hasPrefix("s-"), isSubjectID(subject),
              let via = value["via"]?.text, isUUID(via), value["id"] == .string("v1cov/\(via)"),
              let state = value["state"]?.text, states.contains(state),
              let firstSequence = optionalInt("first_sequence", 1...SyncJSON.limit),
              let snapshot = optionalInt("snapshot_sequence"), let imported = optionalInt("imported_through"),
              let firstT = optionalInt("first_t", seconds), let lastT = optionalInt("last_t", seconds),
              let factCount = try? value["fact_count"]?.integer(),
              (factCount == 0 ? firstT == nil && lastT == nil : firstT != nil && lastT != nil),
              let digest = value["facts_digest"]?.text, isDigest(digest),
              let outOfBounds = try? value["excluded"]?["out_of_bounds"]?.integer(),
              (try? value["updated_at"]?.integer(-SyncJSON.limit)) != nil,
              let pendingItems = value["pending"]?.items, pendingItems.count <= 16,
              let gapItems = value["gaps"]?.items, gapItems.count <= 16 else { return nil }
        var forwarded: Int64?
        switch value["forwarded_through"] {
        case .null?: forwarded = nil
        case let .string(text)?:
            guard let hour = hourValue(text) else { return nil }
            forwarded = hour
        default: return nil
        }
        var pending: [HourRange] = []
        for item in pendingItems {
            guard let from = item["from"]?.number, let to = item["to"]?.number, from < to,
                  seconds.contains(from), seconds.contains(to), from % 3600 == 0, to % 3600 == 0,
                  pending.last.map({ $0.to < from }) ?? true else { return nil }
            pending.append(.init(from: from, to: to))
        }
        var gaps: [Gap] = []
        for item in gapItems {
            guard let reason = item["reason"]?.text, reasons.contains(reason) else { return nil }
            let from = item["from"]?.number
            let to = item["to"]?.number
            guard (from != nil || item["from"] == .null), (to != nil || item["to"] == .null),
                  from != nil || reason == "before_first_sequence",
                  to != nil || reason != "out_of_bounds",
                  from.map(seconds.contains) ?? true, to.map(seconds.contains) ?? true else { return nil }
            if let from, let to, from >= to { return nil }
            gaps.append(.init(from: from, to: to, reason: reason))
        }
        return Coverage(subject: subject, via: via, state: state, firstSequence: firstSequence,
                        snapshotSequence: snapshot, importedThrough: imported, forwardedThrough: forwarded,
                        pending: pending, firstT: firstT, lastT: lastT, factCount: factCount, factsDigest: digest,
                        outOfBounds: outOfBounds, gaps: gaps)
    }

    /// Field validation of § 4.6 that needs no other record. Chain rules
    /// (parent, permissions) are applied when a revision is selected.
    private static func validSubjectRevisionID(_ id: String, subject: String, revision: Int64) -> Bool {
        let prefix = "subject/\(subject)/\(revision)"
        if id == prefix { return true } // pre-generation records already on disk
        guard id.hasPrefix(prefix + "/") else { return false }
        return isUUID(String(id.dropFirst(prefix.count + 1)))
    }

    public static func subjectRevision(_ value: SyncJSON, owner: String) -> SubjectRevision? {
        guard value["schema"] == .int(1), value["kind"] == .string("usage_summary_subject"),
              let subject = value["subject"]?.text, isSubjectID(subject),
              let revision = try? value["revision"]?.integer(1),
              let id = value["id"]?.text, validSubjectRevisionID(id, subject: subject, revision: revision),
              let origin = value["origin"]?.text, origin == "legacy" || origin == "writer",
              let name = value["name"]?.text, plainText(name, limit: 256),
              let zone = value["time_zone"]?.text, zone.utf8.count <= 64, !zone.isEmpty,
              TimeZone(identifier: zone) != nil,
              value["created_at"]?.number != nil,
              let digest = digest(subjectLabel, value) else { return nil }
        let operationID = id.split(separator: "/").count == 4 ? id.split(separator: "/").last.map(String.init) : nil
        guard operationID != nil || value["sharing"]?.boolean != nil else { return nil }
        let sharing = value["sharing"]?.boolean ?? true
        if operationID != nil {
            if origin == "legacy", revision > 1, value["grant"]?.text.map(isDigest) != true { return nil }
            if origin == "writer", revision == 1, value["authority_claim"]?.text.map(isDigest) != true { return nil }
            if !sharing { return nil }
        }
        var previous: String?
        switch value["previous"] {
        case .null?: previous = nil
        case let .string(text)? where isDigest(text): previous = text
        default: return nil
        }
        guard (previous == nil) == (revision == 1) else { return nil }
        func uuidOrNull(_ key: String) -> String?? {
            switch value[key] {
            case .null?: return .some(nil)
            case let .string(text)? where isUUID(text): return .some(text)
            default: return nil
            }
        }
        guard let importer = uuidOrNull("importer"), let writer = uuidOrNull("writer") else { return nil }
        var workspace: String?
        var producer: String?
        if origin == "legacy" {
            guard let ws = value["legacy"]?["workspace"]?.text, isUUID(ws),
                  let pr = value["legacy"]?["producer"]?.text, isUUID(pr),
                  subject == subjectID(workspace: ws, producer: pr), importer != nil, writer == nil else { return nil }
            workspace = ws
            producer = pr
        } else {
            guard value["legacy"] == .null, importer == nil, writer == subject, sharing else { return nil }
        }
        return SubjectRevision(owner: owner, subject: subject, revision: revision, previous: previous, origin: origin,
                               legacyWorkspace: workspace, legacyProducer: producer, importer: importer,
                               writer: writer, name: name, timeZone: zone, sharing: sharing, digest: digest,
                               grant: value["grant"]?.text, authorityClaim: value["authority_claim"]?.text,
                               operationID: operationID)
    }

    /// Field validation of § 4.7 that needs no other record.
    public static func handoff(_ value: SyncJSON, owner: String) -> HandoffRecord? {
        guard value["schema"] == .int(1), value["kind"] == .string("usage_summary_handoff"),
              let claim = value["authority_claim"]?.text, isDigest(claim),
              let via = value["via"]?.text, isUUID(via),
              let subject = value["subject"]?.text, subject.hasPrefix("s-"), isSubjectID(subject),
              let writer = value["writer"]?.text, isUUID(writer),
              let binding = value["binding"]?.text, binding == "bind" || binding == "reject",
              let hour = value["hour"]?.text.flatMap(hourValue), let start = value["start"]?.text.flatMap(hourValue),
              let sequence = try? value["sequence"]?.integer(1),
              let decision = try? value["decision"]?.integer(1),
              value["id"] == .string("handoff/\(via)/\(writer)/\(decision)"),
              let resolves = value["resolves"]?.items,
              value["recorded_at"]?.number != nil, let digest = digest(handoffLabel, value) else { return nil }
        if let markerHead = value["marker_head"], (try? markerHead.integer(1)) == nil { return nil }
        if let markerHash = value["marker_hash"], markerHash.text.map(isDigest) != true { return nil }
        let markerHead = value["marker_head"]?.number ?? 0
        let markerHash = value["marker_hash"]?.text ?? ""
        var previous: String?
        switch value["previous_writer"] {
        case .null?: previous = nil
        case let .string(text)? where isUUID(text): previous = text
        default: return nil
        }
        let named = resolves.compactMap(\.text)
        guard named.count == resolves.count, Set(named).count == named.count, named.allSatisfy(isDigest),
              decision == 1 ? named.isEmpty : (2...16).contains(named.count),
              (previous == nil) == (sequence == 1), sequence != 1 || start == hour else { return nil }
        return HandoffRecord(owner: owner, authorityClaim: claim, via: via, subject: subject, writer: writer,
                             binding: binding, hour: hour, start: start, sequence: sequence, previousWriter: previous,
                             decision: decision, resolves: named, markerHead: markerHead, markerHash: markerHash,
                             digest: digest)
    }

    public static func costDay(_ value: SyncJSON) -> CostDay? {
        guard SyncCostAuthority.validate(value) != nil, value["kind"] == .string(SyncCostAuthority.kind),
              let tool = value["tool"]?.text.flatMap(ToolType.init(rawValue:)), let day = value["day"]?.text,
              let tokens = value["tokens"]?.number, let micros = value["micros"]?.number else { return nil }
        let models = (value["models"]?.items ?? []).prefix(20).compactMap { row -> ModelRow? in
            guard let fields = row.items, fields.count == 3, let name = fields[0].text, SyncUsage.validModel(name),
                  let count = fields[1].number, (0...tokens).contains(count),
                  let amount = fields[2].number, (0...micros).contains(amount) else { return nil }
            return ModelRow(name: name, tokens: count, micros: amount)
        }
        return CostDay(tool: tool, day: day, account: value["account"]?.text ?? "",
                       early: value["early"]?.boolean == true, tokens: tokens, micros: micros, models: models)
    }

    public static func tokenDay(_ value: SyncJSON) -> TokenDay? {
        guard let valid = SyncTokenAuthority.validate(value), valid["kind"] == .string(SyncTokenAuthority.kind),
              let tool = valid["tool"]?.text.flatMap(ToolType.init(rawValue:)), let day = valid["day"]?.text,
              let tokens = valid["tokens"]?.number else { return nil }
        return TokenDay(tool: tool, day: day, early: valid["early"]?.boolean == true, tokens: tokens,
                        previousUTC: valid["previous_utc"]?.number ?? 0, nextUTC: valid["next_utc"]?.number ?? 0)
    }

    /// The events of one `usage_hour` record, decoded with the field rules of
    /// the index (`SyncUsageIndexedEvent`, `SyncUsageIndex.swift`).
}

extension UsageSummaryInput {
    public static func hourEvents(_ value: SyncJSON, owner: String, recordKey: String,
                                  toolForHarness: (String) -> ToolType?) -> [Event] {
        guard value["kind"] == .string("usage_hour"), let wireID = value["id"]?.text, wireID.utf8.count <= 256,
              let parser = value["parser"]?.number,
              let harness = value["harness"]?.text, let tool = toolForHarness(harness),
              let items = value["events"]?.items else { return [] }
        let via = value["via"]?.text
        if let via, !eventText(via, limit: 128) { return [] }
        let sourceDays = Set(items.compactMap { $0["source_day"]?.text }).filter(SyncUsage.validDay)
        var events: [Event] = []
        for (position, item) in items.enumerated() {
            if let event = event(item, harness: harness, tool: tool, sourceDays: sourceDays, owner: owner, wireID: wireID,
                                 recordKey: recordKey, position: Int64(position), parser: parser, via: via) {
                events.append(event)
            }
        }
        return events
    }

    static func eventText(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= limit &&
            !text.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
            })
    }

    static func event(_ item: SyncJSON, harness: String, tool: ToolType, sourceDays: Set<String>, owner: String, wireID: String,
                      recordKey: String, position: Int64, parser: Int64, via: String?) -> Event? {
        let tokenLimit: Int64 = 1_000_000_000
        let maximumCost: Int64 = 10_000_000_000
        guard let timestamp = item["t"]?.number, timestamps.contains(timestamp),
              let model = item["m"]?.text, eventText(model, limit: 256),
              !model.hasPrefix("/"), !model.contains("\\"),
              model.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains),
              let input = try? item["in"]?.integer(0, tokenLimit),
              let output = try? item["out"]?.integer(0, tokenLimit),
              let cr = try? item["cr"]?.integer(0, tokenLimit),
              let cw = try? item["cw"]?.integer(0, tokenLimit),
              let long = try? item["cw1h"]?.integer(0, cw) else { return nil }
        func text(_ key: String, limit: Int) -> String? {
            guard let value = item[key]?.text, eventText(value, limit: limit) else { return nil }
            return value
        }
        let reported = item["cost"]?.number.flatMap { (0...maximumCost).contains($0) ? $0 : nil }
        if let cost = item["cost"], cost != .null, reported == nil { return nil }
        let tier = text("tier", limit: 128)
        let status = text("status", limit: 16).flatMap { ["succeeded", "failed"].contains($0) ? $0 : nil }
        let cost = reported ?? SyncUsage.estimateCost(item["est"])
        let basis = item["basis"].map { $0.number.flatMap { (0...SyncUsage.maximumCost).contains($0) ? $0 : nil } }
            ?? cost
        let sourceDay = item["source_day"]?.text.flatMap { sourceDays.contains($0) ? $0 : nil }
        return Event(owner: owner, wireID: wireID, recordKey: recordKey, position: position, parser: parser, via: via,
                     nativeID: text("id", limit: 43), tool: tool, harness: harness,
                     t: timestamp, model: model, status: status, freshInput: input, output: output,
                     cacheRead: cr, cacheCreation: cw, cache1h: long, reportedCost: reported, basisCost: basis,
                     sourceDay: sourceDay, tier: tier)
    }
}
