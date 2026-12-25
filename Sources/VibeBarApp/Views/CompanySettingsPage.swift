import SwiftUI
import VibeBarCore

/// A company's Settings page: its sources first, each with one switch and its
/// own connection controls, then what belongs to the company as a whole.
struct CompanySettingsPage: View {
    let company: ToolType
    let density: Theme.Density

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    private var sources: [DisplayItem] { DisplayItemCatalog.sources(of: company) }

    var body: some View {
        let sources = sources
        let hasCompanySwitch = sources.count > 1
        if hasCompanySwitch || isInSavedLayoutsOnly {
            SettingsSectionCard(title: company.vendorName, density: density) {
                if hasCompanySwitch { companySwitch }
                if isInSavedLayoutsOnly { savedLayoutsNote }
            }
        }
        SettingsSectionCard(title: SourceSwitchCopy.sourcesTitle, density: density) {
            SourceList(sources: sources)
            if let help = SourceSwitchCopy.sourcesHelp {
                Text(help)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if company == .grok {
            GrokDesktopHookCard(controller: environment.grokDesktopHook, density: density)
        }
        SettingsSectionCard(title: L10n.Settings.planBadge, density: density) {
            PlanBadgeRows(company: company)
        }
        SettingsSectionCard(title: L10n.Settings.connectionHealth, density: density) {
            connectionCheck
        }
    }

    // MARK: Company switch

    private var companySwitch: some View {
        HStack(spacing: 10) {
            CompanyBrandIconView(tool: company, size: 20)
                .frame(width: 24, height: 24)
            Text(SourceSwitchCopy.showProvider)
                .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 12)
            Toggle(SourceSwitchCopy.showProvider, isOn: Binding(
                get: { settingsStore.settings.isCoreProviderVisible(company) },
                set: { settingsStore.settings.setCoreProviderVisible($0, for: company) }
            ))
            .settingsSwitch()
        }
    }

    private var isInSavedLayoutsOnly: Bool {
        settingsStore.settings.companiesInSavedLayouts.contains(company)
    }

    /// Hidden before hiding reached the menu bar, mini windows and E-ink.
    private var savedLayoutsNote: some View {
        HStack(spacing: 10) {
            if let note = SourceSwitchCopy.savedLayoutsOnly { sourceCaption(note) }
            Spacer(minLength: 12)
            Button(SourceSwitchCopy.hideInLayouts) {
                settingsStore.settings.setCoreProviderVisible(false, for: company)
            }
        }
    }

    // MARK: Connection

    private var connectionCheck: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                Button {
                    for member in company.coreProviderMembers {
                        environment.recheckPrimaryRouteHealth(provider: member)
                    }
                } label: {
                    Label(L10n.Settings.checkConnections(company: company.vendorName), systemImage: "checkmark.circle")
                }
                if company.supportsStatusPage {
                    Link(L10n.Settings.openStatusPage(company: company.vendorName), destination: company.statusPageURL)
                        .font(.caption)
                }
            }
            if let id = ProviderCatalog.quotaIdentity(tool: company, bucketID: nil)?.company.id {
                ExitRegionGuardRow(company: id)
            }
        }
    }
}

extension View {
    /// The one switch style Settings gives a source, a company or a misc
    /// provider: small, trailing, its label read by VoiceOver only because
    /// the row beside it already draws the words.
    func settingsSwitch() -> some View {
        toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
    }
}

// MARK: - Sources

/// The rows of a company's sources. One open row at a time would hide the
/// controls being compared, so each opens on its own.
private struct SourceList: View {
    let sources: [DisplayItem]

    @State private var expanded: Set<DisplayItemID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                if index > 0 { Divider() }
                SourceRow(source: source, isExpanded: expanded.contains(source.id)) {
                    if expanded.remove(source.id) == nil { expanded.insert(source.id) }
                }
            }
        }
        .onAppear {
            // A demo capture opens the rows it is a picture of.
            guard DemoMode.isEnabled,
                  let ids = ProcessInfo.processInfo.environment["VIBEBAR_DEMO_EXPANDED_SOURCES"] else { return }
            expanded = Set(ids.split(separator: ",").map { DisplayItemID(rawValue: String($0)) })
        }
    }
}

