import SwiftUI
import VibeBarCore

/// Settings pane for the optional model-calling layer (`ModelGateway`).
///
/// Everything a request needs is configured here and nowhere else: the
/// master switch, the endpoints and decision providers, which one answers
/// each use, which kinds of data may leave the Mac, and the daily budget.
/// Keys go straight from a secure field into the vault
/// (`ModelEndpointCredentialStore`); `settings.json` only learns whether one
/// is stored.
///
/// Fluency: text fields write through `DebouncedSettingsTextField`, Keychain
/// work and connection tests run in detached / gateway tasks started from
/// button actions, and the usage line is read once on appear and after each
/// test — nothing here does I/O from `body`.
struct ModelEndpointsSettingsSection: View {
    let density: Theme.Density
    let gateway: ModelGateway
    @EnvironmentObject private var settingsStore: SettingsStore

    @State private var tests: [String: TestState] = [:]
    /// The running test per endpoint id, kept so it can be cancelled.
    @State private var testTasks: [String: Task<Void, Never>] = [:]
    /// `connectionTestSignature` of what each running test is testing.
    @State private var testSignatures: [String: String] = [:]
    @State private var usage: ModelUsageState?

    enum TestState: Equatable {
        case running
        case finished(ModelConnectionTestResult)
    }

    private var model: ModelEndpointSettings { settingsStore.settings.modelEndpoints }

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            overviewSection
            generativeSection
            decisionSection
            routingSection
            dataSection
            budgetSection
        }
        .task { usage = await gateway.usageSnapshot() }
        // Leaving the page cancels every test: a request (up to the fixed
        // test timeout, plus time queued for a slot) must not outlive it.
        .onDisappear(perform: cancelAllTests)
        // A test of an endpoint that was removed or re-pointed is testing
        // something the user no longer has.
        .onChange(of: model) { _, settings in cancelStaleTests(settings) }
    }

    // MARK: - Overview

    private var overviewSection: some View {
        section(L10n.Settings.Section.models) {
            Text(L10n.Settings.Models.intro)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(L10n.Settings.Models.enable, isOn: $settingsStore.settings.modelEndpoints.enabled)
                .toggleStyle(.switch)
                .controlSize(.small)
            if settingsStore.settings.costData.privacyModeEnabled {
                note(L10n.Settings.Models.privacyModeBlocks, systemImage: "hand.raised.fill", color: .orange)
            }
            if DemoMode.isEnabled {
                note(L10n.Settings.Models.demoModeNote, systemImage: "theatermasks", color: .secondary)
            }
            Text(L10n.Settings.Models.disclosure)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Generative endpoints

    private var generativeSection: some View {
        section(L10n.Settings.Models.Generative.title) {
            Text(L10n.Settings.Models.Generative.intro)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if model.generativeEndpoints.isEmpty {
                Text(L10n.Settings.Models.Generative.empty)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            ForEach(model.generativeEndpoints) { endpoint in
                generativeRow(endpoint)
                Divider()
            }
            Menu {
                ForEach(ModelWireProtocol.allCases) { wire in
                    Button(ModelEndpointLabels.protocolName(wire)) { addEndpoint(wire) }
                }
            } label: {
                Label(L10n.Settings.Models.Generative.add, systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Text(L10n.Settings.Models.Test.note)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func generativeRow(_ endpoint: GenerativeEndpointConfig) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ModelEndpointLabels.protocolName(endpoint.wireProtocol))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(role: .destructive) { removeEndpoint(endpoint.id) } label: {
                    Label(L10n.Common.remove, systemImage: "trash")
                }
                .buttonStyle(.vibeBar)
            }
            labeledField(L10n.Common.name, value: generativeBinding(endpoint.id, \.name))
            labeledField(L10n.Settings.Models.Field.baseURL, value: generativeBinding(endpoint.id, \.baseURL))
            if (try? ModelEndpointURLPolicy.validatedBaseURL(endpoint.baseURL)) == nil {
                note(L10n.Settings.Models.Field.urlRejected, systemImage: "exclamationmark.triangle", color: .orange)
            }
            labeledField(L10n.Settings.Models.Field.modelID, value: generativeBinding(endpoint.id, \.modelID))
            ModelAPIKeyField(owner: .generative(id: endpoint.id), mirroredPresence: endpoint.apiKeyPresent) { present in
                updateGenerative(endpoint.id) { $0.apiKeyPresent = present }
            }
            testRow(id: endpoint.id, signature: model.connectionTestSignature(generativeID: endpoint.id)) {
                await gateway.testGenerativeEndpoint(id: endpoint.id)
            }
        }
    }

    // MARK: - Decision providers

    private var decisionSection: some View {
        section(L10n.Settings.Models.Decision.title) {
            Text(L10n.Settings.Models.Decision.intro)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.decisionProviders.isEmpty {
                Text(L10n.Settings.Models.Decision.empty)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            ForEach(model.decisionProviders) { provider in
                decisionRow(provider)
                Divider()
            }
            Menu {
                ForEach(DecisionProviderKind.allCases) { kind in
                    Button(ModelEndpointLabels.kindName(kind)) { addProvider(kind) }
                }
            } label: {
                Label(L10n.Settings.Models.Decision.add, systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func decisionRow(_ provider: DecisionProviderConfig) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ModelEndpointLabels.kindName(provider.kind))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(role: .destructive) { removeProvider(provider.id) } label: {
                    Label(L10n.Common.remove, systemImage: "trash")
                }
                .buttonStyle(.vibeBar)
            }
            labeledField(L10n.Common.name, value: decisionBinding(provider.id, \.name))
            if provider.kind == .generativeFallback {
                Picker(L10n.Settings.Models.Decision.fallbackEndpoint, selection: fallbackEndpointBinding(provider.id)) {
                    Text(L10n.Settings.Models.Routing.off).tag(String?.none)
                    ForEach(model.generativeEndpoints) { endpoint in
                        Text(endpoint.name).tag(Optional(endpoint.id))
                    }
                }
                .controlSize(.small)
            } else {
                labeledField(L10n.Settings.Models.Field.baseURL, value: decisionBinding(provider.id, \.baseURL))
                if (try? ModelEndpointURLPolicy.validatedBaseURL(provider.baseURL)) == nil {
                    note(L10n.Settings.Models.Field.urlRejected, systemImage: "exclamationmark.triangle", color: .orange)
                }
                labeledField(L10n.Settings.Models.Field.modelID, value: decisionBinding(provider.id, \.modelID))
                ModelAPIKeyField(owner: .decision(id: provider.id), mirroredPresence: provider.apiKeyPresent) { present in
                    updateDecision(provider.id) { $0.apiKeyPresent = present }
                }
            }
            Text(provider.kind.isCalibrated ? L10n.Settings.Models.Decision.calibrated : L10n.Settings.Models.Decision.notCalibrated)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            testRow(id: provider.id, signature: model.connectionTestSignature(decisionID: provider.id)) {
                await gateway.testDecisionProvider(id: provider.id)
            }
        }
    }

    // MARK: - Routing

    private var routingSection: some View {
        section(L10n.Settings.Models.Routing.title) {
            Picker(L10n.Settings.Models.Routing.decision, selection: $settingsStore.settings.modelEndpoints.routing.decisionProviderID) {
                Text(L10n.Settings.Models.Routing.off).tag(String?.none)
                ForEach(model.decisionProviders) { provider in
                    Text(provider.name).tag(Optional(provider.id))
                }
            }
            Picker(L10n.Settings.Models.Routing.generation, selection: $settingsStore.settings.modelEndpoints.routing.generationEndpointID) {
                Text(L10n.Settings.Models.Routing.off).tag(String?.none)
                ForEach(model.generativeEndpoints) { endpoint in
                    Text(endpoint.name).tag(Optional(endpoint.id))
                }
            }
            Text(L10n.Settings.Models.Routing.note)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Data classes

    private var dataSection: some View {
        section(L10n.Settings.Models.Data.title) {
            Text(L10n.Settings.Models.Data.intro)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(ModelDataClass.allCases) { dataClass in
                VStack(alignment: .leading, spacing: 1) {
                    Toggle(ModelEndpointLabels.dataClassName(dataClass), isOn: permissionBinding(dataClass))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    Text(ModelEndpointLabels.dataClassDetail(dataClass))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - Budget

    private var budgetSection: some View {
        section(L10n.Settings.Models.Budget.title) {
            budgetStepper(
                L10n.Settings.Models.Budget.requests,
                value: $settingsStore.settings.modelEndpoints.budget.dailyRequestLimit,
                range: ModelBudgetSettings.requestLimitRange,
                step: 50
            )
            budgetStepper(
                L10n.Settings.Models.Budget.tokens,
                value: $settingsStore.settings.modelEndpoints.budget.dailyTokenLimit,
                range: ModelBudgetSettings.tokenLimitRange,
                step: 50_000
            )
            budgetStepper(
                L10n.Settings.Models.Budget.concurrency,
                value: $settingsStore.settings.modelEndpoints.budget.maxConcurrentRequests,
                range: ModelBudgetSettings.concurrencyRange,
                step: 1
            )
            budgetStepper(
                L10n.Settings.Models.Budget.timeout,
                value: $settingsStore.settings.modelEndpoints.budget.requestTimeoutSeconds,
                range: ModelBudgetSettings.timeoutRange,
                step: 5
            )
            if let usage {
                Text(L10n.Settings.Models.Budget.today(
                    requests: AppLocale.number(usage.requests),
                    tokens: AppLocale.number(usage.tokens)
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                let budget = model.budget.clamped
                if usage.requests >= budget.dailyRequestLimit || usage.tokens >= budget.dailyTokenLimit {
                    note(L10n.Settings.Models.Budget.exhausted, systemImage: "gauge.with.dots.needle.100percent", color: .orange)
                }
                if let lastError = usage.lastError {
                    Text(L10n.Settings.Models.Budget.lastError(
                        reason: ModelEndpointLabels.errorCategory(lastError.category, status: lastError.status),
                        time: AppLocale.string(lastError.at, dateStyle: .medium, timeStyle: .short)
                    ))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func budgetStepper(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int) -> some View {
        Stepper(value: value, in: range, step: step) {
            HStack {
                Text(title)
                Spacer()
                Text(AppLocale.number(value.wrappedValue))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
    }

    // MARK: - Test row

    private func testRow(
        id: String,
        signature: String?,
        run: @escaping @Sendable () async -> ModelConnectionTestResult
    ) -> some View {
        HStack(spacing: 8) {
            if tests[id] == .running {
                Button { cancelTest(id) } label: {
                    Label(L10n.Common.cancel, systemImage: "xmark.circle")
                }
                .buttonStyle(.vibeBar)
            } else {
                Button { startTest(id, signature: signature, run: run) } label: {
                    Label(L10n.Settings.Models.Test.button, systemImage: "bolt.horizontal.circle")
                }
                .buttonStyle(.vibeBar)
            }
            testStatus(tests[id])
        }
    }

    private func startTest(_ id: String, signature: String?, run: @escaping @Sendable () async -> ModelConnectionTestResult) {
        guard tests[id] != .running, let signature else { return }
        testTasks[id]?.cancel()
        tests[id] = .running
        testSignatures[id] = signature
        testTasks[id] = Task {
            let result = await run()
            // A cancelled test reports nothing: whoever cancelled it has
            // already reset the row.
            guard !Task.isCancelled else { return }
            tests[id] = .finished(result)
            testTasks[id] = nil
            testSignatures[id] = nil
            usage = await gateway.usageSnapshot()
        }
    }

    private func cancelTest(_ id: String) {
        testTasks[id]?.cancel()
        testTasks[id] = nil
        testSignatures[id] = nil
        tests[id] = nil
    }

    private func cancelAllTests() {
        for id in Array(testTasks.keys) { cancelTest(id) }
    }

    private func cancelStaleTests(_ settings: ModelEndpointSettings) {
        for (id, signature) in testSignatures {
            let current = settings.connectionTestSignature(generativeID: id)
                ?? settings.connectionTestSignature(decisionID: id)
            if current != signature { cancelTest(id) }
        }
    }

    @ViewBuilder
    private func testStatus(_ state: TestState?) -> some View {
        switch state {
        case nil:
            EmptyView()
        case .running:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(L10n.Settings.Models.Test.running).font(.caption2).foregroundStyle(.secondary)
            }
        case let .finished(result):
            let ms = AppLocale.number(Int((result.elapsed * 1000).rounded()))
            switch result.outcome {
            case .succeeded:
                Label(
                    result.simulated ? L10n.Settings.Models.Test.simulated : L10n.Settings.Models.Test.succeeded(milliseconds: ms),
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption2)
                .foregroundStyle(.green)
            case let .unavailable(reason):
                Label(ModelEndpointLabels.reason(reason), systemImage: "minus.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case let .failed(error):
                Label(
                    L10n.Settings.Models.Test.failed(reason: ModelEndpointLabels.error(error), milliseconds: ms),
                    systemImage: "xmark.octagon.fill"
                )
                .font(.caption2)
                .foregroundStyle(.orange)
            }
        }
    }

    // MARK: - Small views

    private func labeledField(_ title: String, value: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            DebouncedSettingsTextField(prompt: title, value: value)
        }
    }

    private func note(_ text: String, systemImage: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: systemImage)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption2)
        .foregroundStyle(color)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: @escaping () -> Content) -> some View {
        SettingsSectionCard(title: title, density: density, content: content)
    }

    // MARK: - Bindings and mutations

    private func generativeBinding(_ id: String, _ keyPath: WritableKeyPath<GenerativeEndpointConfig, String>) -> Binding<String> {
        Binding(
            get: { settingsStore.settings.modelEndpoints.generativeEndpoint(id: id)?[keyPath: keyPath] ?? "" },
            set: { newValue in updateGenerative(id) { $0[keyPath: keyPath] = newValue.trimmingCharacters(in: .whitespacesAndNewlines) } }
        )
    }

    private func decisionBinding(_ id: String, _ keyPath: WritableKeyPath<DecisionProviderConfig, String>) -> Binding<String> {
        Binding(
            get: { settingsStore.settings.modelEndpoints.decisionProvider(id: id)?[keyPath: keyPath] ?? "" },
            set: { newValue in updateDecision(id) { $0[keyPath: keyPath] = newValue.trimmingCharacters(in: .whitespacesAndNewlines) } }
        )
    }

    private func fallbackEndpointBinding(_ id: String) -> Binding<String?> {
        Binding(
            get: { settingsStore.settings.modelEndpoints.decisionProvider(id: id)?.fallbackEndpointID },
            set: { newValue in updateDecision(id) { $0.fallbackEndpointID = newValue } }
        )
    }

    private func permissionBinding(_ dataClass: ModelDataClass) -> Binding<Bool> {
        Binding(
            get: { settingsStore.settings.modelEndpoints.permittedDataClasses.contains(dataClass) },
            set: { allowed in
                if allowed {
                    settingsStore.settings.modelEndpoints.permittedDataClasses.insert(dataClass)
                } else {
                    settingsStore.settings.modelEndpoints.permittedDataClasses.remove(dataClass)
                }
            }
        )
    }

    private func updateGenerative(_ id: String, _ change: (inout GenerativeEndpointConfig) -> Void) {
        guard let index = settingsStore.settings.modelEndpoints.generativeEndpoints.firstIndex(where: { $0.id == id }) else { return }
        var endpoint = settingsStore.settings.modelEndpoints.generativeEndpoints[index]
        change(&endpoint)
        guard endpoint != settingsStore.settings.modelEndpoints.generativeEndpoints[index] else { return }
        settingsStore.settings.modelEndpoints.generativeEndpoints[index] = endpoint
    }

    private func updateDecision(_ id: String, _ change: (inout DecisionProviderConfig) -> Void) {
        guard let index = settingsStore.settings.modelEndpoints.decisionProviders.firstIndex(where: { $0.id == id }) else { return }
        var provider = settingsStore.settings.modelEndpoints.decisionProviders[index]
        change(&provider)
        guard provider != settingsStore.settings.modelEndpoints.decisionProviders[index] else { return }
        settingsStore.settings.modelEndpoints.decisionProviders[index] = provider
    }

    private func addEndpoint(_ wire: ModelWireProtocol) {
        let endpoint = GenerativeEndpointConfig(
            name: L10n.Settings.Models.Generative.defaultName(protocolName: wire == .openAIChat ? "OpenAI" : wire == .anthropicMessages ? "Anthropic" : "Gemini"),
            wireProtocol: wire,
            modelID: ""
        )
        settingsStore.settings.modelEndpoints.generativeEndpoints.append(endpoint)
    }

    private func addProvider(_ kind: DecisionProviderKind) {
        let provider = DecisionProviderConfig(
            name: ModelEndpointLabels.kindName(kind),
            kind: kind,
            fallbackEndpointID: kind == .generativeFallback ? model.generativeEndpoints.first?.id : nil
        )
        settingsStore.settings.modelEndpoints.decisionProviders.append(provider)
    }

    /// Removes the endpoint, every reference to it, and its key. The key goes
    /// in a detached task: the vault write can block on a locked Keychain.
    private func removeEndpoint(_ id: String) {
        var settings = settingsStore.settings.modelEndpoints
        settings.generativeEndpoints.removeAll { $0.id == id }
        if settings.routing.generationEndpointID == id { settings.routing.generationEndpointID = nil }
        for index in settings.decisionProviders.indices where settings.decisionProviders[index].fallbackEndpointID == id {
            settings.decisionProviders[index].fallbackEndpointID = nil
        }
        settingsStore.settings.modelEndpoints = settings
        cancelTest(id)
        Task.detached(priority: .utility) {
            try? ModelEndpointCredentialStore().delete(.generative(id: id))
        }
    }

    private func removeProvider(_ id: String) {
        var settings = settingsStore.settings.modelEndpoints
        settings.decisionProviders.removeAll { $0.id == id }
        if settings.routing.decisionProviderID == id { settings.routing.decisionProviderID = nil }
        settingsStore.settings.modelEndpoints = settings
        cancelTest(id)
        Task.detached(priority: .utility) {
            try? ModelEndpointCredentialStore().delete(.decision(id: id))
        }
    }
}

/// Secure field for one endpoint's API key, shaped like `EInkApiKeyField`.
/// The draft never leaves this view, the value is never logged, and
/// `settings.json` only learns the boolean `onChange` reports.
struct ModelAPIKeyField: View {
    let owner: ModelCredentialOwner
    let mirroredPresence: Bool
    let onChange: (Bool) -> Void

    @State private var draft = ""
    @State private var hasStored = false
    @State private var saveError: String?
    @State private var isWorking = false
    @State private var mutation = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(L10n.Settings.Models.Field.apiKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .leading)
                SecureField(L10n.Settings.Models.Field.apiKey, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button(L10n.Common.save, action: save)
                    .buttonStyle(.vibeBar)
                    .disabled(isWorking || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if hasStored {
                    Button(role: .destructive, action: clear) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.vibeBar)
                    .help(L10n.Settings.Models.Key.remove)
                    .disabled(isWorking)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: hasStored ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(hasStored ? Color.green : Color.secondary)
                Text(hasStored ? L10n.Settings.Misc.apiKeySaved : L10n.Settings.Models.Key.missing)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption2)
            if let saveError {
                Text(saveError)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .task(id: owner) {
            let started = mutation
            let owner = owner
            let probe = await Task.detached(priority: .userInitiated) {
                ModelEndpointCredentialStore().probe(owner)
            }.value
            guard started == mutation, !isWorking else { return }
            switch probe {
            case .key:
                hasStored = true
            case .missing:
                hasStored = false
            case .unavailable:
                // "Could not read" is not "no key": leave the mirror alone.
                saveError = L10n.Error.keychainSave
                return
            }
            if hasStored != mirroredPresence { onChange(hasStored) }
        }
    }

    private func save() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isWorking else { return }
        mutation += 1
        isWorking = true
        let owner = owner
        Task {
            let wrote = await Task.detached(priority: .userInitiated) {
                (try? ModelEndpointCredentialStore().write(trimmed, for: owner)) != nil
            }.value
            isWorking = false
            guard wrote else {
                saveError = L10n.Error.keychainSave
                return
            }
            draft = ""
            hasStored = true
            saveError = nil
            onChange(true)
        }
    }

    private func clear() {
        guard !isWorking else { return }
        mutation += 1
        isWorking = true
        let owner = owner
        Task {
            let removed = await Task.detached(priority: .userInitiated) {
                (try? ModelEndpointCredentialStore().delete(owner)) != nil
            }.value
            isWorking = false
            guard removed else {
                saveError = L10n.Error.keychainSave
                return
            }
            draft = ""
            hasStored = false
            saveError = nil
            onChange(false)
        }
    }
}
