import Foundation

/// What a joining device asks to be. The roster keeps its two kinds: a viewer
/// is a `source` entry whose grants let it read what a person looks at and
/// write only its own presence and transcript requests.
public enum SyncJoinRole: String, Sendable, Equatable {
    case full, source, viewer

    public var deviceKind: SyncDeviceKind { self == .full ? .full : .source }

    public static let viewerGrants: [String: SyncGrant] = [
        SyncCollection.device: .readWrite, SyncCollection.request: .readWrite,
        SyncCollection.quota: .read, SyncCollection.quotaForecast: .read, SyncCollection.usage: .read,
        SyncCollection.session: .read, SyncCollection.transcript: .read
    ]
}

public extension SyncRoster.Device {
    /// A source entry that reads presence and publishes no usage.
    var isViewer: Bool {
        kind == .source && reads(SyncCollection.device) && !writes(SyncCollection.usage)
    }

    /// A source entry that publishes usage and reads no collection: a Linux
    /// probe. Judged by its grants, like `isViewer`.
    var isWriter: Bool {
        kind == .source && grants[SyncCollection.usage] == .write && grants.values.allSatisfy { $0 == .write }
    }

    /// Read from the grants alone, so a revoked entry keeps the role it had.
    var role: SyncDeviceRole {
        if kind == .full { return .full }
        let readsDevice = grants[SyncCollection.device] == .read || grants[SyncCollection.device] == .readWrite
        let writesUsage = grants[SyncCollection.usage] == .write || grants[SyncCollection.usage] == .readWrite
        if readsDevice && !writesUsage { return .viewer }
        return isWriter ? .writer : .source
    }
}

/// What a roster entry may do, as a person would put it.
public enum SyncDeviceRole: String, Sendable, Equatable {
    /// Reads and writes every collection: a Mac.
    case full
    /// Publishes its usage and presence and reads nothing: a Linux probe.
    case writer
    /// Reads what a person looks at and writes only its presence and requests: a phone.
    case viewer
    /// Some other source grant set.
    case source
}

