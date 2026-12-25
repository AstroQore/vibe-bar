import SwiftUI
import VibeBarCore

/// One provider's allowed exit regions, for the foot of its Settings page:
/// the country codes, a check button, and what each host last answered.
///
/// Self-contained: a page adds it with `ExitRegionGuardRow(company:)`, or
/// `ExitRegionGuardRow(tool:)` where the provider has no company page.
struct ExitRegionGuardRow: View {
    private let scope: ExitRegionScope
    private let name: String

    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var draft = ""
    @State private var invalid: [String] = []
    @State private var results: [ExitRegionHostResult] = []
    @State private var isChecking = false
    @FocusState private var isEditing: Bool

    init(company: CompanyID) {
        scope = .company(company)
        name = ProviderCatalog.company(company)?.name ?? company.rawValue
    }

    init(tool: ToolType) {
        scope = .tool(tool)
        name = tool.vendorName
    }

    private var saved: [String] { settingsStore.settings.exitRegionGuard.regions(for: scope) }

    private var hosts: [ExitRegionHost] {
        ExitRegionHosts.hosts(in: scope, consoles: settingsStore.settings.enabledConsoleCredits)
    }

    var body: some View {
        let canVerify = hosts.contains(where: \.isTraceable)
        VStack(alignment: .leading, spacing: 6) {
            Divider().padding(.vertical, 2)
            HStack {
                Text(L10n.Settings.ExitRegion.title)
                TextField(L10n.Settings.ExitRegion.title, text: $draft, prompt: Text(verbatim: list(["JP", "TW"])))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(maxWidth: 160)
                    .focused($isEditing)
                    .onSubmit(commit)
                Button(L10n.Settings.ExitRegion.checkNow, action: check)
                    .disabled(isChecking || !canVerify)
                if isChecking { ProgressView().controlSize(.small) }
            }
            if !invalid.isEmpty {
                caption(L10n.Settings.ExitRegion.invalidCodes(codes: list(invalid))).foregroundStyle(.orange)
            }
            caption(canVerify ? L10n.Settings.ExitRegion.help : L10n.Settings.ExitRegion.unverifiable(company: name))
                .foregroundStyle(.secondary)
            ForEach(results) { result in
                HStack(spacing: 6) {
                    Text(verbatim: result.host).foregroundStyle(.secondary)
                    Text(label(result.answer)).foregroundStyle(color(result.answer))
                }
                .font(.caption)
            }
        }
        .disabled(DemoMode.isEnabled)
        .onAppear { draft = list(saved) }
        .onChange(of: isEditing) { _, editing in if !editing { commit() } }
        // Leaving the page with the field still focused keeps what was typed.
        .onDisappear(perform: commit)
        .onChange(of: saved) { _, codes in if !isEditing { draft = list(codes) } }
        .task(id: hosts) { results = await ExitRegionGuard.shared.lastResults(hosts) }
    }

    /// Writes only a list that is entirely country codes. A typo must not
    /// switch the check off, or quietly allow less than was typed.
    private func commit() {
        guard draft != list(saved) else {
            invalid = []
            return
        }
        let typed = ExitRegionSettings.parse(draft)
        invalid = typed.invalid
        guard typed.invalid.isEmpty else { return }
        draft = list(typed.codes)
        if typed.codes != saved {
            settingsStore.settings.exitRegionGuard.setRegions(typed.codes, for: scope)
        }
    }

    private func check() {
        commit()
        let hosts = hosts
        isChecking = true
        Task {
            results = await ExitRegionGuard.shared.check(hosts)
            isChecking = false
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
    }

    private func list(_ codes: [String]) -> String { codes.joined(separator: ", ") }

    private func label(_ answer: ExitRegionHostResult.Answer) -> String {
        switch answer {
        case let .country(code): code
        case .noAnswer: L10n.Settings.ExitRegion.noAnswer
        case .cannotVerify: L10n.Settings.ExitRegion.cannotVerify
        case .notChecked: L10n.Settings.notChecked
        }
    }

    private func color(_ answer: ExitRegionHostResult.Answer) -> Color {
        switch answer {
        case let .country(code): saved.isEmpty ? .primary : saved.contains(code) ? .green : .red
        case .noAnswer: saved.isEmpty ? .secondary : .red
        case .cannotVerify, .notChecked: .secondary
        }
    }
}