private struct SourceRow: View {
    let source: DisplayItem
    let isExpanded: Bool
    let toggleExpanded: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var quotaService: QuotaService

    private static let chevronWidth: CGFloat = 12
    private static let markWidth: CGFloat = 20
    private static let spacing: CGFloat = 10

    var body: some View {
        let status = SourceStatus.resolve(
            source, environment: environment, settings: settingsStore.settings, quotaService: quotaService
        )
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Self.spacing) {
                Button(action: toggleExpanded) {
                    HStack(spacing: Self.spacing) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: Self.chevronWidth)
                        mark.frame(width: Self.markWidth, height: Self.markWidth)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(isOn ? Color.primary : Color.secondary)
                            SourceStatusLine(status: status)
                        }
                        Spacer(minLength: 12)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(status.label)
                Toggle(source.name, isOn: Binding(
                    get: { settingsStore.settings.isSourceOn(source) },
                    set: { settingsStore.settings.setSource(source, on: $0) }
                ))
                .settingsSwitch()
                // With the company off there is nothing for it to switch.
                .disabled(!isCompanyOn)
            }
            .padding(.vertical, 9)
            if isExpanded {
                SourceControls(source: source, isOn: isOn)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, Self.chevronWidth + Self.markWidth + Self.spacing * 2)
                    .padding(.bottom, 12)
            }
        }
    }

    private var isCompanyOn: Bool {
        !source.hasCompanySwitch || settingsStore.settings.isCoreProviderVisible(source.company)
    }

    private var isOn: Bool { isCompanyOn && settingsStore.settings.isSourceOn(source) }

    @ViewBuilder
    private var mark: some View {
        switch source.kind {
        case .subscriptionCredits:
            Image(systemName: "creditcard").foregroundStyle(.secondary)
        case .apiCredits:
            Image(systemName: "curlybraces").foregroundStyle(.secondary)
        case .subscriptionQuota, .product:
            if source.bucketIDs != nil {
                Image(systemName: "person.2").foregroundStyle(.secondary)
            } else if let tool = source.tools.first {
                ToolBrandIconView(tool: tool, size: 16)
            }
        }
    }
}

/// One line saying whether a source can be read, from what the app already
/// holds: no file, Keychain or network access.
private enum SourceStatus: Equatable {
    case ready
    case needsSetup
    /// Signed in, and the account returned nothing for this source.
    case notReported
    case waiting
    case off
    case failed(String)

    var label: String {
        switch self {
        case .ready: L10n.Settings.ready
        case .needsSetup: L10n.Settings.needsSetup
        case .notReported: SourceSwitchCopy.notReported
        case .waiting: L10n.Common.Updated.never
        case .off: L10n.Common.off
        case let .failed(reason): reason
        }
    }

    var color: Color {
        switch self {
        case .ready: .green
        case .failed: .orange
        case .needsSetup, .notReported, .waiting, .off: .secondary
        }
    }

    @MainActor
    static func resolve(
        _ source: DisplayItem, environment: AppEnvironment, settings: AppSettings, quotaService: QuotaService
    ) -> SourceStatus {
        if case let .apiCredits(provider) = source.kind {
            guard let provider, settings.enabledConsoleCredits.contains(provider) else { return .off }
            let reading = environment.consoleCreditReadings[provider]
            if let failure = reading?.failure {
                return failure == .noCredential ? .needsSetup : .failed(consoleCreditFailureMessage(failure))
            }
            return reading?.credits == nil ? .needsSetup : .ready
        }
        // The first covered account that answers speaks for the source: Grok
        // Build reads one pool through two sign-ins.
        let accounts = source.tools.compactMap { environment.account(for: $0) }
        var firstFailure: String?
        var isSignedIn = false
        var answered = false
        for account in accounts {
            // The unprojected reading: a source that is off is still read.
            let quota = quotaService.cachedQuota(for: account.id)
            if let error = quotaService.lastErrorByAccount[account.id],
               account.source != .notConfigured || quota?.buckets.isEmpty == false {
                firstFailure = firstFailure ?? error.userFacingMessage
                continue
            }
            guard account.source != .notConfigured || quota?.hasUsageData == true else { continue }
            isSignedIn = true
            guard let quota else { continue }
            if source.isReported(in: quota) { return .ready }
            answered = true
        }
        if let firstFailure { return .failed(firstFailure) }
        if answered { return .notReported }
        return isSignedIn ? .waiting : .needsSetup
    }
}

