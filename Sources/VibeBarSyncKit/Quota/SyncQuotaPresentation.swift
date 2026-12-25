import Foundation

/// How the publishing Mac arranges its quota surfaces: the user's company
/// order and visibility, the figure its bars show and when it calls a reading
/// stale. Published as the optional record-level `presentation` object of a
/// `quota_snapshot` (`docs/device-sync-collections.md` § quota), so a viewer
/// arranges a synced account exactly as that Mac does. Every field is
/// optional: a writer older than this sends none, and a malformed field is
/// dropped on its own while the rest of the object, and the record, stay.
public struct SyncQuotaPresentation: Sendable, Equatable {
    /// Company representatives (`ToolType.coreProviderRepresentatives`
    /// members) in the Mac's Overview order.
    public var coreOrder: [ToolType]?
    /// Company representatives the Mac's Overview shows.
    public var visibleCore: Set<ToolType>?
    /// Misc-page providers in the Mac's Misc page order.
    public var miscOrder: [ToolType]?
    /// Misc-page providers the Mac's Misc page shows.
    public var visibleMisc: Set<ToolType>?
    /// Whether the Mac's bars show the used or the remaining share.
    public var displayMode: DisplayMode?
    /// How old a successful reading may be before the Mac calls it stale:
    /// `staleAfterSeconds(refreshInterval:)` of the Mac's refresh interval.
    public var staleAfterSeconds: Int?
    /// Quota providers the Mac hides on their own although their company or
    /// page is shown — ChatGPT Chat while its own switch is off. A viewer
    /// places their accounts with `notVisibleOnMac`.
    public var hiddenProviders: Set<ToolType>?
    public var hiddenBuckets: [SyncQuotaHiddenBucket]?
    public var hiddenAmounts: [SyncQuotaHiddenAmount]?

    public init(coreOrder: [ToolType]? = nil, visibleCore: Set<ToolType>? = nil, miscOrder: [ToolType]? = nil,
                visibleMisc: Set<ToolType>? = nil, displayMode: DisplayMode? = nil, staleAfterSeconds: Int? = nil,
                hiddenProviders: Set<ToolType>? = nil, hiddenBuckets: [SyncQuotaHiddenBucket]? = nil,
                hiddenAmounts: [SyncQuotaHiddenAmount]? = nil) {
        self.coreOrder = coreOrder.map(Self.companies)
        self.visibleCore = visibleCore.map { Set(Self.companies(Array($0))) }
        self.miscOrder = miscOrder.map(Self.miscProviders)
        self.visibleMisc = visibleMisc.map { Set(Self.miscProviders(Array($0))) }
        self.displayMode = displayMode
        self.staleAfterSeconds = staleAfterSeconds.flatMap { Self.staleRange.contains($0) ? $0 : nil }
        self.hiddenProviders = hiddenProviders.map { Set($0.filter(\.isQuotaProvider)) }
        self.hiddenBuckets = hiddenBuckets
        self.hiddenAmounts = hiddenAmounts
    }

    /// The Mac's default quota refresh interval (`AppSettings.default`).
    public static let defaultRefreshIntervalSeconds = 600

    /// The Mac's stale bound for a refresh interval: twice the interval,
    /// never under five minutes.
    public static func staleAfterSeconds(refreshInterval: Int) -> Int { max(300, refreshInterval * 2) }

    /// The Mac's default for a stale reading when no Mac published one: the
    /// bound of the default refresh interval (1,200 seconds).
    public static let defaultStaleAfterSeconds = staleAfterSeconds(refreshInterval: defaultRefreshIntervalSeconds)

    // MARK: Bounds

    /// The encoded object is at most this many bytes, or it is ignored.
    public static let maximumBytes = 8 * 1024
    /// Each list holds at most this many entries, or that list is ignored.
    public static let maximumEntries = 64
    /// Each list entry is a ToolType raw value of at most this many bytes.
    public static let maximumEntryBytes = 64
    public static let staleRange = 60...604_800

    // MARK: Resolved values

    /// The Overview's company order: the published order, then any company
    /// it does not name in the default order (a newer company, or an older
    /// writer), as the Mac's own normalisation does.
    public var resolvedCoreOrder: [ToolType] {
        Self.completed(coreOrder ?? [], with: ToolType.coreProviderRepresentatives)
    }

    /// The Misc page order, completed the same way.
    public var resolvedMiscOrder: [ToolType] {
        Self.completed(miscOrder ?? [], with: ToolType.miscPageProviders)
    }

