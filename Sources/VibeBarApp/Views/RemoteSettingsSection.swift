import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VibeBarCore

/// Settings pane for the remote-probe Core. Surfaces everything that was
/// previously reachable only through the hidden `--remote-identity-descriptor`
/// and `--install-remote-provisioning` launch flags: connection status,
/// identity export, provisioning import, and disconnect. Secrets never
/// transit this view — the descriptor is public-key material and the
/// provisioning file is consumed by `RemoteCoreConfigStore.install(from:)`,
/// which routes the bearer token straight into the credential Vault.
struct RemoteSettingsSection: View {
    let density: Theme.Density
    @ObservedObject var service: RemoteProbeService
    /// Replaces this Mac's own switches while the shared totals are on;
    /// while they are off, stands beside them with what is still shared.
    var shared: SharedMachinesInput?
    @EnvironmentObject private var settingsStore: SettingsStore

    @State private var exportStatus: String?
    @State private var importStatus: String?
    @State private var importError: String?
    @State private var confirmingDisconnect = false
    @State private var joinCode = ""
    /// The hosted control center. Editable so a self-hosted deployment can be
    /// paired without a provisioning file; the client still requires HTTPS.
    @State private var controlURL = "https://vibebar.aqor.io"
    @State private var showControlURLField = false
    @State private var isJoining = false
    @State private var joinError: String?
    /// A workspace that accepted this Mac but whose credential is not saved
    /// yet. Mirrors the record in the credential Vault so the pane can offer a
    /// resume; never rendered, never logged.
    @State private var pendingEnrollment: RemoteEnrollmentResult?
    /// True when the pending record came from the Vault on appearance rather
    /// than from a failure in this session — the affordance is then "resume",
    /// not "retry", and deserves an explanation.
    @State private var pendingWasRestored = false
    @State private var confirmingDiscardPending = false

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            statusSection
            provisioningSection
            if let shared = sharedMachines {
                SharedMachinesSection(density: density, input: shared, details: machineDetails)
            }
            if sharedMachines?.onlyStops != false, service.isConfigured || !service.machines.isEmpty {
                aggregationSection
            }
            if service.hasConfiguration {
                disconnectSection
            }
        }
        // Only here, and only as an offer: a join is never completed behind
        // the user's back.
        .onAppear { restorePendingEnrollment() }
    }

    /// With this Mac's own machines, which a Mac that only follows is not
    /// told about. `nil` while there is none.
    private var sharedMachines: SharedMachinesInput? {
        guard var shared else { return nil }
        shared.machines = shared.surface.machines(adding: service.machines)
        return shared.machines.isEmpty ? nil : shared
    }

    /// Platform and probe version by the shared totals' machine.
    private func machineDetails(_ machine: SharedUsageState.Machine) -> String? {
        service.machines.first { $0.workspaceID == machine.workspace && $0.producerID == machine.producer }
            .map { L10n.Settings.Remote.machineDetail(platform: $0.platform, version: $0.probeVersion) }
    }

    private var aggregationSection: some View {
        section(L10n.Settings.Remote.costAggregation) {
            Text(service.configurationState.isBlocked
                 ? L10n.Popover.Machines.Freshness.stale
                 : L10n.Settings.Remote.costAggregationIntro)
                .font(.caption)
                .foregroundStyle(.secondary)
            if service.machines.isEmpty {
                Text(L10n.Settings.Remote.machinesAppearAfterImport)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(service.machines) { machine in
                    Toggle(isOn: includedInTotals(machine)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(machine.alias)
                                .font(.caption.weight(.medium))
                            Text(L10n.Settings.Remote.machineDetail(platform: machine.platform, version: machine.probeVersion))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(service.configurationState.isBlocked)
                }
            }
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        // The badge is on the first section rather than every one: it marks
        // the feature, not each control inside it.
        SettingsSectionCard(
            title: L10n.Settings.Remote.core,
            badge: L10n.Settings.Remote.experimentalBadge,
            density: density
        ) {
            Text(L10n.Settings.Remote.experimentalNote)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let title = RemoteSyncStatusCopy.configurationTitle(for: service.configurationState) {
                Label(title, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if service.workspaceID != nil {
                infoRow(L10n.Settings.Remote.workspace, service.workspaceID?.uuidString.lowercased() ?? "—")
                infoRow(L10n.Settings.Remote.relay, service.relayURL?.absoluteString ?? "—")
                infoRow(L10n.Settings.Remote.registeredProbes, AppLocale.number(service.registeredProbeCount))
                infoRow(L10n.Settings.Remote.machinesSynced, AppLocale.number(service.machines.count))
                infoRow(L10n.Settings.Remote.lastSync, lastSyncText)
            }
            if service.isConfigured {
                if let code = service.lastErrorCode {
                    Text(L10n.Settings.Remote.statusWithCode(title: RemoteSyncStatusCopy.title(for: code), code: code))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Button {
                    Task { await service.refresh() }
                } label: {
                    Label(L10n.Settings.Remote.syncNow, systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(service.isRefreshing)
            } else if !service.hasConfiguration {
                Text(L10n.Settings.Remote.notConnected)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var lastSyncText: String {
        guard let date = service.lastUpdated else { return L10n.Common.Updated.never }
        return AppLocale.string(date, dateStyle: .medium, timeStyle: .short)
    }

    // MARK: - Provisioning

    private var provisioningSection: some View {
        section(L10n.Settings.Remote.provisioning) {
            if !service.isConfigured {
                joinWithCode
                Divider()
                Text(L10n.Settings.Remote.orPairManually)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text(L10n.Settings.Remote.manualPairingIntro)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    exportDescriptor()
                } label: {
                    Label(L10n.Settings.Remote.exportIdentity, systemImage: "square.and.arrow.up")
                }
                Button {
                    importProvisioning()
                } label: {
                    Label(L10n.Settings.Remote.importProvisioning, systemImage: "square.and.arrow.down")
                }
            }

            if let exportStatus {
                Text(exportStatus)
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
            if let importStatus {
                Text(importStatus)
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
            if let importError {
                Text(importError)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - Join with code

    /// The one-step path: paste the one-time code the web control center
    /// shows, and this Mac mints a fresh Core keypair, registers its public
    /// halves, and installs the same configuration a provisioning file would
    /// have carried. The code is single-use and short-lived, so it is never
    /// persisted or logged.
    private var joinWithCode: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(service.configurationState.isBlocked ? RemoteSyncStatusCopy.rejoinAction : L10n.Settings.Remote.joinWithCode)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(L10n.Settings.Remote.joinIntro(device: deviceName))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("VB-XXXXX-XXXXX", text: $joinCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .frame(width: 190)
                    .disabled(isJoining)
                    .onSubmit { join() }
                Button(L10n.Settings.Remote.join) { join() }
                    .disabled(isJoining || trimmedJoinCode.isEmpty)
                if isJoining {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
            }

            Toggle(L10n.Settings.Remote.differentControlCenter, isOn: $showControlURLField)
                .toggleStyle(.checkbox)
                .font(.caption)
                .disabled(isJoining)
            if showControlURLField {
                TextField("https://vibebar.aqor.io", text: $controlURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .frame(maxWidth: 320)
                    .disabled(isJoining)
            }

            if let joinError {
                Text(joinError)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if pendingEnrollment != nil {
                if pendingWasRestored {
                    Text(L10n.Settings.Remote.pendingIntro)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button {
                        retrySavingEnrollment()
                    } label: {
                        Label(
                            pendingWasRestored ? L10n.Settings.Remote.resumeSaving : L10n.Settings.Remote.retrySaving,
                            systemImage: "arrow.clockwise"
                        )
                    }
                    Button(L10n.Settings.Remote.discard) { confirmingDiscardPending = true }
                }
                .confirmationDialog(
                    L10n.Settings.Remote.discardPendingTitle,
                    isPresented: $confirmingDiscardPending,
                    titleVisibility: .visible
                ) {
                    Button(L10n.Settings.Remote.discard, role: .destructive) { discardPendingEnrollment() }
                    Button(L10n.Common.cancel, role: .cancel) {}
                } message: {
                    Text(L10n.Settings.Remote.discardPendingDetail)
                }
            }
        }
    }

    private var trimmedJoinCode: String {
        joinCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var deviceName: String {
        RemoteEnrollmentClient.defaultDeviceName()
    }

    @MainActor
    private func join() {
        guard !isJoining, !trimmedJoinCode.isEmpty else { return }
        let code = trimmedJoinCode
        let control = controlURL
        joinError = nil
        importStatus = nil
        importError = nil
        pendingEnrollment = nil
        isJoining = true
        Task {
            defer { isJoining = false }
            do {
                let client = try RemoteEnrollmentClient(
                    controlURL: RemoteEnrollmentClient.controlURL(from: control)
                )
                let enrollment = try await client.enrollCore(code: code)
                joinCode = ""
                // The code is spent the moment the control center answers, so
                // put the result somewhere durable *before* touching the
                // config — quitting between here and a successful save must
                // not destroy the only copy. Starting another join supersedes
                // this record; if the Vault write itself fails we simply fall
                // through to the in-memory path, which is no worse than before.
                try? RemoteCoreConfigStore.retainPendingEnrollment(enrollment)
                saveEnrollment(enrollment)
            } catch let error as RemoteEnrollmentError {
                joinError = error.message
            } catch {
                joinError = "Join failed: \(shortCode(error))."
            }
        }
    }

    /// The only place the enrollment reaches disk and the Keychain. Splitting
    /// it out of the network exchange is what makes "Retry saving" possible:
    /// the code has already been consumed by the time this runs, so a local
    /// failure must never send the user back for a second code.
    @MainActor
    private func saveEnrollment(_ enrollment: RemoteEnrollmentResult) {
        do {
            // install() clears the retained record once the binding commits.
            try RemoteCoreConfigStore.install(enrollment)
            pendingEnrollment = nil
            pendingWasRestored = false
            joinError = nil
            service.reconfigure()
            importStatus = "Joined the workspace as this Mac's Core. Syncing with the Relay; machines appear automatically as probes enroll."
        } catch {
            pendingEnrollment = enrollment
            joinError = "The workspace accepted this Mac, but saving its credential here failed: \(shortCode(error)). The pairing code is already used — don't request a new one. Fix the problem (unlock the Keychain, free up disk space) and save again; the join is kept until you do."
        }
    }

    @MainActor
    private func retrySavingEnrollment() {
        guard let enrollment = pendingEnrollment else { return }
        saveEnrollment(enrollment)
    }

    /// Offer an unfinished join from an earlier session. Read-only: the
    /// install itself still waits for the user to ask for it.
    @MainActor
    private func restorePendingEnrollment() {
        guard pendingEnrollment == nil, !service.isConfigured,
              let retained = RemoteCoreConfigStore.pendingEnrollment()
        else { return }
        pendingEnrollment = retained
        pendingWasRestored = true
    }

    @MainActor
    private func discardPendingEnrollment() {
        RemoteCoreConfigStore.discardPendingEnrollment()
        pendingEnrollment = nil
        pendingWasRestored = false
        joinError = nil
    }

    private func exportDescriptor() {
        exportStatus = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "vibebar-core-descriptor.json"
        panel.title = "Export Core Identity Descriptor"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // Narrow, deliberate exception to the "never write outside
            // ~/.vibebar/" rule (AGENTS.md § coding conventions): the
            // destination is chosen by the user in a save panel, the payload
            // is public-key material only, and the file lands 0600 — the
            // same contract as the --remote-identity-descriptor launch flag.
            try RemoteCoreConfigStore.writePublicDescriptor(to: url)
            exportStatus = "Descriptor exported. It contains public keys only."
        } catch {
            exportStatus = nil
            importError = "Export failed: \(shortCode(error))"
        }
    }

    private func importProvisioning() {
        importStatus = nil
        importError = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Import Remote Provisioning File"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try RemoteCoreConfigStore.install(from: url)
            service.reconfigure()
            importStatus = "Provisioning installed. Syncing with the Relay now. Delete the provisioning file — it still contains the Relay credential."
        } catch {
            importError = importHint(for: url, underlying: error)
        }
    }

    /// `install(from:)` rejects group/world-readable files by design; a file
    /// straight out of Downloads usually fails that check. Distinguish the
    /// permissions case so the fix is one obvious command, without loosening
    /// the store's rule.
    private func importHint(for url: URL, underlying error: Error) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let permissions = attributes?[.posixPermissions] as? NSNumber,
           permissions.intValue & 0o077 != 0 {
            return "Import failed: the file must be readable by you alone. Run: chmod 600 \(shellQuoted(url.path)) and import again."
        }
        return "Import failed: \(shortCode(error)). Check that this is an unmodified provisioning file for this Mac."
    }

    /// POSIX single-quote escaping so a filename containing shell
    /// metacharacters (quotes, `$(...)`) stays inert if the user copies the
    /// suggested command into Terminal.
    private func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Disconnect

    private var disconnectSection: some View {
        section(L10n.Settings.Remote.disconnect) {
            Text(L10n.Settings.Remote.disconnectIntro)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(role: .destructive) {
                confirmingDisconnect = true
            } label: {
                Label(L10n.Settings.Remote.disconnectButton, systemImage: "bolt.slash")
            }
            .confirmationDialog(
                L10n.Settings.Remote.disconnectTitle,
                isPresented: $confirmingDisconnect,
                titleVisibility: .visible
            ) {
                Button(L10n.Settings.Remote.disconnect, role: .destructive) {
                    disconnect()
                }
                Button(L10n.Common.cancel, role: .cancel) {}
            } message: {
                Text(L10n.Settings.Remote.disconnectDetail)
            }
        }
    }

    private func disconnect() {
        do {
            try RemoteCoreConfigStore.uninstall()
            service.reconfigure()
            importStatus = nil
            importError = nil
            exportStatus = nil
            joinError = nil
            joinCode = ""
            discardPendingEnrollment()
        } catch {
            importError = "Disconnect failed: \(shortCode(error))"
        }
    }

    // MARK: - Helpers

    private func shortCode(_ error: Error) -> String {
        (error as? RemoteSyncError)?.code ?? error.localizedDescription
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 128, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
    }

    private func includedInTotals(_ machine: RemoteMachineSummary) -> Binding<Bool> {
        Binding(
            get: { settingsStore.settings.remoteCostIncludedMachineIDs.contains(machine.id) },
            set: { included in
                if included {
                    settingsStore.settings.remoteCostIncludedMachineIDs.insert(machine.id)
                } else {
                    settingsStore.settings.remoteCostIncludedMachineIDs.remove(machine.id)
                }
            }
        )
    }

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        SettingsSectionCard(title: title, density: density, content: content)
    }
}