public struct SyncViewQuotaBucket: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let shortLabel: String
    public let groupTitle: String?
    /// 0...100, or nil when the provider reported no percentage.
    public let usedPercent: Double?
    public let resetAt: Date?
    public let windowSeconds: Int?
    public let notStarted: Bool
    public let hasRollingReset: Bool
    /// The used part split by product, on the bucket's scale (the shares sum
    /// to about `usedPercent`), from the same reading. Validated and bounded
    /// like a Mac's read: at most 16 entries, labels only from
    /// `QuotaShareVocabulary.syncLabels`, anything else summed into "Other".
    /// Nil when the publisher sent none, the bucket has no percentage, or the
    /// field was malformed. Draw it with `QuotaShareBreakdown(shares:)`.
    public let shares: [QuotaBucketShare]?

    public init(id: String, title: String, shortLabel: String, groupTitle: String? = nil, usedPercent: Double?,
                resetAt: Date? = nil, windowSeconds: Int? = nil, notStarted: Bool = false, hasRollingReset: Bool = false,
                shares: [QuotaBucketShare]? = nil) {
        self.id = id
        self.title = title
        self.shortLabel = shortLabel
        self.groupTitle = groupTitle
        self.usedPercent = usedPercent
        self.resetAt = resetAt
        self.windowSeconds = windowSeconds
        self.notStarted = notStarted
        self.hasRollingReset = hasRollingReset
        self.shares = usedPercent == nil ? nil : shares.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The product split ready to draw (rows, whole points, fractions and
    /// colour slots), or nil when there is none — what the Mac's quota card
    /// computes for the same bucket.
    public var shareBreakdown: QuotaShareBreakdown? {
        usedPercent == nil ? nil : shares.flatMap(QuotaShareBreakdown.init(shares:))
    }
}

public struct SyncViewQuotaAccount: Sendable, Equatable, Identifiable {
    public let tool: ToolType
    /// Opaque per-workspace account tag. It is never an email or provider id.
    public let account: String
    public let plan: String?
    public let fetchedAt: Date
    public let buckets: [SyncViewQuotaBucket]
    /// The device whose observation was selected.
    public let device: String

    public var id: String { tool.rawValue + "/" + account }

    public init(tool: ToolType, account: String, plan: String?, fetchedAt: Date, buckets: [SyncViewQuotaBucket],
                device: String) {
        self.tool = tool
        self.account = account
        self.plan = plan
        self.fetchedAt = fetchedAt
        self.buckets = buckets
        self.device = device
    }
}

public struct SyncViewSession: Sendable, Equatable, Identifiable {
    public let provider: String
    public let sessionID: String
    public let harness: String
    public let title: String?
    public let project: String?
    public let model: String?
    public let messages: Int?
    public let tokens: Int64?
    public let createdAt: Date?
    public let activeAt: Date
    public let hasTranscript: Bool
    public let device: String

    public var id: String { provider + "/" + sessionID }

    public init(provider: String, sessionID: String, harness: String, title: String?, project: String?, model: String?,
                messages: Int?, tokens: Int64?, createdAt: Date?, activeAt: Date, hasTranscript: Bool, device: String) {
        self.provider = provider
        self.sessionID = sessionID
        self.harness = harness
        self.title = title
        self.project = project
        self.model = model
        self.messages = messages
        self.tokens = tokens
        self.createdAt = createdAt
        self.activeAt = activeAt
        self.hasTranscript = hasTranscript
        self.device = device
    }
}

public struct SyncViewTranscript: Sendable, Equatable {
    public enum Role: String, Sendable { case user, assistant, tool }

    public struct Message: Sendable, Equatable, Identifiable {
        public let id: Int
        public let role: Role
        /// Text another device supplied. Render it as plain text only.
        public let text: String
        public let at: Date?

        public init(id: Int, role: Role, text: String, at: Date?) {
            self.id = id
            self.role = role
            self.text = text
            self.at = at
        }
    }

    public let provider: String
    public let sessionID: String
    public let activeAt: Date
    public let isExcerpt: Bool
    public let messages: [Message]
    /// Messages kept from the start when the middle was left out.
    public let headCount: Int?
    /// Messages left out between head and tail, when the writer could count them.
    public let omittedCount: Int?
    public let device: String

    public init(provider: String, sessionID: String, activeAt: Date, isExcerpt: Bool, messages: [Message],
                headCount: Int?, omittedCount: Int?, device: String) {
        self.provider = provider
        self.sessionID = sessionID
        self.activeAt = activeAt
        self.isExcerpt = isExcerpt
        self.messages = messages
        self.headCount = headCount
        self.omittedCount = omittedCount
        self.device = device
    }
}

public struct SyncViewUsageDay: Sendable, Equatable, Identifiable {
    public struct Model: Sendable, Equatable {
        public let name: String
        public let tokens: Int64
        public let micros: Int64

        public init(name: String, tokens: Int64, micros: Int64) {
            self.name = name
            self.tokens = tokens
            self.micros = micros
        }
    }

    public let tool: ToolType
    /// The publisher's civil date, `YYYY-MM-DD`.
    public let day: String
    public let tokens: Int64
    /// USD in millionths.
    public let micros: Int64
    /// Per-device share of this day, keyed by device id.
    public let byDevice: [String: Int64]
    public let models: [Model]

    public init(tool: ToolType, day: String, tokens: Int64, micros: Int64, byDevice: [String: Int64] = [:],
                models: [Model] = []) {
        self.tool = tool
        self.day = day
        self.tokens = tokens
        self.micros = micros
        self.byDevice = byDevice
        self.models = models
    }

    public var id: String { tool.rawValue + "/" + day }
    public var cost: Double { Double(micros) / 1_000_000 }
}

public enum SyncTranscriptRequestStatus: String, Sendable, Equatable {
    case available, sharingDisabled = "sharing_disabled", notFound = "not_found"
}

/// Read-only decoders for the collection payloads in
/// `docs/device-sync-collections.md`. They accept what a verified peer wrote
/// and drop anything outside the documented bounds; they never write.
public enum SyncViewerPayloads {
    static let lastSecond: Int64 = 32_503_680_000
    static let retainedSeconds: Int64 = 90 * 86_400
    public static let requestLifetime: Int64 = 600

    static func label(_ raw: String?, limit: Int) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= limit,
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              }) else { return nil }
        return raw
    }

    static func date(_ value: SyncJSON?) -> Date? {
        guard let seconds = value?.number, (1...lastSecond).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: Double(seconds))
    }

    // MARK: quota

    /// Newest observation per provider and account; the lower device id
    /// breaks ties. As on a Mac, a device contributes only while it holds
    /// exactly one quota record, and an observation dated after `now` (a
    /// device whose clock runs ahead) never wins.
    public static func quota(_ records: [String: [SyncJSON]], now: Int64) -> [SyncViewQuotaAccount] {
        var selected: [String: SyncViewQuotaAccount] = [:]
        let wall = Date(timeIntervalSince1970: Double(now))
        for (device, payloads) in records.sorted(by: { $0.key < $1.key }) {
            guard payloads.count == 1, let payload = payloads.first,
                  payload["kind"] == .string("quota_snapshot"), payload["schema"] == .int(1),
                  let published = payload["published_at"]?.number, (1...max(1, now + 300)).contains(published),
                  let accounts = payload["accounts"]?.items, accounts.count <= 256 else { continue }
            for wire in accounts {
                guard let account = quotaAccount(wire, device: device, now: now), account.fetchedAt <= wall else { continue }
                if let current = selected[account.id], current.fetchedAt >= account.fetchedAt { continue }
                selected[account.id] = account
            }
        }
        return selected.values.sorted { $0.id < $1.id }
    }

    private static func quotaAccount(_ wire: SyncJSON, device: String, now: Int64) -> SyncViewQuotaAccount? {
        guard let tool = wire["provider"]?.text.flatMap(ToolType.init(rawValue:)),
              let hash = wire["account"]?.text, hash.utf8.count == 43,
              (try? SyncCrypto.binary(wire["account"], 32)) != nil,
              let fetched = wire["fetched_at"]?.number, (1...max(1, now + 300)).contains(fetched),
              let buckets = wire["buckets"]?.items, buckets.count <= 128 else { return nil }
        var seen: Set<String> = []
        return SyncViewQuotaAccount(
            tool: tool, account: hash, plan: label(wire["plan"]?.text, limit: 96),
            fetchedAt: Date(timeIntervalSince1970: Double(fetched)),
            buckets: buckets.compactMap {
                guard let bucket = quotaBucket($0), seen.insert(bucket.id).inserted else { return nil }
                return bucket
            }, device: device)
    }

    private static func quotaBucket(_ wire: SyncJSON) -> SyncViewQuotaBucket? {
        guard let id = label(wire["id"]?.text, limit: 160), let title = label(wire["title"]?.text, limit: 160),
              let short = label(wire["short_label"]?.text, limit: 80),
              let notStarted = wire["not_started"]?.boolean else { return nil }
        let ppm = wire["used_ppm"]?.number
        let reset = wire["reset_at"]?.number
        let window = wire["window_seconds"]?.number
        guard ppm.map((0...1_000_000).contains) ?? (wire["used_ppm"] == .null),
              reset.map((1...lastSecond).contains) ?? (wire["reset_at"] == .null),
              window.map((1...63_072_000).contains) ?? (wire["window_seconds"] == .null) else { return nil }
        return SyncViewQuotaBucket(
            id: id, title: title, shortLabel: short, groupTitle: label(wire["group_title"]?.text, limit: 160),
            usedPercent: ppm.map { Double($0) / 10_000 }, resetAt: date(wire["reset_at"]),
            windowSeconds: window.map(Int.init), notStarted: notStarted,
            hasRollingReset: wire["rolling_reset"]?.boolean ?? false,
            shares: SyncQuotaShares.decode(wire["shares"], bucketPPM: ppm))
    }

    // MARK: sessions

    /// Newest activity per provider and session; the lower device id breaks
    /// ties. Sorted most recent first.
    public static func sessions(_ records: [String: [SyncJSON]], now: Int64) -> [SyncViewSession] {
        var selected: [String: SyncViewSession] = [:]
        for (device, payloads) in records.sorted(by: { $0.key < $1.key }) {
            for payload in payloads {
                guard payload["kind"] == .string("session_block"), payload["schema"] == .int(1),
                      let harness = label(payload["harness"]?.text, limit: 64),
                      let rows = payload["sessions"]?.items, rows.count <= 64 else { continue }
                for wire in rows {
                    guard let provider = label(wire["provider"]?.text, limit: 64),
                          let id = label(wire["session_id"]?.text, limit: 512),
                          let active = wire["active_at"]?.number,
                          (now - retainedSeconds...now + 300).contains(active) else { continue }
                    let messages = wire["messages"]?.number.flatMap { (0...10_000_000).contains($0) ? Int($0) : nil }
                    let row = SyncViewSession(
                        provider: provider, sessionID: id, harness: harness,
                        title: label(wire["title"]?.text, limit: 768), project: label(wire["project"]?.text, limit: 2_048),
                        model: label(wire["model"]?.text, limit: 160), messages: messages,
                        tokens: wire["tokens"]?.number.flatMap { $0 >= 0 ? $0 : nil },
                        createdAt: date(wire["created_at"]), activeAt: Date(timeIntervalSince1970: Double(active)),
                        hasTranscript: wire["has_transcript"]?.boolean ?? false, device: device)
                    if let current = selected[row.id], current.activeAt >= row.activeAt { continue }
                    selected[row.id] = row
                }
            }
        }
        return selected.values.sorted {
            $0.activeAt != $1.activeAt ? $0.activeAt > $1.activeAt : $0.id < $1.id
        }
    }

    // MARK: transcripts

    public static func transcript(_ payload: SyncJSON, device: String, now: Int64) -> SyncViewTranscript? {
        guard payload["schema"] == .int(1), payload["kind"] == .string("transcript"),
              let provider = label(payload["provider"]?.text, limit: 64),
              let id = label(payload["session_id"]?.text, limit: 512),
              let active = payload["active_at"]?.number, (now - retainedSeconds...now + 300).contains(active),
              let excerpt = payload["excerpt"]?.boolean,
              let rows = payload["messages"]?.items, rows.count <= 200 else { return nil }
        var messages: [SyncViewTranscript.Message] = []
        var bytes = 0
        for row in rows {
            guard let role = row["role"]?.text.flatMap(SyncViewTranscript.Role.init(rawValue:)),
                  let text = row["text"]?.text, text.utf8.count <= (role == .tool ? 1_024 : 8 * 1_024) else { return nil }
            bytes += text.utf8.count
            guard bytes <= 96 * 1_024 else { return nil }
            messages.append(.init(id: messages.count, role: role, text: text, at: date(row["at"])))
        }
        var head: Int?
        var omitted: Int?
        if let coverage = payload["coverage"], coverage != .null {
            let count = Int64(messages.count)
            guard let first = coverage["head"]?.number, let last = coverage["tail"]?.number,
                  (0...count).contains(first), (0...count).contains(last), first + last == count else { return nil }
            head = last > 0 ? Int(first) : nil
            omitted = coverage["omitted"]?.number.flatMap { (0...10_000_000).contains($0) ? Int($0) : nil }
        }
        return SyncViewTranscript(provider: provider, sessionID: id, activeAt: Date(timeIntervalSince1970: Double(active)),
                                  isExcerpt: excerpt, messages: messages, headCount: head, omittedCount: omitted,
                                  device: device)
    }

    public static func transcriptRequest(nonce: String, target: String, provider: String, sessionID: String,
                                         now: Int64) -> SyncMutation {
        SyncMutation(identifier: "request/\(nonce)", payload: .object([
            "schema": .int(1), "kind": .string("transcript_request"), "nonce": .string(nonce),
            "device": .string(target), "provider": .string(provider), "session_id": .string(sessionID),
            "expires": .int(now + requestLifetime)
        ]))
    }

    /// The target's answer to `nonce`, addressed to `recipient`. Trust it
    /// only when read from the target's own records.
    public static func transcriptResponse(_ payloads: [SyncJSON], nonce: String, recipient: String,
                                          now: Int64) -> SyncTranscriptRequestStatus? {
        for payload in payloads {
            guard payload["kind"] == .string("transcript_response"), payload["schema"] == .int(1),
                  payload["nonce"] == .string(nonce), payload["recipient"] == .string(recipient),
                  let expires = payload["expires"]?.number, expires > now, expires <= now + requestLifetime,
                  let status = payload["status"]?.text.flatMap(SyncTranscriptRequestStatus.init(rawValue:))
            else { continue }
            return status
        }
        return nil
    }

    // MARK: usage

    /// Totals from other devices are untrusted numbers: never trap on them.
    private static func sum(_ left: Int64, _ right: Int64) -> Int64 {
        let (value, overflow) = left.addingReportingOverflow(right)
        return overflow ? Int64.max : value
    }

    /// Daily totals from each device's `usage_cost_day` and `usage_token_day`
    /// records. Devices add up. A Cursor or Grok account that several devices
    /// report counts once per day, at its largest row, and competes as a
    /// whole with an account-less aggregate of that day; account-less Cursor
    /// days from several devices count once, at the largest. Requests that two
    /// devices both logged are not deducted here: that needs request detail,
    /// which a viewer does not index.
    public static func usageDays(_ records: [String: [SyncJSON]]) -> [SyncViewUsageDay] {
        struct Key: Hashable { let tool: ToolType; let day: String }
        struct Row { var tokens: Int64 = 0; var micros: Int64 = 0; var models: [SyncViewUsageDay.Model] = [] }
        var plain: [Key: [String: Row]] = [:]
        var accounts: [Key: [String: (device: String, row: Row)]] = [:]
        var ledgerTokens: [Key: [String: Int64]] = [:]
        for (device, payloads) in records.sorted(by: { $0.key < $1.key }) {
            for payload in payloads {
                if payload["kind"] == .string(SyncTokenAuthority.kind), let valid = SyncTokenAuthority.validate(payload),
                   let tool = valid["tool"]?.text.flatMap(ToolType.init(rawValue:)), let day = valid["day"]?.text,
                   let tokens = valid["tokens"]?.number {
                    ledgerTokens[Key(tool: tool, day: day), default: [:]][device] = tokens
                    continue
                }
                guard payload["kind"] == .string(SyncCostAuthority.kind), let valid = SyncCostAuthority.validate(payload),
                      let tool = valid["tool"]?.text.flatMap(ToolType.init(rawValue:)), let day = valid["day"]?.text,
                      let tokens = valid["tokens"]?.number, let micros = valid["micros"]?.number else { continue }
                // Each row is `[model, tokens, micros]`, bounded by its day's totals.
                let models: [SyncViewUsageDay.Model] = (valid["models"]?.items ?? []).prefix(20).compactMap {
                    guard let fields = $0.items, fields.count == 3, let name = fields[0].text, SyncUsage.validModel(name),
                          let count = fields[1].number, (0...tokens).contains(count),
                          let amount = fields[2].number, (0...micros).contains(amount) else { return nil }
                    return .init(name: name, tokens: count, micros: amount)
                }
                let row = Row(tokens: tokens, micros: micros, models: models)
                let key = Key(tool: tool, day: day)
                if let account = valid["account"]?.text, !account.isEmpty {
                    if let current = accounts[key]?[account],
                       (current.row.micros, current.row.tokens) >= (row.micros, row.tokens) { continue }
                    accounts[key, default: [:]][account] = (device, row)
                } else {
                    plain[key, default: [:]][device] = row
                }
            }
        }
        var days: [SyncViewUsageDay] = []
        for key in Set(plain.keys).union(accounts.keys).union(ledgerTokens.keys) {
            var perDevice: [String: Row] = [:]
            // `gx-*` rows are a dashboard's token count for the day, unpriced:
            // they overlap what devices logged, so they only raise the total.
            let cloud = (accounts[key] ?? [:]).filter { $0.key.hasPrefix("gx-") }.map(\.value.row)
            let known = (accounts[key] ?? [:]).filter { !$0.key.hasPrefix("gx-") }
            let ledger = ledgerTokens[key] ?? [:]
            let logged = ledger.values.reduce(Int64(0)) { sum($0, $1) }
            if key.tool == .cursor {
                // Cursor rows are dashboard reads. Account-less copies are the
                // same charges, so the largest stands for them, and it competes
                // as a whole with the identified accounts.
                let copy = (plain[key] ?? [:]).max {
                    ($0.value.micros, $0.value.tokens, $1.key) < ($1.value.micros, $1.value.tokens, $0.key)
                }
                let named = known.values.reduce((micros: Int64(0), tokens: Int64(0))) {
                    (sum($0.micros, $1.row.micros), sum($0.tokens, $1.row.tokens))
                }
                if let copy, known.isEmpty || (copy.value.micros, copy.value.tokens) > named {
                    perDevice[copy.key] = copy.value
                } else {
                    for entry in known.values {
                        var row = perDevice[entry.device] ?? Row()
                        row.tokens = sum(row.tokens, entry.row.tokens)
                        row.micros = sum(row.micros, entry.row.micros)
                        row.models += entry.row.models
                        perDevice[entry.device] = row
                    }
                }
            } else {
                // Local rows add up per device, at the ledger's token count
                // where there is one; an identified account counts once.
                perDevice = plain[key] ?? [:]
                for (device, tokens) in ledger { perDevice[device, default: Row()].tokens = tokens }
                for entry in known.values {
                    var row = perDevice[entry.device] ?? Row()
                    if ledger[entry.device] == nil { row.tokens = sum(row.tokens, entry.row.tokens) }
                    row.micros = sum(row.micros, entry.row.micros)
                    row.models += entry.row.models
                    perDevice[entry.device] = row
                }
            }
            let reported = cloud.reduce(Int64(0)) { sum($0, $1.tokens) }
            var models: [String: (Int64, Int64)] = [:]
            for row in perDevice.values {
                for model in row.models {
                    let total = models[model.name] ?? (0, 0)
                    models[model.name] = (sum(total.0, model.tokens), sum(total.1, model.micros))
                }
            }
            let counted = perDevice.values.reduce(Int64(0)) { sum($0, $1.tokens) }
            // A device's Cursor ledger day is its corrected count; devices
            // that publish none keep what their snapshot row says.
            let uncovered = perDevice.filter { ledger[$0.key] == nil }.values.reduce(Int64(0)) { sum($0, $1.tokens) }
            let local = key.tool == .cursor && !ledger.isEmpty ? sum(logged, uncovered) : counted
            let tokens = max(local, reported)
            if models.isEmpty, reported > local {
                for model in cloud.flatMap(\.models) {
                    let total = models[model.name] ?? (0, 0)
                    models[model.name] = (sum(total.0, model.tokens), sum(total.1, model.micros))
                }
            }
            let micros = perDevice.values.reduce(Int64(0)) { sum($0, $1.micros) }
            guard tokens > 0 || micros > 0 else { continue }
            days.append(SyncViewUsageDay(
                tool: key.tool, day: key.day, tokens: tokens, micros: micros,
                byDevice: perDevice.mapValues(\.micros),
                models: models.map { .init(name: $0.key, tokens: $0.value.0, micros: $0.value.1) }
                    .sorted { ($0.micros, $0.tokens, $1.name) > ($1.micros, $1.tokens, $0.name) }))
        }
        return days.sorted { ($0.day, $0.tool.rawValue) > ($1.day, $1.tool.rawValue) }
    }
}