private extension DisplayItem {
    func isReported(in quota: AccountQuota) -> Bool {
        switch kind {
        case .subscriptionQuota, .product:
            guard let bucketIDs else { return !quota.buckets.isEmpty }
            return quota.buckets.contains { bucketIDs.contains($0.id) }
        case .subscriptionCredits:
            return quota.providerExtras?.subscriptionCredits != nil || quota.providerExtras?.extraUsageEnabled == true
        case .apiCredits:
            return false
        }
    }
}

private struct SourceStatusLine: View {
    let status: SourceStatus

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(status.color)
                .frame(width: 6, height: 6)
            Text(status.label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(status.label)
        }
    }
}

// MARK: - Controls

/// What one source's row opens to: its own sign-in and route health.
private struct SourceControls: View {
    let source: DisplayItem
    let isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch source.id {
            case .chatGPTQuota: CodexSourceControls()
            case .claudeQuota: ClaudeSourceControls()
            case .chatGPTCredits, .claudeCredits, .claudeDuet: sharedSignIn
            case .openAIAPICredits, .anthropicAPICredits:
                if case let .apiCredits(provider?) = source.kind {
                    ConsoleCreditControls(provider: provider)
                        .disabled(!isOn)
                    if let help = SourceSwitchCopy.readWhileOn { sourceCaption(help) }
                }
            case .geminiWebQuota: GeminiWebSourceControls()
            case .antigravityQuota: AntigravitySourceControls()
            case .grokAll: GrokBuildSourceControls()
            case .museCodeQuota: MuseCodeSourceControls()
            case .museAgentQuota: MuseSourceControls()
            case .devinQuota: DevinSourceControls()
            case .mistralVibeQuota: MistralVibeSourceControls()
            default: EmptyView()
            }
        }
    }

    /// Read with the subscription's quota, by the same sign-in.
    private var sharedSignIn: some View {
        let owner = DisplayItemCatalog.sources(of: source.company).first { $0.bucketIDs == nil && $0.coversBuckets }
        return sourceCaption(SourceSwitchCopy.sharedSignIn(source: owner?.name ?? source.company.vendorName))
    }
}

private func sourceCaption(_ text: String) -> some View {
    Text(text)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
}

/// A detected or missing sign-in, in the words of the source it belongs to.
private func signInLabel(_ text: String, isPresent: Bool) -> some View {
    Label(text, systemImage: isPresent ? "checkmark.circle" : "exclamationmark.circle")
        .font(.caption)
        .foregroundStyle(isPresent ? Color.green : Color.secondary)
        .fixedSize(horizontal: false, vertical: true)
}

/// The same three actions for every provider the app keeps one saved web
/// session for: import it, sign in here, delete it.
private struct WebSessionControls: View {
    let isSaved: Bool
    let isImporting: Bool
    let status: BrowserCookieImportStatus?
    let importSession: () -> Void
    var signIn: (() -> Void)?
    let delete: () -> Bool

    @State private var deleteFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(action: importSession) {
                    Label(L10n.Onboarding.Cookies.importFromBrowser, systemImage: "safari")
                }
                .disabled(isImporting)
                if let signIn {
                    Button(action: signIn) {
                        Label(L10n.Onboarding.Cookies.openWebViewLogin, systemImage: "person.badge.key")
                    }
                }
                Button(role: .destructive) {
                    deleteFailed = !delete()
                } label: {
                    Label(L10n.Settings.deleteCookies, systemImage: "trash")
                }
                .disabled(!isSaved)
            }
            .disabled(DemoMode.isEnabled)
            if isSaved { signInLabel(L10n.Onboarding.Cookies.saved, isPresent: true) }
            if let status { BrowserCookieImportStatusText(status: status) }
            if deleteFailed {
                Text(L10n.Settings.couldNotDeleteCookies)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

private struct UsageModePicker<Mode: Hashable & Identifiable & CaseIterable>: View where Mode.AllCases: RandomAccessCollection {
    @Binding var selection: Mode
    let label: (Mode) -> String
    let detail: (Mode) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(L10n.Settings.usageSource, selection: $selection) {
                ForEach(Mode.allCases) { Text(label($0)).tag($0) }
            }
            .fixedSize()
            sourceCaption(detail(selection))
        }
    }
}

