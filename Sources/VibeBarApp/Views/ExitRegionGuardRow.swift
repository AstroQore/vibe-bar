import SwiftUI
import VibeBarCore

/// One company's allowed exit regions, for the foot of its Settings page:
/// the country codes, a check button, and what each host last answered.
///
/// Self-contained: a page adds it with `ExitRegionGuardRow(company:)`.
struct ExitRegionGuardRow: View {
    let company: CompanyID

    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var draft = ""
    @State private var invalid: [String] = []
    @State private var results: [ExitRegionHostResult] = []
    @State private var isChecking = false
    @FocusState private var isEditing: Bool

    private var saved: [String] { settingsStore.settings.exitRegionGuard.regions(for: company) }

    private var hosts: [ExitRegionHost] {
        ExitRegionHosts.hosts(company: company, consoles: settingsStore.settings.enabledConsoleCredits)
    }

    var body: some View {
        let name = ProviderCatalog.company(company)?.name ?? company.rawValue
        let canVerify = hosts.contains(where: \.isTraceable)
        VStack(alignment: .leading, spacing: 6) {
            Divider().padding(.vertical, 2)
            HStack {
                Text(ExitRegionCopy.title)
                TextField(ExitRegionCopy.title, text: $draft, prompt: Text(verbatim: ExitRegionCopy.list(["JP", "TW"])))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(maxWidth: 160)
                    .focused($isEditing)
                    .onSubmit(commit)
                Button(ExitRegionCopy.checkNow(company: name), action: check)
                    .disabled(isChecking || !canVerify)
                if isChecking { ProgressView().controlSize(.small) }
            }
            if !invalid.isEmpty {
                caption(ExitRegionCopy.invalidCodes(invalid)).foregroundStyle(.orange)
            }
            if let help = canVerify ? ExitRegionCopy.help : ExitRegionCopy.unverifiable(company: name) {
                caption(help).foregroundStyle(.secondary)
            }
            ForEach(results) { result in
                HStack(spacing: 6) {
                    Text(verbatim: result.host).foregroundStyle(.secondary)
                    Text(ExitRegionCopy.answer(result.answer)).foregroundStyle(color(result.answer))
                }
                .font(.caption)
            }
        }
        .disabled(DemoMode.isEnabled)
        .onAppear { draft = ExitRegionCopy.list(saved) }
        .onChange(of: isEditing) { _, editing in if !editing { commit() } }
        // Leaving the page with the field still focused keeps what was typed.
        .onDisappear(perform: commit)
        .onChange(of: saved) { _, codes in if !isEditing { draft = ExitRegionCopy.list(codes) } }
        .task(id: hosts) { results = await ExitRegionGuard.shared.lastResults(hosts) }
    }

    /// Writes only a list that is entirely country codes. A typo must not
    /// switch the check off, or quietly allow less than was typed.
    private func commit() {
        guard draft != ExitRegionCopy.list(saved) else {
            invalid = []
            return
        }
        let typed = ExitRegionSettings.parse(draft)
        invalid = typed.invalid
        guard typed.invalid.isEmpty else { return }
        draft = ExitRegionCopy.list(typed.codes)
        if typed.codes != saved {
            settingsStore.settings.exitRegionGuard.setRegions(typed.codes, for: company)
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

    private func color(_ answer: ExitRegionHostResult.Answer) -> Color {
        switch answer {
        case let .country(code): saved.isEmpty ? .primary : saved.contains(code) ? .green : .red
        case .noAnswer: saved.isEmpty ? .secondary : .red
        case .cannotVerify, .notChecked: .secondary
        }
    }
}
