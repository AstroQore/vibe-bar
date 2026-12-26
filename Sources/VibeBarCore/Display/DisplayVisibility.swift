import Foundation

/// What is switched on, resolved once per settings change
/// (`SettingsStore.displayVisibility`). Every surface that draws quota asks
/// this value, or draws quotas that already went through `project(_:)`.
///
/// Off is a display state. A hidden quota is still polled, cached, recorded
/// and answered over MCP: one account read carries the quota and its credits
/// together, and its history has to stay whole for when it is shown again.
public struct DisplayVisibility: Equatable, Sendable {
    /// Companies whose pages, cards and totals are drawn.
    public let companies: Set<ToolType>
    /// `companies`, plus those only a saved layout still draws
    /// (`DisplayItemID.savedLayouts(of:)`).
    let drawnCompanies: Set<ToolType>
    private let offItems: Set<DisplayItemID>
    private let bucketRules: [ToolType: BucketRule]

    /// Which of a tool's buckets are drawn. A tool with no rule draws all.
    private enum BucketRule: Equatable, Sendable {
        case none
        case only(Set<String>)
        case except(Set<String>)

        func allows(_ bucketID: String) -> Bool {
            switch self {
            case .none: false
            case let .only(ids): ids.contains(bucketID)
            case let .except(ids): !ids.contains(bucketID)
            }
        }
    }

    public init(settings: AppSettings) {
        companies = Set(settings.visibleCoreProviderList)
        drawnCompanies = companies.union(settings.companiesInSavedLayouts)
        let off = Set(DisplayItemCatalog.all.filter { !settings.isDisplayItemOn($0) }.map(\.id))
        offItems = off

        func buckets(_ items: [DisplayItem]) -> Set<String> {
            items.reduce(into: []) { $0.formUnion($1.bucketIDs ?? []) }
        }
        var rules: [ToolType: BucketRule] = [:]
        for tool in Set(DisplayItemCatalog.all.flatMap(\.tools)) {
            guard let company = tool.coreProviderRepresentative, drawnCompanies.contains(company) else {
                rules[tool] = BucketRule.none
                continue
            }
            let items = DisplayItemCatalog.all.filter { $0.coversBuckets && $0.tools.contains(tool) }
            let shown = buckets(items.filter { !off.contains($0.id) })
            let hidden = buckets(items.filter { off.contains($0.id) })
            if items.contains(where: { $0.bucketIDs == nil && off.contains($0.id) }) {
                rules[tool] = shown.isEmpty ? BucketRule.none : .only(shown)
            } else if !hidden.isEmpty {
                rules[tool] = .except(hidden)
            }
        }
        bucketRules = rules
    }

    // MARK: Sources

    /// Whether the source itself is on and its company is drawn.
    public func shows(_ id: DisplayItemID) -> Bool {
        guard let item = DisplayItemCatalog.item(id) else { return false }
        return !offItems.contains(id) && drawnCompanies.contains(item.company)
    }

    public func showsBucket(tool: ToolType, id: String) -> Bool {
        bucketRules[tool]?.allows(id) ?? true
    }

    /// Whether any bucket of the tool can be drawn.
    public func showsQuota(_ tool: ToolType) -> Bool {
        bucketRules[tool] != BucketRule.none && !RetiredQuotaProviders.contains(tool)
    }

    /// Whether the tool's own windows are on — not merely a grant beside
    /// them. Reset credits and "sign in" hints belong to these.
    public func showsMainQuota(_ tool: ToolType) -> Bool {
        switch bucketRules[tool] {
        case nil, .except: true
        case .none?, .only: false
        }
    }

    public func showsSubscriptionCredits(_ tool: ToolType) -> Bool {
        guard let item = DisplayItemCatalog.all.first(where: { $0.kind == .subscriptionCredits && $0.tools.contains(tool) })
        else { return true }
        return shows(item.id)
    }

    public func showsAPICredits(_ provider: ConsoleCreditProvider) -> Bool {
        DisplayItemCatalog.item(provider).map { shows($0.id) } ?? false
    }

    /// Whether a card names the tool's product: its quota is drawn, or it has
    /// subscription credits that can be. Otherwise the card is there only for
    /// a balance that belongs to neither.
    public func namesProduct(_ tool: ToolType) -> Bool {
        showsQuota(tool) || DisplayItemCatalog.all.contains { $0.kind == .subscriptionCredits && $0.tools.contains(tool) }
    }