private struct CodexSourceControls: View {
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        UsageModePicker(selection: $settingsStore.settings.codexUsageMode, label: \.label, detail: \.detail)
        WebSessionControls(
            isSaved: environment.hasOpenAIWebCookies,
            isImporting: environment.isImportingOpenAIBrowserCookies,
            status: environment.openAIBrowserCookieImportStatus,
            importSession: { environment.importOpenAIBrowserCookies() },
            signIn: { environment.openOpenAIWebLogin() },
            delete: { environment.deleteOpenAIWebCookies() }
        )
        RouteHealthRows(tools: [.codex])
    }
}

private struct ClaudeSourceControls: View {
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        UsageModePicker(selection: $settingsStore.settings.claudeUsageMode, label: \.label, detail: \.detail)
        WebSessionControls(
            isSaved: environment.hasClaudeWebCookies,
            isImporting: environment.isImportingClaudeBrowserCookies,
            status: environment.claudeBrowserCookieImportStatus,
            importSession: { environment.importClaudeBrowserCookies() },
            signIn: { environment.openClaudeWebLogin() },
            delete: { environment.deleteClaudeWebCookies() }
        )
        RouteHealthRows(tools: [.claude])
    }
}

private struct GeminiWebSourceControls: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        sourceCaption(GeminiUsageMode.webOnly.detail)
        WebSessionControls(
            isSaved: environment.hasGeminiWebCookies,
            isImporting: environment.isImportingGeminiBrowserCookies,
            status: environment.geminiBrowserCookieImportStatus,
            importSession: { environment.importGeminiBrowserCookies() },
            delete: { environment.deleteGeminiWebCookies() }
        )
        RouteHealthRows(tools: [.gemini])
    }
}

private struct AntigravitySourceControls: View {
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        UsageModePicker(selection: $settingsStore.settings.antigravityUsageMode, label: \.label, detail: \.detail)
        // Cookie controls wait for a web source to read with them.
        sourceCaption(AntigravitySourcePlanner.antigravityWebSourceAvailable
            ? L10n.Settings.antigravityCookieEnabled : L10n.Settings.antigravityLocalOnly)
        RouteHealthRows(tools: [.antigravity])
    }
}

/// Grok's own sign-in, then the cursor.com session that older plans and the
/// dashboard still need.
private struct GrokBuildSourceControls: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        // Said only once the file has been looked for.
        if let login = environment.routeHealth[.grokAuthJSON] {
            signInLabel(
                login.status == .ok ? L10n.Settings.grokAuthDetected : L10n.Onboarding.Subscriptions.Grok.missing,
                isPresent: login.status == .ok
            )
        }
        WebSessionControls(
            isSaved: environment.hasGrokWebCookies,
            isImporting: environment.isImportingGrokBrowserCookies,
            status: environment.grokBrowserCookieImportStatus,
            importSession: { environment.importGrokBrowserCookies() },
            delete: { environment.deleteGrokWebCookies() }
        )
        RouteHealthRows(tools: [.grok])
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            Text(SourceSwitchCopy.cursorSession)
                .font(.system(size: 12, weight: .medium))
            if let help = SourceSwitchCopy.cursorSessionHelp { sourceCaption(help) }
            let isDetected = environment.account(for: .cursor)?.source == .cliDetected
            signInLabel(
                isDetected ? L10n.Settings.cursorSessionDetected : L10n.Settings.cursorNoSession, isPresent: isDetected
            )
            CookieSourceControls(
                tool: .cursor,
                instanceID: ToolType.cursor.rawValue,
                manualPrompt: "Paste cursor.com Cookie header (WorkosCursorSessionToken=...)",
                emphasis: .standard
            )
        }
    }
}

