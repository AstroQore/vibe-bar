import Foundation

extension SyncQuota {
    static func latestAmountObservation(in local: DeviceSyncLocalQuota, now: Int64) -> Int64? {
        let quota = local.snapshot
        let buckets = local.untrimmedBuckets ?? quota?.buckets ?? []
        let extras = quota?.providerExtras
        let api = extras?.apiCredits?.wallets ?? []
        let times = buckets.compactMap { $0.amount?.observedAt }
            + [quota?.resetCredits?.observation?.observedAt, extras?.subscriptionCreditsObservedAt].compactMap { $0 }
            + api.map(\.observedAt) + api.compactMap { $0.spend?.observedAt }
        return times.compactMap { observation($0, now: now) }.max()
    }

    static func money(_ amount: QuotaAmount?, usedPPM: Int64?, now: Int64) -> SyncQuotaMoney? {
        guard let amount, let unit = amount.unit, amount.isPublishableReading,
              let at = observation(amount.observedAt, now: now) else { return nil }
        let wireUnit: String
        switch unit {
        case .currency(let code):
            guard code != "credits" else { return nil }
            wireUnit = code
        case .credits: wireUnit = "credits"
        case .other: return nil
        }
        let money = SyncQuotaMoney(unit: wireUnit, limit: amount.limit, remaining: amount.remaining, observedAt: at)
        return money?.agrees(with: usedPPM) == true ? money : nil
    }

    static func resetInventory(_ local: ResetCredits?, bucketIDs: [String], now: Int64) -> SyncQuotaResetCredits? {
        guard let reading = local?.observation, let at = observation(reading.observedAt, now: now),
              (0...1_000).contains(reading.available) else { return nil }
        let publishedIDs = Set(bucketIDs.map { SyncJSONKey($0) })
        let credits = reading.credits.compactMap { credit -> SyncQuotaResetCredits.Credit? in
            guard let expiry = seconds(credit.expiresAt) else { return nil }
            var seen: Set<SyncJSONKey> = []
            let clears = (credit.clears ?? []).filter {
                let key = SyncJSONKey($0)
                return SyncQuotaWire.label($0, limit: 160) != nil && publishedIDs.contains(key) && seen.insert(key).inserted
            }
            return .init(expiresAt: expiry, clears: clears.isEmpty ? nil : Array(clears.prefix(128)))
        }.sorted { $0.expiresAt < $1.expiresAt }
        return .init(observedAt: at, available: Int64(reading.available),
                     credits: credits.isEmpty || reading.available == 0 ? nil : Array(credits.prefix(min(32, reading.available))))
    }

    static func wallets(_ extras: ProviderExtras?, now: Int64) -> [SyncQuotaWallet]? {
        guard let extras else { return nil }
        var candidates: [SyncJSON] = []
        if let api = extras.apiCredits, api.source != .manual {
            candidates += api.wallets.compactMap { apiWallet($0, now: now) }
        }
        if let credits = extras.subscriptionCredits, let at = observation(extras.subscriptionCreditsObservedAt, now: now) {
            let unit: String
            let balance: Double?
            switch credits {
            case .codex(let value):
                unit = "credits"
                balance = value
            case .claude(let prepaid, _):
                // The empty response has no currency. USD is the only
                // supported Claude prepaid wallet; the read proves its zero.
                unit = "USD"
                balance = prepaid.lastReading(readAt: Date(timeIntervalSince1970: Double(at)))?.usd
            }
            if let balance, balance.isFinite, abs(balance) <= Double(SyncQuotaMoney.maximumMicros) / 1_000_000,
               let total = micros(Decimal(balance), minimum: -SyncQuotaMoney.maximumMicros) {
                candidates.append(.object(["class": .string("subscription"), "unit": .string(unit),
                                           "observed_at": .int(at), "total_micros": total]))
            }
        }
        let wallets = SyncQuotaWallet.decode(.array(candidates), now: now)
        return wallets?.isEmpty == false ? wallets : nil
    }