    /// Whether the publishing Mac shows this company on its Overview; nil
    /// when it did not say (a tool that is not a company member is nil too).
    public func isCoreVisible(_ tool: ToolType) -> Bool? {
        guard let representative = tool.coreProviderRepresentative, let visibleCore else { return nil }
        return visibleCore.contains(representative)
    }

    /// Whether the publishing Mac shows this misc provider; nil when unsaid.
    public func isMiscVisible(_ tool: ToolType) -> Bool? {
        guard tool.isMiscPageProvider, let visibleMisc else { return nil }
        return visibleMisc.contains(tool)
    }

    public var resolvedStaleAfterSeconds: Int { staleAfterSeconds ?? Self.defaultStaleAfterSeconds }

    /// Whether the publishing Mac hides this provider on its own
    /// (`hiddenProviders`); false when it did not say.
    public func isHiddenOnItsOwn(_ tool: ToolType) -> Bool { hiddenProviders?.contains(tool) ?? false }

    // MARK: Wire

    /// The object to publish, including the empty capability marker.
    /// Sets and hidden entries are sorted for deterministic bytes.
    public var wire: SyncJSON? {
        var fields: [SyncJSONKey: SyncJSON] = [:]
        func list(_ tools: [ToolType]) -> SyncJSON { .array(tools.prefix(Self.maximumEntries).map { .string($0.rawValue) }) }
        if let coreOrder { fields["core_order"] = list(coreOrder) }
        if let visibleCore { fields["visible_core"] = list(visibleCore.sorted { $0.rawValue < $1.rawValue }) }
        if let miscOrder { fields["misc_order"] = list(miscOrder) }
        if let visibleMisc { fields["visible_misc"] = list(visibleMisc.sorted { $0.rawValue < $1.rawValue }) }
        if let displayMode { fields["display_mode"] = .string(displayMode.rawValue) }
        if let staleAfterSeconds { fields["stale_after_seconds"] = .int(Int64(staleAfterSeconds)) }
        if let hiddenProviders { fields["hidden_providers"] = list(hiddenProviders.sorted { $0.rawValue < $1.rawValue }) }
        fields["hidden_buckets"] = hiddenBuckets.flatMap { SyncQuotaHiddenList.buckets.encode($0.map(\.wire)) }
        fields["hidden_amounts"] = hiddenAmounts.flatMap { SyncQuotaHiddenList.amounts.encode($0.map(\.wire)) }
        return .object(fields)
    }

    /// Reads a published `presentation` value. Nil when it is absent, not an
    /// object, over `maximumBytes`, or has no usable field. A list that is not
    /// an array of short strings, or is longer than `maximumEntries`, is
    /// dropped; unknown tool names inside a valid list are skipped, so a newer
    /// writer's companies do not void the order.
    public init?(wire: SyncJSON?) {
        guard let wire, case .object = wire, let bytes = try? wire.encoded().count, bytes <= Self.maximumBytes else {
            return nil
        }
        func tools(_ key: String) -> [ToolType]? {
            guard let items = wire[key]?.items, items.count <= Self.maximumEntries else { return nil }
            var out: [ToolType] = []
            for item in items {
                guard let raw = item.text, raw.utf8.count <= Self.maximumEntryBytes else { return nil }
                if let tool = ToolType(rawValue: raw) { out.append(tool) }
            }
            return out
        }
        let stale = wire["stale_after_seconds"]?.number.flatMap { Self.staleRange.contains(Int($0)) ? Int($0) : nil }
        self.init(coreOrder: tools("core_order"), visibleCore: tools("visible_core").map(Set.init),
                  miscOrder: tools("misc_order"), visibleMisc: tools("visible_misc").map(Set.init),
                  displayMode: wire["display_mode"]?.text.flatMap(DisplayMode.init(rawValue:)),
                  staleAfterSeconds: stale, hiddenProviders: tools("hidden_providers").map(Set.init))
        let known = Set(ToolType.allCases.filter(\.isQuotaProvider).map(\.rawValue))
        hiddenBuckets = SyncQuotaHiddenList.buckets.decode(wire["hidden_buckets"], knownProviders: known)?.compactMap { item in
            guard let provider = item["provider"]?.text else { return nil }
            if let id = item["bucket"]?.text { return .init(provider: provider, target: .bucket(id)) }
            return item["group"]?.text.map { .init(provider: provider, target: .group($0)) }
        }
        hiddenAmounts = SyncQuotaHiddenList.amounts.decode(wire["hidden_amounts"], knownProviders: known)?.compactMap { item in
            guard let provider = item["provider"]?.text,
                  let amountClass = item["class"]?.text.flatMap(SyncQuotaHiddenAmountClass.init(rawValue:)) else { return nil }
            return .init(provider: provider, amountClass: amountClass)
        }
        // An explicitly empty allowlist turns off that whole section.
        // Empty order and hiding lists have no effect on the layout.
        let hidesWholeSection = wire["visible_core"] == .array([]) || wire["visible_misc"] == .array([])
        guard hidesWholeSection || self.wire?.dictionary?.values.contains(where: { $0.items != [] }) == true
        else { return nil }
    }

