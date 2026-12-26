import Foundation

extension AppSettings {
    /// The API-credit sources that may be requested now. Cost Privacy Mode
    /// stops the OpenAI Platform read and its browser import.
    package var readableConsoleCredits: Set<ConsoleCreditProvider> {
        costData.privacyModeEnabled ? enabledConsoleCredits.subtracting([.openAI]) : enabledConsoleCredits
    }

    /// Whether a source's own switch is on, whatever its company's says.
    public func isDisplayItemOn(_ item: DisplayItem) -> Bool {
        if case let .apiCredits(provider) = item.kind {
            return provider.map(enabledConsoleCredits.contains) ?? false
        }
        return displayItems?[item.id.rawValue] ?? item.isOnByDefault
    }

    /// Sets a source's switch. An API-credit switch is written to both keys:
    /// `enabledConsoleCredits` is what builds from before `displayItems`
    /// read, and stays the one this build reads back.
    public mutating func setDisplayItem(_ item: DisplayItem, on: Bool) {
        if case let .apiCredits(provider) = item.kind {
            guard let provider else { return }
            if on { enabledConsoleCredits.insert(provider) } else { enabledConsoleCredits.remove(provider) }
        }
        displayItems = displayItems ?? [:]
        displayItems?[item.id.rawValue] = on
    }

    /// Whether a source is on as its Settings row shows it. A company with a
    /// single source has one switch, and that switch is the company's.
    public func isSourceOn(_ item: DisplayItem) -> Bool {
        isDisplayItemOn(item) && (item.hasCompanySwitch || isCoreProviderVisible(item.company))
    }

    /// Sets a source's switch from its Settings row.
    public mutating func setSource(_ item: DisplayItem, on: Bool) {
        guard !item.hasCompanySwitch else { return setDisplayItem(item, on: on) }
        setCoreProviderVisible(on, for: item.company)
        if on, !isDisplayItemOn(item) { setDisplayItem(item, on: true) }
    }

    /// Companies hidden before hiding reached the menu bar, mini windows and
    /// E-ink panels, whose saved layouts still draw them.
    public var companiesInSavedLayouts: Set<ToolType> {
        Set(ToolType.coreProviderRepresentatives.filter {
            displayItems?[DisplayItemID.savedLayouts(of: $0).rawValue] == true
        })
    }

    /// The person has now said what they want of this company everywhere.
    public mutating func forgetSavedLayouts(of tool: ToolType) {
        guard let company = tool.coreProviderRepresentative else { return }
        displayItems?.removeValue(forKey: DisplayItemID.savedLayouts(of: company).rawValue)
    }

    /// Runs once, on the first settings file without a `displayItems` key.
    /// Until then hiding a company left it in the menu bar, open mini windows
    /// and E-ink slides that name it; those keep drawing it until its switch
    /// is next used, so an update takes nothing off the screen.
    mutating func migrateDisplayItems() {
        guard displayItems == nil else { return }
        var items: [String: Bool] = [:]
        let named = Set(savedLayoutFieldIDs.compactMap {
            EInkDataAssembler.selector(fieldID: $0)?.tool.coreProviderRepresentative
        } + savedLogoTools.compactMap(\.coreProviderRepresentative))
        for company in named.subtracting(visibleCoreProviderList) {
            items[DisplayItemID.savedLayouts(of: company).rawValue] = true
        }
        displayItems = items
    }

    /// Tools whose mark a visible strip draws, with or without a quota.
    private var savedLogoTools: [ToolType] {
        menuBarItems.filter(\.isVisible).compactMap(\.composition).filter(\.isEnabled).flatMap(\.tokens).compactMap {
            switch $0.kind {
            case let .logo(tool): tool
            case let .brandLogo(logo): logo.tool
            default: nil
            }
        }
    }

    /// Field ids of the layouts a person arranged or has on screen. The stock
    /// mini window lists every known field, which says nothing about intent.
    private var savedLayoutFieldIDs: Set<String> {
        var ids = Set<String>()
        for item in menuBarItems where item.isVisible {
            if let strip = item.composition, strip.isEnabled {
                ids.formUnion(strip.referencedFieldIds)
            } else if item.layout != .iconOnly {
                ids.formUnion(item.selectedFieldIds)
            }
        }
        let stock = Set(Self.defaultMiniWindow.selectedFieldIds)
        for window in miniWindow.windows {
            if window.displayMode == .custom {
                ids.formUnion(miniCanvasLayouts[window.id.uuidString]?.elements.compactMap(\.fieldID) ?? [])
            } else if window.wasOpen || !stock.isSubset(of: window.fieldIds) {
                ids.formUnion(window.fieldIds)
            }
        }
        if einkSync.syncEnabled { ids.formUnion(einkSync.selectedQuotaFieldIDs(layouts: einkCanvasLayouts)) }
        return ids
    }
}
