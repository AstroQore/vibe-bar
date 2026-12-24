import Foundation

public struct DeviceSyncSessionRow: Equatable, Sendable, Identifiable {
    public let summary: SessionSummary
    public let source: DeviceSyncOrigin
    public let totalTokens: Int64?
    public let hasTranscript: Bool

    public var id: String { summary.id }
    public var deviceID: String { source.deviceID }
    public var isRemote: Bool { source.isRemote }

    public init(summary: SessionSummary, source: DeviceSyncOrigin, totalTokens: Int64? = nil, hasTranscript: Bool) {
        self.summary = summary
        self.source = source
        self.totalTokens = totalTokens
        self.hasTranscript = hasTranscript
    }
}

public struct DeviceSyncSessionPage: Equatable, Sendable {
    public let rows: [DeviceSyncSessionRow]
    public let totalCount: Int
    public let offset: Int
    public let hasMore: Bool

    public init(rows: [DeviceSyncSessionRow], totalCount: Int, offset: Int, hasMore: Bool) {
        self.rows = rows
        self.totalCount = totalCount
        self.offset = offset
        self.hasMore = hasMore
    }
}

/// Match SessionIndexStore.summaryPage, including SQLite NOCASE's ASCII
/// folding and its tie breakers. A page from either source can end first.
public enum DeviceSyncSessionOrder {
    public static func precedes(_ a: SessionSummary, _ b: SessionSummary, order: SessionSummaryOrder) -> Bool {
        if order == .byProject {
            switch (a.projectDir, b.projectDir) {
            case let (lhs?, rhs?):
                func fold(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }
                let l = lhs.utf8.lazy.map(fold), r = rhs.utf8.lazy.map(fold)
                if !l.elementsEqual(r) { return l.lexicographicallyPrecedes(r) }
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        }
        let left = a.lastActiveAt ?? a.createdAt ?? .distantPast
        let right = b.lastActiveAt ?? b.createdAt ?? .distantPast
        if left != right { return order == .oldestFirst ? left < right : left > right }
        return order == .oldestFirst ? a.id < b.id : a.id > b.id
    }

    /// Only emit the prefix that cannot be displaced by a later page.
    /// Both inputs are already in index order. Do not fetch the whole index.
    public static func merge<Row>(
        local: [Row], remote: [Row], moreLocal: Bool, moreRemote: Bool,
        order: SessionSummaryOrder, summary: (Row) -> SessionSummary
    ) -> [Row] {
        var left = local[...], right = remote[...]
        var result: [Row] = []
        while let a = left.first, let b = right.first {
            if precedes(summary(a), summary(b), order: order) {
                result.append(left.removeFirst())
            } else {
                result.append(right.removeFirst())
            }
        }
        if !moreLocal { result.append(contentsOf: right) }
        if !moreRemote { result.append(contentsOf: left) }
        return result
    }
}

struct SyncSessionIdentity: Hashable, Sendable {
    let provider: SessionProvider
    let sessionID: String

    init(provider: SessionProvider, id: String) {
        self.provider = provider
        self.sessionID = id
    }

    init(_ row: SessionSummary) {
        self.init(provider: row.provider, id: row.sessionID)
    }
}

enum SyncSession {
    /// One representative per wire identity. Archive and exclusion policy are
    /// evaluated after this choice, so sibling rows cannot republish a body.
    static func representatives(_ rows: [SessionSummary]) -> [SyncSessionIdentity: SessionSummary] {
        var selected: [SyncSessionIdentity: SessionSummary] = [:]
        for row in rows {
            guard isRepresentativeCandidate(row) else { continue }
            let key = SyncSessionIdentity(row)
            if let prior = selected[key], !precedes(row, prior) { continue }
            selected[key] = row
        }
        return selected
    }

    static func isRepresentativeCandidate(_ row: SessionSummary) -> Bool {
        row.provider != .codex || row.providerVariant?.hasPrefix(SessionVisibleRows.hiddenVariantPrefix) != true
    }