    private static func apiWallet(_ wallet: APICreditWallet, now: Int64) -> SyncJSON? {
        let at = observation(wallet.observedAt, now: now)
        let spend = wallet.spend.flatMap { spend -> SyncJSON? in
            guard let observed = observation(spend.observedAt, now: now),
                  let start = spend.periodStart.flatMap(seconds), start <= observed,
                  let used = micros(spend.used) else { return nil }
            return SyncJSON.object(["period": .string("month"), "period_start": .int(start),
                                    "used_micros": used, "observed_at": .int(observed)])
                .setting("limit_micros", micros(spend.limit, minimum: 1))
        }
        let total = at == nil ? nil : micros(wallet.total, minimum: -SyncQuotaMoney.maximumMicros)
        let grants = at == nil ? [] : wallet.grants.compactMap(grant).sorted {
            ($0.expiresAt ?? .max) < ($1.expiresAt ?? .max)
        }
        let hasBalance = total != nil || !grants.isEmpty
        guard let observed = hasBalance ? at : spend?["observed_at"]?.number else { return nil }
        return SyncJSON.object(["class": .string("api"), "unit": .string(wallet.unit), "observed_at": .int(observed)])
            .setting("total_micros", total)
            .setting("topped_up_micros", hasBalance ? micros(wallet.toppedUp) : nil)
            .setting("granted_micros", hasBalance ? micros(wallet.granted) : nil)
            .setting("grants", grants.isEmpty ? nil : .array(grants.prefix(32).map(\.wire)))
            .setting("spend", spend)
    }

    private static func grant(_ grant: APICreditGrant) -> SyncQuotaWallet.Grant? {
        guard let remaining = micros(grant.remaining) else { return nil }
        var value = SyncJSON.object(["kind": .string(grant.kind.rawValue), "state": .string(grant.state.rawValue),
                                     "remaining_micros": remaining])
        if let limit = grant.limit {
            guard let amount = micros(limit, minimum: 1) else { return nil }
            value = value.setting("limit_micros", amount)
        }
        if let startsAt = grant.startsAt {
            guard let time = seconds(startsAt) else { return nil }
            value = value.setting("starts_at", .int(time))
        }
        if let expiresAt = grant.expiresAt {
            guard let time = seconds(expiresAt) else { return nil }
            value = value.setting("expires_at", .int(time))
        }
        return SyncQuotaWallet.Grant(wire: value)
    }

    private static func micros(_ value: Decimal?, minimum: Int64 = 0) -> SyncJSON? {
        let maximum = SyncQuotaMoney.maximumMicros
        guard let value, !value.isNaN,
              value >= Decimal(minimum) / 1_000_000, value <= Decimal(maximum) / 1_000_000 else { return nil }
        var scaled = value * 1_000_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        return .int(NSDecimalNumber(decimal: rounded).int64Value)
    }

    private static func observation(_ date: Date?, now: Int64) -> Int64? {
        guard let at = date.flatMap(seconds), at <= now + 300, isRecent(at, now: now) else { return nil }
        return at
    }
}

extension SyncQuota.Entry {
    /// Reuse quota readings without reviving amounts that became ineligible.
    func droppingStaleAmounts(now: Int64, after: Int64 = 0) -> Self {
        SyncQuota.decodeEntry(SyncQuotaFitting.freshAmounts(in: wire(now: now), now: now, after: after), now: now) ?? self
    }