private struct MuseCodeSourceControls: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var isAuthorizing = false
    @State private var wasDenied = false

    var body: some View {
        keychainAccess
        sourceCaption(L10n.Settings.Muse.networkNote)
        RouteHealthRows(tools: [.muse])
    }

    /// The Muse Code login lives in a Keychain item the `muse` CLI owns, so
    /// macOS has to be asked once before background refreshes may read it.
    @ViewBuilder
    private var keychainAccess: some View {
        let health = environment.routeHealth[.museKeychain]
        if health?.status == .ok {
            signInLabel(L10n.Settings.Muse.keychainAccessAllowed, isPresent: true)
        } else if health?.status == .missing {
            signInLabel(L10n.Settings.Muse.noLogin, isPresent: false)
        } else {
            Button(action: authorize) {
                Label(L10n.Settings.Muse.allowKeychainAccess, systemImage: "key")
            }
            .disabled(isAuthorizing || DemoMode.isEnabled)
            sourceCaption(L10n.Settings.Muse.allowKeychainAccessHelp)
            if wasDenied {
                Text(L10n.Settings.Muse.keychainAccessDenied)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// Runs the one Keychain read allowed to prompt. The system dialog blocks
    /// the calling thread until it is answered, so it never runs on the main
    /// actor.
    private func authorize() {
        isAuthorizing = true
        wasDenied = false
        Task {
            let allowed = await Task.detached(priority: .userInitiated) { () -> Bool in
                (try? MuseCredentialReader.authorizeKeychainAccess()) != nil
            }.value
            isAuthorizing = false
            wasDenied = !allowed
            environment.recheckPrimaryRouteHealth(provider: .muse)
            if allowed { environment.refresh(.muse) }
        }
    }
}

private struct MuseSourceControls: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        let isSaved = environment.account(for: .museAgent)?.source == .browserCookie
        signInLabel(isSaved ? L10n.Settings.MuseAgent.sessionSaved : L10n.Settings.MuseAgent.noSession, isPresent: isSaved)
        CookieSourceControls(
            tool: .museAgent,
            instanceID: ToolType.museAgent.rawValue,
            manualPrompt: "Paste muse.ai Cookie header (hatch_sess=…; …)",
            emphasis: .standard
        )
        sourceCaption(L10n.Settings.MetaAI.networkNote)
        RouteHealthRows(tools: [.museAgent])
    }
}

private struct DevinSourceControls: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        sourceCaption(L10n.Settings.cognitionIntro)
        // The live route: the signed-in app.devin.ai session, imported from a
        // Chromium browser's localStorage.
        CookieSourceControls(
            tool: .devin,
            instanceID: ToolType.devin.rawValue,
            manualPrompt: "Paste devin-auth1-token=…; devin-org-id=org-…",
            emphasis: .standard
        )
        // The fallback, always there once Devin has run.
        let hasCache = environment.account(for: .devin)?.allowsCLIFallback == true
        signInLabel(hasCache ? L10n.Settings.RouteHealth.cachedOnly : L10n.Settings.Devin.noCache, isPresent: hasCache)
        RouteHealthRows(tools: [.devin])
    }
}

private struct MistralVibeSourceControls: View {
    var body: some View {
        sourceCaption(L10n.Settings.mistralAIIntro)
        CookieSourceControls(
            tool: .mistralVibe,
            instanceID: ToolType.mistralVibe.rawValue,
            manualPrompt: "Paste console.mistral.ai Cookie header (ory_session_…=…; csrftoken=…)",
            emphasis: .standard
        )
        RouteHealthRows(tools: [.mistralVibe])
    }
}