    static func precedes(_ lhs: SessionSummary, _ rhs: SessionSummary) -> Bool {
        let left = (lhs.lastActiveAt ?? lhs.createdAt).flatMap(SyncQuota.seconds) ?? .min
        let right = (rhs.lastActiveAt ?? rhs.createdAt).flatMap(SyncQuota.seconds) ?? .min
        if left != right { return left > right }
        let leftHost = SessionVisibleRows.isHostSource(provider: lhs.provider, path: lhs.sourcePath, sessionID: lhs.sessionID)
        let rightHost = SessionVisibleRows.isHostSource(provider: rhs.provider, path: rhs.sourcePath, sessionID: rhs.sessionID)
        if leftHost != rightHost { return leftHost }
        return lhs.sourcePath < rhs.sourcePath
    }

    static let collection = "session"
    static let retainedSeconds: Int64 = 90 * 86_400
    static let maximumRows = 64
    static let maximumBlockBytes = SyncCollection.sessionBlockLimit

    struct Entry: Equatable, Sendable {
        let provider: SessionProvider
        let id: String
        let harness: Harness
        let created: Int64?
        let active: Int64
        let title: String?
        let project: String?
        let model: String?
        let messages: Int?
        let tokens: Int64?
        let hasTranscript: Bool

        var wire: SyncJSON {
            .object(["provider": .string(provider.rawValue), "session_id": .string(id),
                "title": title.map(SyncJSON.string) ?? .null, "project": project.map(SyncJSON.string) ?? .null,
                "created_at": created.map(SyncJSON.int) ?? .null, "active_at": .int(active),
                "messages": messages.map { .int(Int64($0)) } ?? .null, "model": model.map(SyncJSON.string) ?? .null,
                "tokens": tokens.map(SyncJSON.int) ?? .null, "has_transcript": .bool(hasTranscript)])
        }

        var partition: String {
            let hash = SyncCrypto.sha(SyncCrypto.fields(.text(provider.rawValue), .text(id)))
            return "\(harness.rawValue)/\(active / 86_400)/\((hash.first ?? 0) >> 4)"
        }

        init?(_ summary: SessionSummary, home: String, rules: DeviceSyncPreferences.ProjectRules, tokens: Int64?,
              shareTranscripts: Bool, now: Int64) {
            guard let id = SyncSession.sessionID(summary.sessionID),
                  let active = (summary.lastActiveAt ?? summary.createdAt).flatMap(SyncQuota.seconds),
                  active >= now - SyncSession.retainedSeconds, active <= now + 300,
                  rules.allowsSession(summary, home: home) else { return nil }
            self.id = id
            self.provider = summary.provider
            self.harness = summary.effectiveHarness
            self.created = summary.createdAt.flatMap(SyncQuota.seconds).flatMap { $0 <= active ? $0 : nil }
            self.active = active
            self.title = SyncSession.text(summary.title, limit: 768)
            if let dir = summary.projectDir, dir.hasPrefix(home + "/") || dir == home {
                self.project = SyncSession.text("~" + dir.dropFirst(home.count), limit: 2_048)
            } else {
                self.project = SyncSession.text(summary.projectDir, limit: 2_048)
            }
            self.model = SyncSession.text(summary.model, limit: 160)
            self.messages = summary.hasKnownMessageCount && summary.messageCount <= 10_000_000 ? summary.messageCount : nil
            self.tokens = tokens.flatMap { (0...SyncJSON.limit).contains($0) ? $0 : nil }
            self.hasTranscript = shareTranscripts
        }

