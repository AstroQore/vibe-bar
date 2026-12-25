import Foundation

/// The publishing Mac's own decision that several of the accounts in its
/// `quota_snapshot` read one shared pool, and which row stands for it.
/// Published as the optional record-level `shared_pool` object
/// (`docs/device-sync-collections.md` § quota) so a viewer draws the pool
/// once, as that Mac's card does, instead of re-deriving the decision from
/// readings it cannot judge (The X Subscription flag, Cursor's refresh
/// state). It names rows only by the provider and the account hash the same
/// record already carries, and by bucket id — nothing more identifying.
///
/// The whole object is one decision: a malformed or oversized value, or one
/// that names an account — or a bucket of an account — its own record does
/// not carry, is ignored entirely. A viewer applies it only to readings that
/// device published (`publisher`, see `SyncQuotaLayout.pooled`).
public struct SyncQuotaSharedPool: Sendable, Equatable {
    /// One published row, or a whole account when `bucket` is nil.
    public struct Row: Sendable, Hashable {
        public let tool: ToolType
        /// The account hash exactly as the record's `account` carries it.
        public let account: String
        public let bucket: String?

        public init(tool: ToolType, account: String, bucket: String? = nil) {
            self.tool = tool
            self.account = account
            self.bucket = bucket
        }

        /// `SyncViewQuotaAccount.id` of the account the row belongs to.
        public var accountID: String { tool.rawValue + "/" + account }
        package var bucketKey: SyncJSONKey? { bucket.map { SyncJSONKey($0) } }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.tool == rhs.tool && lhs.account == rhs.account && lhs.bucketKey == rhs.bucketKey
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(tool)
            hasher.combine(account)
            hasher.combine(bucketKey)
        }
    }

    /// The product row's name on the Mac's card, from a closed vocabulary
    /// (`names`); nil means the stand-in row's own SubProvider name.
    public let name: String?
    /// The row drawn for the pool. Its account shows this row alone.
    public let row: Row
    /// A finer reading of the same pool whose percentage the Mac draws on
    /// `row` (Cursor's `grok_bot_weekly` over xAI's rounded Weekly), nil when
    /// `row`'s own percentage is drawn. Its account's badge stands in when
    /// `row`'s account has none.
    public let percentFrom: Row?
    /// Rows — or whole accounts — that are the same pool and are not drawn.
    public let members: [Row]
    /// The device whose record carried the decision, set by a viewer when it
    /// reads one (`published(by:)`); never on the wire. Nil means the
    /// decision is not bound to any device's readings.
    public private(set) var publisher: String?

    public static let xSubscriptionName = "X Subscription"
    /// The names a `name` may take.
    public static let names: Set<String> = [xSubscriptionName]
    /// At most this many `members`, or the hint is ignored.
    public static let maximumMembers = 8
    /// The encoded object is at most this many bytes, or it is ignored.
    public static let maximumBytes = 2 * 1024

    public init?(name: String?, row: Row, percentFrom: Row? = nil, members: [Row]) {
        guard row.bucket != nil, percentFrom.map({ $0.bucket != nil }) ?? true,
              name.map(Self.names.contains) ?? true, members.count <= Self.maximumMembers,
              !members.contains(where: { $0.accountID == row.accountID }) else { return nil }
        self.name = name
        self.row = row
        self.percentFrom = percentFrom
        self.members = members
        self.publisher = nil
    }

    /// The same decision, bound to the readings of the device that published it.
    public func published(by device: String) -> SyncQuotaSharedPool {
        var copy = self
        copy.publisher = device
        return copy
    }

    // MARK: Wire

    public var wire: SyncJSON {
        func encode(_ row: Row) -> SyncJSON {
            .object(["provider": .string(row.tool.rawValue), "account": .string(row.account)])
                .setting("bucket", row.bucket.map(SyncJSON.string))
        }
        return SyncJSON.object(["row": encode(row), "members": .array(members.map(encode))])
            .setting("name", name.map(SyncJSON.string))
            .setting("percent_from", percentFrom.map(encode))
    }

    /// Reads a published `shared_pool`. `accounts` maps each account id
    /// (`tool/hash`) the same record carries to the bucket ids it carries; a
    /// hint naming any other account, or a bucket its account does not carry,
    /// is ignored whole, as is anything over the bounds or outside the
    /// vocabulary.
    public init?(wire: SyncJSON?, accounts: [String: Set<String>]) {
        self.init(wire: wire, bucketKeysByAccount: accounts.mapValues { Set($0.map { SyncJSONKey($0) }) })
    }

    package init?(wire: SyncJSON?, bucketKeysByAccount: [String: Set<SyncJSONKey>]) {
        guard let wire, case .object = wire, let bytes = try? wire.encoded().count, bytes <= Self.maximumBytes,
              let items = wire["members"]?.items, items.count <= Self.maximumMembers else { return nil }
        func decode(_ value: SyncJSON?) -> Row?? {
            guard let value else { return .some(nil) }
            guard case .object = value, let tool = value["provider"]?.text.flatMap(ToolType.init(rawValue:)),
                  let hash = value["account"]?.text, hash.utf8.count == 43,
                  (try? SyncCrypto.binary(value["account"], 32)) != nil else { return nil }
            let bucket: String?
            switch value["bucket"] {
            case nil: bucket = nil
            case .some(let raw):
                guard let label = SyncQuotaWire.label(raw.text, limit: 160) else { return nil }
                bucket = label
            }
            let row = Row(tool: tool, account: hash, bucket: bucket)
            guard let carried = bucketKeysByAccount[row.accountID], row.bucketKey.map(carried.contains) ?? true else { return nil }
            return .some(row)
        }
        guard case .some(.some(let row)) = decode(wire["row"]), case .some(let percentFrom) = decode(wire["percent_from"])
        else { return nil }
        var members: [Row] = []
        for item in items {
            guard case .some(.some(let member)) = decode(item) else { return nil }
            members.append(member)
        }
        let name: String?
        switch wire["name"] {
        case nil: name = nil
        case .some(let raw):
            guard let text = raw.text, Self.names.contains(text) else { return nil }
            name = text
        }
        self.init(name: name, row: row, percentFrom: percentFrom, members: members)
    }
}