    /// Whether the tool's token usage and cost are listed. These come from
    /// local logs, not from an account, so they follow the company, and a
    /// product's own switch where the source *is* the product.
    public func showsUsage(_ tool: ToolType) -> Bool {
        guard let company = tool.coreProviderRepresentative, companies.contains(company) else { return false }
        return !DisplayItemCatalog.all.contains {
            $0.kind == .product && $0.tools.contains(tool) && offItems.contains($0.id)
        }
    }

    /// Whether a company's quota card has anything to draw.
    public func showsQuotaCard(_ company: ToolType) -> Bool {
        DisplayItemCatalog.sources(of: company).contains { shows($0.id) }
    }

    /// The products drawn in a company's quota card, in catalogue order. A
    /// secondary product that was never set up (`isSetUp`) adds no section
    /// beside another; alone it keeps the card, which says how to sign in.
    public func quotaCardMembers(of company: ToolType, isSetUp: (ToolType) -> Bool) -> [ToolType] {
        let shown = company.coreProviderMembers.filter(showsQuota)
        guard shown.count > 1 else { return shown }
        return shown.filter { $0 == company || isSetUp($0) }
    }

    /// Whether a company has a page: a quota card, or usage of its own.
    public func showsPage(_ tool: ToolType) -> Bool {
        guard let company = tool.coreProviderRepresentative else { return false }
        return companies.contains(company)
            && (showsQuotaCard(company) || company.coreProviderMembers.contains(where: showsUsage))
    }

    /// Whether pages, records and alerts cover the tool's company. A company
    /// only a saved layout still draws is not on any of them.
    public func showsCompany(of tool: ToolType) -> Bool {
        tool.coreProviderRepresentative.map(companies.contains) ?? true
    }

    // MARK: Projection

    /// The part of a reading that is switched on. The one place buckets and
    /// credits are filtered; caches, history and the published reading keep
    /// the whole of it.
    public func project(_ quota: AccountQuota) -> AccountQuota {
        let rule = bucketRules[quota.tool]
        let keepsCredits = showsSubscriptionCredits(quota.tool)
        guard rule != nil || !keepsCredits else { return quota }
        var projected = quota
        if let rule { projected.buckets.removeAll { !rule.allows($0.id) } }
        if !showsMainQuota(quota.tool) {
            projected.resetCredits = nil
            projected.usageBreakdown = nil
        }
        if !keepsCredits || !showsBucket(tool: .claude, id: "duet_weekly") {
            projected.providerExtras = quota.providerExtras?.keeping(
                subscriptionCredits: keepsCredits,
                duet: showsBucket(tool: .claude, id: "duet_weekly")
            )
        }
        return projected
    }
}

private extension ProviderExtras {
    /// Duet's dollars ride in the same credits value as the subscription's
    /// own balance, so each is dropped on its own.
    func keeping(subscriptionCredits keepsCredits: Bool, duet keepsDuet: Bool) -> ProviderExtras {
        var credits = subscriptionCredits
        switch credits {
        case .codex?:
            if !keepsCredits { credits = nil }
        case let .claude(prepaid, promotions)?:
            credits = .claude(
                prepaid: keepsCredits ? prepaid : .unread(.notRequested),
                promotions: promotions.filter { $0.bucketID == nil ? keepsCredits : keepsDuet }
            )
        case nil:
            break
        }
        return ProviderExtras(
            tool: tool,
            creditsRemainingUSD: keepsCredits ? creditsRemainingUSD : nil,
            creditsTopupURL: creditsTopupURL,
            extraUsageSpendUSD: keepsCredits ? extraUsageSpendUSD : nil,
            extraUsageLimitUSD: keepsCredits ? extraUsageLimitUSD : nil,
            extraUsageEnabled: keepsCredits && extraUsageEnabled,
            updatedAt: updatedAt,
            ollamaCredits: ollamaCredits,
            tokenPass: tokenPass,
            subscriptionCredits: credits,
            apiCredits: apiCredits,
            subscriptionCreditsObservedAt: subscriptionCreditsObservedAt
        )
    }
}