    /// Reconcile independent observations. A bucket amount can travel only
    /// with its own reading, even when two readings have the same percentage.
    func reconcilingAmounts(with incoming: Self, now: Int64, keepQuota: Bool) -> Self {
        let old = wire(now: now)
        let new = incoming.wire(now: now)
        let base = keepQuota ? old : new
        func prefer(_ next: SyncJSON?, over prior: SyncJSON?) -> SyncJSON? {
            guard let next else { return keepQuota ? prior : nil }
            guard let prior, (next["observed_at"]?.number ?? 0) < (prior["observed_at"]?.number ?? 0) else { return next }
            return prior
        }

        let previousBuckets = Dictionary((old["buckets"]?.items ?? []).compactMap { bucket in
            bucket["id"]?.text.map { (SyncJSONKey($0), bucket) }
        }, uniquingKeysWith: { first, _ in first })
        let projectedBuckets = (base["buckets"]?.items ?? []).map { bucket in
            guard !keepQuota, let id = bucket["id"]?.text, let money = bucket["money"],
                  let previous = previousBuckets[SyncJSONKey(id)],
                  let prior = previous["money"],
                  (money["observed_at"]?.number ?? 0) < (prior["observed_at"]?.number ?? 0) else { return bucket }
            let sameReading = fetchedAt == incoming.fetchedAt && previous.without(["money"]) == bucket.without(["money"])
            return bucket.setting("money", sameReading ? prior : nil)
        }

        let oldWallets = old["credits"]?.items ?? []
        let newWallets = new["credits"]?.items ?? []
        func walletKey(_ wallet: SyncJSON) -> String {
            (wallet["class"]?.text ?? "") + "/" + (wallet["unit"]?.text ?? "")
        }
        let oldByKey = Dictionary(oldWallets.map { (walletKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        let newByKey = Dictionary(newWallets.map { (walletKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        let balanceFields: [SyncJSONKey] = ["total_micros", "topped_up_micros", "granted_micros", "grants"]
        func balance(_ wallet: SyncJSON?) -> SyncJSON? {
            guard let wallet, wallet["total_micros"] != nil || wallet["grants"] != nil else { return nil }
            return wallet.setting("spend", nil)
        }
        let keys = newWallets.map(walletKey) + (keepQuota ? oldWallets.map(walletKey).filter { newByKey[$0] == nil } : [])
        let wallets = keys.compactMap { key -> SyncJSON? in
            let new = newByKey[key]
            let old = oldByKey[key]
            let spend = prefer(new?["spend"], over: old?["spend"])
            if let balance = prefer(balance(new), over: balance(old)) {
                return balance.setting("spend", spend)
            }
            guard let spend, let wallet = new ?? old else { return nil }
            return wallet.without(balanceFields)
                .setting("observed_at", spend["observed_at"]).setting("spend", spend)
        }
        let candidate = base.setting("buckets", .array(projectedBuckets))
            .setting("credits", wallets.isEmpty ? nil : .array(Array(wallets.prefix(8))))
            .setting("reset_credits", prefer(new["reset_credits"], over: old["reset_credits"]))
        return SyncQuota.decodeEntry(candidate, now: now) ?? (keepQuota ? self : incoming)
    }

    func differsForPublication(from old: Self, now: Int64) -> Bool {
        let current = wire(now: now).setting("last_attempt_at", nil)
        let previous = old.wire(now: now).setting("last_attempt_at", nil)
        return Self.ignoringSmallObservationChanges(current, previous: previous) != previous
    }

    private static func ignoringSmallObservationChanges(_ current: SyncJSON, previous: SyncJSON?) -> SyncJSON {
        // Match arrays by their wire position. Differences in ordering and
        // any non-time field remain material.
        if let items = current.items {
            let before = previous?.items ?? []
            return .array(items.enumerated().map { index, item in
                ignoringSmallObservationChanges(item, previous: index < before.count ? before[index] : nil)
            })
        }
        guard let values = current.dictionary else { return current }
        return .object(values.reduce(into: [:]) { result, pair in
            let old = previous?.dictionary?[pair.key]
            if pair.key.text == "observed_at", let then = old?.number, let now = pair.value.number,
               now - then <= 21_600 {
                result[pair.key] = old
            } else {
                result[pair.key] = ignoringSmallObservationChanges(pair.value, previous: old)
            }
        })
    }
}