/// Every route a source can be read by, and how the last check went.
private struct RouteHealthRows: View {
    let tools: [ToolType]

    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(tools.flatMap(PrimaryProviderRoute.routes(for:))) { route in
                let health = environment.routeHealth[route]
                HStack(spacing: 8) {
                    Circle()
                        .fill(color(health?.status))
                        .frame(width: 6, height: 6)
                    Text(route.label)
                        .fontWeight(.medium)
                    Spacer(minLength: 12)
                    Text(health?.detail ?? L10n.Settings.notChecked)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let checkedAt = health?.checkedAt {
                        Text(checkedAt, style: .time)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .frame(minHeight: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
    }

    private func color(_ status: PrimaryProviderRouteHealthStatus?) -> Color {
        switch status {
        case .ok: .green
        case .missing, nil: .secondary
        case .blocked, .failed: .orange
        }
    }
}

// MARK: - Grok Build desktop usage

/// Its own card, apart from the display switches: this one writes a hook into
/// the desktop app's configuration, and only after the person confirms it.
private struct GrokDesktopHookCard: View {
    @ObservedObject var controller: GrokDesktopHookController
    let density: Theme.Density

    @EnvironmentObject private var store: SettingsStore

    var body: some View {
        SettingsSectionCard(title: L10n.Settings.GrokDesktopHook.title, density: density) {
            HStack(spacing: 10) {
                status.font(.system(size: 13, weight: .medium))
                Spacer(minLength: 12)
                Toggle(L10n.Settings.GrokDesktopHook.title, isOn: Binding(
                    get: { store.settings.grokDesktopHookEnabled && !store.settings.grokDesktopHookDrainPending },
                    set: { controller.refresh(request: $0) }
                ))
                .settingsSwitch()
                .disabled(controller.busy || DemoMode.isEnabled || !store.settings.isCoreProviderVisible(.grok))
            }
            if controller.truncated {
                Label(L10n.Settings.GrokDesktopHook.Status.truncated, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .onAppear { controller.refresh() }
    }

    @ViewBuilder
    private var status: some View {
        switch controller.status {
        case .absent: Text(L10n.Settings.GrokDesktopHook.Status.absent)
        case .registered: Text(L10n.Settings.GrokDesktopHook.Status.registered)
        case .ambiguous: Text(L10n.Workbench.Library.Error.ambiguousDefinition).foregroundStyle(.orange)
        case .invalid: Text(L10n.Settings.GrokDesktopHook.Status.invalid).foregroundStyle(.orange)
        }
    }
}

// MARK: - Plan badge

/// The plan text beside each subscription, one row per plan.
private struct PlanBadgeRows: View {
    let company: ToolType

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if company == .grok {
                grokRows
            } else {
                ForEach(tools, id: \.self) { tool in
                    row(tool, title: tool.quotaSubProviderName()) { ToolBrandIconView(tool: tool, size: 16) }
                }
            }
            Text(L10n.Settings.planBadgeDetail)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var tools: [ToolType] {
        company.coreProviderMembers.filter { !RetiredQuotaProviders.contains($0) }
    }

    /// One subscription pays for the family. A label saved for the cursor.com
    /// account stays in the settings; there is no row for it.
    @ViewBuilder
    private var grokRows: some View {
        let grokBuild = ToolType.cursor.quotaSubProviderName()
        if environment.isXSubscriptionUnified {
            row(.grok, title: SharedPoolSummary.subProviderName) { BrandMarkIconView(mark: .xSubscription, size: 16) }
        } else {
            row(.grok, title: grokBuild) { ToolBrandIconView(tool: .grok, size: 16) }
            HStack(spacing: 10) {
                BrandMarkIconView(mark: .grokBot, size: 16)
                    .frame(width: 20, height: 20)
                Text(ToolType.cursor.quotaSubProviderName(bucketID: grokBotBucketID))
                    .font(.system(size: 13, weight: .medium))
                Spacer(minLength: 8)
                Text(L10n.Settings.planFollows(provider: grokBuild))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func row(_ tool: ToolType, title: String, @ViewBuilder mark: () -> some View) -> some View {
        let detected = settingsStore.settings.detectedPlanLabel(
            for: tool,
            quotaPlan: environment.quota(for: tool)?.plan,
            accountPlan: environment.account(for: tool)?.plan
        )
        return HStack(spacing: 10) {
            mark().frame(width: 20, height: 20)
            Text(title)
                .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 8)
            DebouncedSettingsTextField(
                // The field shows what an empty one means.
                prompt: detected ?? L10n.Common.auto,
                value: Binding(
                    get: { settingsStore.settings.providerPlanLabels[tool] ?? "" },
                    set: { settingsStore.settings.setProviderPlanLabel($0, for: tool) }
                )
            )
            .frame(width: 160)
        }
    }
}