    // MARK: Normalisation

    private static func companies(_ tools: [ToolType]) -> [ToolType] {
        var seen: Set<ToolType> = []
        return tools.compactMap(\.coreProviderRepresentative).filter { seen.insert($0).inserted }
    }

    private static func miscProviders(_ tools: [ToolType]) -> [ToolType] {
        var seen: Set<ToolType> = []
        return tools.filter { $0.isMiscPageProvider && seen.insert($0).inserted }
    }

    private static func completed(_ order: [ToolType], with defaults: [ToolType]) -> [ToolType] {
        var seen = Set(order)
        return order + defaults.filter { seen.insert($0).inserted }
    }
}

/// What the publishing Mac knows about an account's last refresh, from a
/// closed vocabulary. The error text behind a failure stays on the Mac.
public enum SyncQuotaAccountState: String, Sendable, Equatable, CaseIterable {
    /// The last refresh succeeded and the reading is within the stale bound.
    case ok
    /// The last refresh did not fail, but the reading is older than the
    /// publisher's `stale_after_seconds`.
    case stale
    /// The last refresh failed for a reason that is not the account's
    /// (network, provider outage); the reading is the last good one.
    case refreshFailed = "refresh_failed"
    /// The last refresh failed because the account needs the person: signed
    /// out, expired or revoked credential.
    case needsSignIn = "needs_sign_in"
}

/// The optional per-account fields a `quota_snapshot` may carry beside the
/// documented ones, read and written by one set of rules.
public struct SyncQuotaAccountExtras: Sendable, Equatable {
    /// The plan badge the Mac draws (its per-provider override, else the raw
    /// plan in the user's subscription-name format), plan-label rule
    /// (`SyncQuotaWire.safePlanLabel`: the label rule, no path, one line),
    /// 96 bytes. A badge that fails the rule is not published.
    public var planLabel: String?
    public var state: SyncQuotaAccountState?
    /// When the Mac last tried to refresh this account, successful or not.
    public var lastAttemptAt: Date?
    /// The account hash is `device-local` (no portable provider id or
    /// email), so another device's copy of the same account has a different
    /// hash.
    public var deviceLocal: Bool

    public static let planLabelLimit = 96

    public init(planLabel: String? = nil, state: SyncQuotaAccountState? = nil, lastAttemptAt: Date? = nil,
                deviceLocal: Bool = false) {
        self.planLabel = planLabel.flatMap { $0.isEmpty ? nil : SyncQuotaWire.safePlanLabel($0, limit: Self.planLabelLimit) }
        self.state = state
        self.lastAttemptAt = lastAttemptAt.flatMap { SyncQuotaWire.seconds($0) }.map { Date(timeIntervalSince1970: Double($0)) }
        self.deviceLocal = deviceLocal
    }

    public static let none = SyncQuotaAccountExtras()

    /// Adds the present fields to an account object; absent ones are omitted,
    /// so an older reader sees the documented shape unchanged.
    public func applied(to account: SyncJSON) -> SyncJSON {
        var result = account
        if let planLabel { result = result.setting("plan_label", .string(planLabel)) }
        if let state { result = result.setting("state", .string(state.rawValue)) }
        if let at = lastAttemptAt.flatMap(SyncQuotaWire.seconds) { result = result.setting("last_attempt_at", .int(at)) }
        if deviceLocal { result = result.setting("device_local", .bool(true)) }
        return result
    }

    /// Reads the fields from an account object. Each malformed field is
    /// dropped alone: a label failing the label rule, a state outside the
    /// vocabulary, an attempt time outside 1...`now` + 300, a `device_local`
    /// that is not `true`.
    public init(wire: SyncJSON, now: Int64) {
        let attempt = wire["last_attempt_at"]?.number.flatMap { (1...max(1, now + 300)).contains($0) ? $0 : nil }
        self.init(planLabel: wire["plan_label"]?.text,
                  state: wire["state"]?.text.flatMap(SyncQuotaAccountState.init(rawValue:)),
                  lastAttemptAt: attempt.map { Date(timeIntervalSince1970: Double($0)) },
                  deviceLocal: wire["device_local"] == .bool(true))
    }
}