        init?(_ wire: SyncJSON, harness: Harness, day: Int64) {
            guard let provider = wire["provider"]?.text.flatMap(SessionProvider.init(rawValue:)),
                  let id = SyncSession.sessionID(wire["session_id"]?.text),
                  let active = wire["active_at"]?.number, active >= 1, active <= 32_503_680_000, active / 86_400 == day,
                  let body = wire["has_transcript"]?.boolean else { return nil }
            let created = wire["created_at"]?.number
            let messages = wire["messages"]?.number
            let tokens = wire["tokens"]?.number
            guard created.map((1...active).contains) ?? (wire["created_at"] == .null),
                  messages.map((0...10_000_000).contains) ?? (wire["messages"] == .null),
                  tokens.map((0...SyncJSON.limit).contains) ?? (wire["tokens"] == .null) else { return nil }
            self.provider = provider
            self.id = id
            self.harness = harness
            self.created = created
            self.active = active
            self.title = SyncSession.text(wire["title"]?.text, limit: 768)
            self.project = SyncSession.text(wire["project"]?.text, limit: 2_048)
            self.model = SyncSession.text(wire["model"]?.text, limit: 160)
            self.messages = messages.map(Int.init)
            self.tokens = tokens
            self.hasTranscript = body
        }

        func row(source: DeviceSyncOrigin) -> DeviceSyncSessionRow {
            let value = SessionSummary(provider: provider, sessionID: id, harness: harness, model: model, title: title,
                projectDir: project, createdAt: created.map { Date(timeIntervalSince1970: Double($0)) },
                lastActiveAt: Date(timeIntervalSince1970: Double(active)), sourcePath: "remote/\(source.deviceID)",
                messageCount: messages ?? SessionSummary.unknownMessageCount)
            return .init(summary: value, source: source, totalTokens: tokens, hasTranscript: hasTranscript)
        }
    }

    struct Block: Equatable, Sendable {
        let identifier: String
        let entries: [Entry]

        var wire: SyncJSON {
            let entry = entries[0]
            return .object(["kind": .string("session_block"), "schema": .int(1), "id": .string(identifier),
                "harness": .string(entry.harness.rawValue), "day": .int(entry.active / 86_400),
                "sessions": .array(entries.map(\.wire))])
        }

        init(identifier: String, entries: [Entry]) {
            self.identifier = identifier
            self.entries = entries
        }

        init?(_ wire: SyncJSON) {
            guard wire["kind"] == .string("session_block"), wire["schema"] == .int(1),
                  let id = wire["id"]?.text, id.utf8.count <= 128,
                  let harness = wire["harness"]?.text.flatMap(Harness.init(rawValue:)),
                  let day = wire["day"]?.number, (0...376_200).contains(day),
                  let values = wire["sessions"]?.items, (1...maximumRows).contains(values.count) else { return nil }
            let entries = values.compactMap { Entry($0, harness: harness, day: day) }
            guard let first = entries.first, id.hasPrefix(first.partition + "/"),
                  let part = Int(id.dropFirst(first.partition.count + 1)), (0...65_535).contains(part) else { return nil }
            self.identifier = id
            self.entries = entries.filter { $0.partition == first.partition }
        }
    }

    static func blocks(_ entries: [Entry]) -> [String: Block] {
        var blocks: [String: Block] = [:]
        for (partition, group) in Dictionary(grouping: entries, by: \.partition) {
            let sorted = group.sorted { ($0.provider.rawValue, $0.id) < ($1.provider.rawValue, $1.id) }
            for start in stride(from: 0, to: sorted.count, by: maximumRows) {
                let id = "\(partition)/\(start / maximumRows)"
                blocks[id] = .init(identifier: id, entries: Array(sorted[start..<min(start + maximumRows, sorted.count)]))
            }
        }
        return blocks
    }

    static func sessionID(_ raw: String?) -> String? {
        guard let raw, (1...256).contains(raw.utf8.count), !raw.contains(":"),
              !raw.contains("@"), !raw.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !VisibleSecretRedactor.looksSensitive(raw) else { return nil }
        return raw
    }

    static func text(_ raw: String?, limit: Int) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= limit,
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format })
        else { return nil }
        return VisibleSecretRedactor.redact(raw).map(ProviderDiagnosticRedactor.maskEmails(in:))
    }
}

extension DeviceSyncPreferences.ProjectRules {
    func allowsSession(_ summary: SessionSummary, home: String) -> Bool {
        guard allowsSessionPath(summary.sourcePath) else { return false }
        guard let project = summary.projectDir else { return true }
        let path = project == "~" || project.hasPrefix("~/") ? home + project.dropFirst() : project
        return allowsSessionPath(String(path))
    }
}
