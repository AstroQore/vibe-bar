import AppKit
import SwiftUI
import VibeBarCore

/// The device sync sheets. Each shows what the model is doing and asks it for
/// the next step; what people type lives in the sheet and goes with it, and
/// the keys and codes the model holds are dropped when a sheet closes.
struct DeviceSyncSheet: View {
    let flow: DeviceSyncFlow
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    var body: some View {
        switch flow {
        case .join: JoinSheet(density: density, model: model)
        case .add: AddDeviceSheet(density: density, model: model)
        case .first: FirstMacSheet(density: density, model: model)
        case .recover: RecoverSheet(density: density, model: model)
        }
    }
}

// MARK: - Chrome

private struct SheetFrame<Content: View, Buttons: View>: View {
    let density: Theme.Density
    let title: String
    var subtitle: String?
    /// What is running, beside a spinner.
    var progress: String?
    var footnote: String?
    var error: String?
    let height: CGFloat
    @ViewBuilder let content: () -> Content
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: density.titleFontSize, weight: .semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: density.subtitleFontSize))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if let error {
                    DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: error)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack(spacing: 10) {
                if let progress {
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.small)
                        Text(progress)
                    }
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
                } else if let footnote {
                    Text(footnote)
                        .font(.system(size: density.subtitleFontSize))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                buttons()
            }
            .frame(minHeight: 24)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 540, height: height)
        // Codes, keys and identifiers: nothing here is prose to correct.
        .autocorrectionDisabled()
        .writingToolsBehavior(.disabled)
    }
}

private struct SheetOutcome<Extra: View>: View {
    let systemImage: String
    let tint: Color
    let title: String
    let detail: String
    @ViewBuilder var extra: () -> Extra

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            extra()
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension SheetOutcome where Extra == EmptyView {
    init(systemImage: String = "checkmark.circle", tint: Color = .green, title: String, detail: String) {
        self.init(systemImage: systemImage, tint: tint, title: title, detail: detail) { EmptyView() }
    }
}

private struct SheetProgress: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A label over a field, with what is wrong with it underneath.
private struct SheetField<Field: View>: View {
    let label: String
    var hint: String?
    var problem: String?
    @ViewBuilder let field: () -> Field

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            field()
                .accessibilityLabel(label)
            if let problem {
                Text(problem)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if let hint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Join

private struct JoinSheet: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var name = DeviceSyncModel.computerName
    @State private var hasJoined = false
    @State private var isStopping = false

    private var presentation: DeviceSyncPresentation { model.presentation }

    private enum Step { case form, waiting, done }

    private var step: Step {
        if hasJoined || presentation.status.details.contains(where: \.isLocal) { return .done }
        if presentation.verification != nil || presentation.operation == .awaitingApproval { return .waiting }
        return .form
    }

    var body: some View {
        let step = step
        SheetFrame(
            density: density,
            title: L10n.Settings.DeviceSync.Join.title,
            subtitle: step == .form ? L10n.Settings.DeviceSync.Join.subtitle : nil,
            progress: progress(step),
            error: step == .done ? nil : presentation.error?.message(during: .join),
            height: 330
        ) {
            switch step {
            case .form: form
            case .waiting: waiting
            case .done:
                SheetOutcome(title: L10n.Settings.DeviceSync.Join.done, detail: L10n.Settings.DeviceSync.Join.doneDetail)
            }
        } buttons: {
            buttons(step)
        }
        .onAppear {
            if presentation.verification == nil { model.closeFlow() } else { waitForApproval() }
        }
        .onChange(of: presentation.verification) { _, number in
            if number != nil { code = "" }
        }
        .onChange(of: presentation.operation) { old, new in
            guard new == nil, presentation.error == nil else { return }
            if old == .awaitingApproval, presentation.verification == nil { hasJoined = true }
            waitForApproval()
        }
        .onDisappear {
            code = ""
            // A join that is waiting goes on; one still being sent does not.
            if presentation.verification == nil, presentation.operation != .awaitingApproval { model.closeFlow() }
        }
    }

    private func progress(_ step: Step) -> String? {
        switch presentation.operation {
        case .joining: L10n.Settings.DeviceSync.Join.connecting
        case .awaitingApproval where step == .waiting: L10n.Settings.DeviceSync.Join.waiting
        default: nil
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetField(
                label: L10n.Settings.DeviceSync.code,
                problem: !code.isEmpty && invitation == nil ? L10n.Settings.DeviceSync.Error.invalidCode : nil
            ) {
                TextField("VB2-…", text: $code, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(3, reservesSpace: true)
                    .onSubmit(join)
            }
            SheetField(label: L10n.Settings.DeviceSync.Join.name) {
                TextField(DeviceSyncModel.computerName, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(join)
            }
        }
        .disabled(presentation.operation != nil)
    }

    private var waiting: some View {
        VStack(spacing: 16) {
            Text(L10n.Settings.DeviceSync.Join.check)
                .font(.callout)
                .multilineTextAlignment(.center)
            if let number = presentation.verification { DeviceSyncNumberView(number: number) }
            Text(L10n.Settings.DeviceSync.Join.background)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func buttons(_ step: Step) -> some View {
        switch step {
        case .form:
            Button(L10n.Common.cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L10n.Settings.Remote.join, action: join)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canJoin)
        case .waiting:
            Button(L10n.Settings.DeviceSync.Joining.stop) { isStopping = true }
                .confirmationDialog(
                    L10n.Settings.DeviceSync.Joining.stopTitle, isPresented: $isStopping, titleVisibility: .visible
                ) {
                    Button(L10n.Settings.DeviceSync.Joining.stop, role: .destructive) {
                        model.abandonEnrollment()
                        dismiss()
                    }
                    Button(L10n.Common.cancel, role: .cancel) {}
                } message: {
                    Text(L10n.Settings.DeviceSync.Joining.stopDetail)
                }
            if presentation.error != nil {
                Button(L10n.Settings.DeviceSync.Join.keepWaiting) { model.perform(.waitForApproval) }
            }
            Button(L10n.Common.close) { dismiss() }
                .keyboardShortcut(.cancelAction)
        case .done:
            Button(L10n.Common.done) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    private var invitation: String? { DeviceSyncInput.invitation(code) }

    private var canJoin: Bool {
        presentation.operation == nil && invitation != nil && DeviceSyncInput.deviceName(name) != nil
    }

    private func join() {
        guard canJoin, let invitation, let name = DeviceSyncInput.deviceName(name) else { return }
        model.perform(.join(invitation: invitation, name: name))
    }

    private func waitForApproval() {
        guard step == .waiting, presentation.operation == nil, presentation.verification != nil else { return }
        model.perform(.waitForApproval)
    }
}

// MARK: - Add a device

private struct AddDeviceSheet: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    private enum Outcome: Equatable {
        case added(String), denied, expired
    }

    @Environment(\.dismiss) private var dismiss
    @State private var countdown: DeviceSyncCountdown?
    @State private var outcome: Outcome?
    /// The device being approved, for the result: the request is gone by then.
    @State private var approving: String?

    private var presentation: DeviceSyncPresentation { model.presentation }

    var body: some View {
        SheetFrame(
            density: density,
            title: L10n.Settings.DeviceSync.Add.title,
            subtitle: isShowingCode ? L10n.Settings.DeviceSync.Add.subtitle : nil,
            progress: progress,
            error: outcome == nil ? presentation.error?.message(during: .add) : nil,
            height: presentation.joinRequest == nil ? 310 : 390
        ) {
            content
        } buttons: {
            buttons
        }
        .interactiveDismissDisabled(presentation.operation == .approving)
        .onAppear {
            model.closeFlow()
            if presentation.invitation != nil { startCountdown() }
            advance()
        }
        .onChange(of: presentation.invitation) { _, invitation in
            if invitation != nil { startCountdown() }
        }
        .onChange(of: presentation.operation) { old, new in
            guard new == nil else { return }
            if old == .approving {
                if presentation.error == nil { outcome = .added(approving ?? "") }
            } else {
                if presentation.error == .invitationExpired { expire() }
                advance()
            }
        }
        .task(id: countdown) {
            guard let countdown else { return }
            try? await Task.sleep(for: .seconds(max(0, countdown.deadline.timeIntervalSinceNow)))
            if !Task.isCancelled, outcome == nil, presentation.joinRequest == nil { expire() }
        }
        .onDisappear { model.closeFlow() }
    }

    private var isShowingCode: Bool {
        outcome == nil && presentation.joinRequest == nil && presentation.invitation != nil
    }

    private var progress: String? {
        guard outcome == nil else { return nil }
        switch presentation.operation {
        case .approving: return L10n.Settings.DeviceSync.Add.approving
        case .awaitingJoiner: return L10n.Settings.DeviceSync.Add.waiting
        default: return nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch outcome {
        case let .added(name):
            SheetOutcome(
                title: L10n.Settings.DeviceSync.Add.done(device: name),
                detail: L10n.Settings.DeviceSync.Add.doneDetail
            )
        case .denied:
            SheetOutcome(
                systemImage: "hand.raised", tint: .secondary,
                title: L10n.Settings.DeviceSync.Add.denied,
                detail: L10n.Settings.DeviceSync.Add.deniedDetail
            )
        case .expired:
            SheetOutcome(
                systemImage: "clock", tint: .secondary,
                title: L10n.Settings.DeviceSync.Add.expired,
                detail: L10n.Settings.DeviceSync.Add.expiredDetail
            )
        case nil:
            if let request = presentation.joinRequest {
                approval(request)
            } else if let invitation = presentation.invitation {
                code(invitation)
            } else if presentation.error == nil {
                SheetProgress(text: L10n.Settings.DeviceSync.Add.making)
            }
        }
    }

    private func code(_ invitation: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.Settings.DeviceSync.code)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Text(invitation)
                        .font(.system(size: 13, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // Nobody wants two hundred letters read out.
                        .accessibilityLabel(L10n.Settings.DeviceSync.code)
                    DeviceSyncCopyButton(title: L10n.Settings.DeviceSync.Add.copy, text: invitation, concealed: true)
                        .buttonStyle(.borderedProminent)
                }
                .padding(.leading, 12)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .workbenchFieldSurface()
            }
            HStack(spacing: 14) {
                if let countdown {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Label(
                            L10n.Settings.DeviceSync.Add.expiresIn(time: countdown.text(at: context.date)),
                            systemImage: "clock"
                        )
                        .monospacedDigit()
                    }
                }
                Text(L10n.Settings.DeviceSync.Add.secret)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func approval(_ request: SyncPairingRequest) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 3) {
                Text(L10n.Settings.DeviceSync.Add.request(device: request.name))
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                Group {
                    switch request.role {
                    case .viewer: Label(L10n.Settings.DeviceSync.Kind.phone, systemImage: "iphone")
                    case .full: Label(L10n.Settings.DeviceSync.Kind.mac, systemImage: "desktopcomputer")
                    // Approved with the default source grants: usage and
                    // presence, written only.
                    case .source: Label(L10n.Settings.DeviceSync.Kind.writer, systemImage: "server.rack")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if request.role == .source {
                    Text(L10n.Settings.DeviceSync.Add.writerDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(L10n.Settings.DeviceSync.Add.compare(device: request.name))
                .font(.callout)
            DeviceSyncNumberView(number: request.check)
            Label {
                Text(L10n.Settings.DeviceSync.Add.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.callout)
            .frame(maxWidth: 420, alignment: .leading)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var buttons: some View {
        switch outcome {
        case .added:
            Button(L10n.Common.done) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        case .denied, .expired:
            Button(L10n.Common.close) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L10n.Settings.DeviceSync.Add.newCode, action: newCode)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        case nil:
            if let request = presentation.joinRequest {
                // Neither answer is the Return key's: this one is for reading.
                Button(L10n.Settings.DeviceSync.Add.deny) {
                    model.closeFlow()
                    outcome = .denied
                }
                .keyboardShortcut(.cancelAction)
                .disabled(presentation.operation == .approving)
                Button(L10n.Settings.DeviceSync.Add.approve) { approve(request) }
                    .disabled(presentation.operation != nil)
            } else {
                Button(L10n.Common.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if presentation.error != nil {
                    Button(L10n.Settings.DeviceSync.Add.newCode, action: newCode)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    /// Whatever comes next, once the model is free: a code, then a wait for
    /// the device that uses it.
    private func advance() {
        guard outcome == nil, presentation.operation == nil, presentation.error == nil else { return }
        if presentation.joinRequest != nil { return }
        if let invitation = presentation.invitation {
            model.perform(.waitForJoiner(invitation: invitation))
        } else {
            model.perform(.invite)
        }
    }

    private func startCountdown() { countdown = DeviceSyncCountdown(from: Date()) }

    private func expire() {
        outcome = .expired
        model.closeFlow()
    }

    private func newCode() {
        countdown = nil
        outcome = nil
        model.closeFlow()
        advance()
    }

    private func approve(_ request: SyncPairingRequest) {
        guard let invitation = presentation.invitation else { return }
        approving = request.name
        model.perform(.approve(invitation: invitation, verification: request.check))
    }
}

// MARK: - First Mac

private struct FirstMacSheet: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    private enum Step { case key, relay }
    /// The hosted relay first: it is the default.
    private enum RelayMode: Hashable { case official, selfHosted }

    private struct Created: Equatable {
        let group: String
        let relay: String
        /// The relay's operator paused the group before it was finished.
        var paused = false
    }

    @Environment(\.dismiss) private var dismiss
    @State private var step: Step = DeviceSyncDemo.startsAtRelay ? .relay : .key
    @State private var hasSavedKey = false
    @State private var group = ""
    @State private var credential = ""
    @State private var relay = ""
    @State private var creating: Created?
    @State private var created: Created?
    @State private var isDiscarding = false
    @State private var mode: RelayMode = .official
    @State private var customControlPlane = false
    @State private var controlPlaneText = ""

    private var presentation: DeviceSyncPresentation { model.presentation }

    private var isCreating: Bool { presentation.operation == .creatingWorkspace }

    private var official: DeviceSyncOfficialState { presentation.official }

    /// The control plane this sheet talks to; nil while the typed one is not
    /// an acceptable address.
    private var controlPlane: ControlPlaneOrigin? {
        customControlPlane ? try? ControlPlaneOrigin(controlPlaneText) : .default
    }

    /// A creation this Mac stored and the engine is still finishing; the
    /// sheet shows it instead of making new keys.
    private var finishing: DeviceSyncFinishingGroup? { created == nil ? presentation.finishing : nil }

    /// What a made group reads as now: paused while the engine says so,
    /// ready only once this Mac is a member of a group that is not paused.
    private var createdOutcome: DeviceSyncCreatedOutcome? {
        created.map {
            DeviceSyncCreatedOutcome(status: presentation.status, finishing: presentation.finishing, reportedPaused: $0.paused)
        }
    }

    private var progress: String? {
        // Only while it is actually trying: an issue the relay reported is
        // said in the sheet instead.
        if finishing != nil || createdOutcome == .finishing {
            return DeviceSyncIssue(presentation.status.local) == nil ? L10n.Settings.DeviceSync.First.creating : nil
        }
        if presentation.operation == .creatingWorkspace, let until = official.waitingUntil {
            return L10n.Settings.DeviceSync.Official.waiting(time: AppLocale.string(until, dateStyle: .none, timeStyle: .short))
        }
        return switch presentation.operation {
        case .creatingWorkspace: L10n.Settings.DeviceSync.First.creating
        case .signingIn: L10n.Settings.DeviceSync.First.Official.signingIn
        case .loadingRegions: L10n.Settings.DeviceSync.First.Official.measuring
        default: nil
        }
    }

    private var errorText: String? {
        guard created == nil else { return nil }
        if mode == .official, let failure = official.failure {
            let text = failure.message(regions: official.regions)
            return text.isEmpty ? nil : text
        }
        return presentation.error?.message(during: .first)
    }

    var body: some View {
        SheetFrame(
            density: density,
            title: L10n.Settings.DeviceSync.firstButton,
            subtitle: subtitle,
            progress: progress,
            error: errorText,
            height: step == .relay && created == nil && finishing == nil ? 600 : 410
        ) {
            content
        } buttons: {
            buttons
        }
        .interactiveDismissDisabled(presentation.bootstrap != nil || presentation.operation != nil)
        .onAppear {
            model.closeFlow()
            let saved = presentation.preferences.controlPlaneOrigin
            if saved != .default {
                customControlPlane = true
                controlPlaneText = saved.text
            }
            model.refreshOfficialAccount()
            prepare()
        }
        .onChange(of: presentation.operation) { old, new in
            guard new == nil else { return }
            // The keys go once the relay has accepted them, whatever the
            // first sync after that did.
            if old == .creatingWorkspace, presentation.bootstrap == nil {
                // A creation stored before it failed is being finished, not
                // created: the sheet says so until the engine is done.
                created = official.created.map { Created(group: $0.group, relay: $0.relay, paused: $0.paused) }
                    ?? (presentation.finishing == nil ? creating : nil)
                credential = ""
            } else {
                prepare()
                loadRegionsIfSignedIn()
            }
        }
        .onChange(of: presentation.finishing) { old, new in
            // The engine published the stored roster while the sheet was
            // open; what it reads as (paused or ready) follows the engine.
            guard let old, new == nil, presentation.isMember else { return }
            created = Created(group: old.group, relay: old.relay)
        }
        .onChange(of: official.account) { _, _ in loadRegionsIfSignedIn() }
        .onChange(of: step) { _, _ in loadRegionsIfSignedIn() }
        .onChange(of: mode) { _, _ in loadRegionsIfSignedIn() }
        .confirmationDialog(
            L10n.Settings.DeviceSync.First.discardTitle, isPresented: $isDiscarding, titleVisibility: .visible
        ) {
            Button(L10n.Settings.Remote.discard, role: .destructive) { dismiss() }
            Button(L10n.Settings.DeviceSync.First.keepGoing, role: .cancel) {}
        } message: {
            Text(L10n.Settings.DeviceSync.First.discardDetail)
        }
        .onDisappear {
            credential = ""
            model.closeFlow()
        }
    }

    private var subtitle: String? {
        guard created == nil, finishing == nil else { return nil }
        return step == .key ? L10n.Settings.DeviceSync.First.keySubtitle : L10n.Settings.DeviceSync.First.relaySubtitle
    }

    @ViewBuilder
    private var content: some View {
        if let created, createdOutcome == .finishing {
            finishingView(DeviceSyncFinishingGroup(group: created.group, relay: created.relay))
        } else if let created {
            // A group paused by the relay's operator shows that, not an
            // error, for as long as it stays paused: it finishes by itself
            // once resumed.
            let paused = createdOutcome == .paused
            SheetOutcome(
                systemImage: paused ? "pause.circle" : "checkmark.circle",
                tint: paused ? .secondary : .green,
                title: paused ? L10n.Settings.DeviceSync.Issue.Suspended.title : L10n.Settings.DeviceSync.First.done,
                detail: paused ? L10n.Settings.DeviceSync.Issue.Suspended.detail : L10n.Settings.DeviceSync.First.doneDetail
            ) {
                VStack(spacing: 8) {
                    savedRow(L10n.Settings.DeviceSync.groupID, created.group)
                    savedRow(L10n.Settings.DeviceSync.relayAddress, created.relay)
                }
                .padding(.top, 6)
            }
        } else if let finishing {
            finishingView(finishing)
        } else if let keys = presentation.bootstrap {
            switch step {
            case .key: recoveryKey(keys.recoveryCode)
            case .relay:
                VStack(alignment: .leading, spacing: 14) {
                    Picker(selection: $mode) {
                        Text(L10n.Settings.DeviceSync.First.Official.title).tag(RelayMode.official)
                        Text(L10n.Settings.DeviceSync.First.SelfHosted.title).tag(RelayMode.selfHosted)
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(presentation.operation != nil)
                    switch mode {
                    case .official: officialForm
                    case .selfHosted:
                        Text(L10n.Settings.DeviceSync.First.SelfHosted.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        relayForm(keys)
                    }
                }
            }
        } else if presentation.error == nil {
            SheetProgress(text: L10n.Settings.DeviceSync.First.making)
        }
    }

    /// The group is stored with this Mac's keys and the recovery key already
    /// saved; the engine publishes it by itself, so there is nothing to
    /// create and nothing to confirm again.
    private func finishingView(_ group: DeviceSyncFinishingGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let issue = DeviceSyncIssue(presentation.status.local) {
                DeviceSyncNotice(
                    systemImage: issue == .suspended ? "pause.circle" : "exclamationmark.triangle.fill",
                    tint: issue.needsAttention ? .orange : .secondary,
                    title: issue.title,
                    // The unreachable relay's detail speaks of an earlier
                    // sync, which a new group never had.
                    detail: issue == .relayUnreachable ? nil : issue.detail
                ) { EmptyView() }
            }
            savedRow(L10n.Settings.DeviceSync.groupID, group.group)
            savedRow(L10n.Settings.DeviceSync.relayAddress, group.relay)
        }
    }

    private func savedRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            DeviceSyncCopyButton(title: L10n.Common.copy, text: value)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .workbenchFieldSurface()
        .multilineTextAlignment(.leading)
    }

    private func recoveryKey(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.Settings.DeviceSync.First.keyWhy)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 12) {
                Text(Self.lines(key))
                    .font(.system(size: 19, weight: .medium, design: .monospaced))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .accessibilityLabel(L10n.Settings.DeviceSync.recoveryKey)
                    .accessibilityValue(key)
                DeviceSyncCopyButton(title: L10n.Settings.DeviceSync.First.copyKey, text: key, concealed: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .workbenchFieldSurface()
            Toggle(L10n.Settings.DeviceSync.First.saved, isOn: $hasSavedKey)
                .toggleStyle(.checkbox)
        }
    }

    /// Four groups to a line. The breaks are for reading: whoever selects
    /// the key instead of copying it can paste it back as it is.
    private static func lines(_ key: String) -> String {
        let groups = key.split(separator: "-")
        return stride(from: 0, to: groups.count, by: 4)
            .map { groups[$0..<min($0 + 4, groups.count)].joined(separator: "-") }
            .joined(separator: "\n")
    }

    private func relayForm(_ keys: DeviceSyncBootstrapInfo) -> some View {
        let command = DeviceSyncInput.firstDeviceCommand(
            group: groupID, signing: keys.signingPublicKey, agreement: keys.agreementPublicKey
        )
        return VStack(alignment: .leading, spacing: 14) {
            SheetField(
                label: L10n.Settings.DeviceSync.groupID,
                hint: L10n.Settings.DeviceSync.First.groupIDHint,
                problem: !group.isEmpty && groupID == nil ? L10n.Settings.DeviceSync.groupIDInvalid : nil
            ) {
                TextField("00000000-0000-0000-0000-000000000000", text: $group)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.Settings.DeviceSync.First.command)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    DeviceSyncCopyButton(title: L10n.Settings.DeviceSync.First.copyCommand, text: command)
                        .controlSize(.small)
                }
                Text(command)
                    .font(.system(size: 10.5, design: .monospaced))
                    .lineLimit(5)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .workbenchFieldSurface()
            }
            SheetField(
                label: L10n.Settings.DeviceSync.First.credential,
                problem: !credential.isEmpty && DeviceSyncInput.credential(credential) == nil
                    ? L10n.Settings.DeviceSync.First.credentialInvalid : nil
            ) {
                TextEditor(text: $credential)
                    .font(.system(size: 11, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 62)
                    .workbenchFieldSurface(cornerRadius: 6)
            }
            SheetField(
                label: L10n.Settings.DeviceSync.relayAddress,
                problem: !relay.isEmpty && DeviceSyncInput.relay(relay) == nil
                    ? L10n.Settings.DeviceSync.relayAddressInvalid : nil
            ) {
                TextField("https://relay.example.com", text: $relay)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit(create)
            }
        }
        .disabled(isCreating)
    }

    @ViewBuilder
    private var buttons: some View {
        if created != nil || finishing != nil {
            Button(L10n.Common.done) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        } else {
            Button(L10n.Common.cancel) {
                // While a Retry waits for the server's time, Cancel stops
                // the wait and keeps the sheet and its request id.
                if isCreating, official.waitingUntil != nil { model.cancelOperation() }
                else if presentation.bootstrap == nil { dismiss() } else { isDiscarding = true }
            }
            .keyboardShortcut(.cancelAction)
            .disabled(isCreating && official.waitingUntil == nil)
            switch step {
            case .key where presentation.bootstrap == nil && presentation.error != nil:
                Button(L10n.Common.retry) { model.perform(.prepareWorkspace) }
                    .keyboardShortcut(.defaultAction)
            case .key:
                Button(L10n.Onboarding.`continue`) { step = .relay }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!hasSavedKey || presentation.bootstrap == nil)
            case .relay:
                Button(L10n.Onboarding.back) { step = .key }
                    .disabled(presentation.operation != nil)
                if mode == .official, let decision = official.decision {
                    Button(decision == .workspaceExists ? L10n.Settings.DeviceSync.Official.createAnother
                                                        : L10n.Settings.DeviceSync.Official.startOver) {
                        createOnOfficialRelay(restart: decision == .workspaceExists ? .anotherGroup : .newAttempt)
                    }
                    .disabled(!canCreateOnOfficialRelay)
                }
                Button(mode == .official && official.offersRetry ? L10n.Common.retry : L10n.Settings.DeviceSync.First.create) {
                    if mode == .official { createOnOfficialRelay(restart: nil) } else { create() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(mode == .official ? !canCreateOnOfficialRelay : !canCreate)
            }
        }
    }

    private var groupID: String? { DeviceSyncInput.groupID(group) }

    private var canCreate: Bool {
        presentation.operation == nil && presentation.bootstrap != nil && hasSavedKey
            && DeviceSyncInput.credential(credential) != nil && DeviceSyncInput.relay(relay) != nil
    }

    private func prepare() {
        guard created == nil, finishing == nil, presentation.operation == nil, presentation.error == nil,
              presentation.bootstrap == nil else { return }
        model.perform(.prepareWorkspace)
    }

    private var canCreateOnOfficialRelay: Bool {
        presentation.operation == nil && presentation.bootstrap != nil && hasSavedKey && controlPlane != nil
            && official.account != nil && !official.regions.isEmpty
    }

    private func createOnOfficialRelay(restart: DeviceSyncOfficialRestart?) {
        guard canCreateOnOfficialRelay, let controlPlane else { return }
        model.perform(.officialCreate(controlPlane: controlPlane, region: official.region?.region.id,
                                      recoverySaved: hasSavedKey, restart: restart))
    }

    /// A sign-in kept from before counts as having chosen the hosted relay;
    /// without one, nothing is asked of the control plane until Sign In.
    private func loadRegionsIfSignedIn() {
        guard step == .relay, mode == .official, created == nil, finishing == nil, official.account != nil,
              official.regions.isEmpty,
              official.failure == nil, presentation.operation == nil, let controlPlane else { return }
        model.perform(.officialRegions(controlPlane: controlPlane))
    }

    private var officialForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.Settings.DeviceSync.First.Official.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let account = official.account {
                HStack(spacing: 8) {
                    Label(L10n.Settings.DeviceSync.First.Official.signedIn(account: account),
                          systemImage: "person.crop.circle.badge.checkmark")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button(L10n.Settings.DeviceSync.Official.signOut) {
                        if let controlPlane { model.perform(.officialSignOut(controlPlane: controlPlane)) }
                    }
                    .buttonStyle(.link)
                    .disabled(presentation.operation != nil || controlPlane == nil)
                }
                regionRow
            } else {
                Button {
                    if let controlPlane { model.perform(.officialSignIn(controlPlane: controlPlane)) }
                } label: {
                    Label(L10n.Settings.DeviceSync.First.Official.signIn, systemImage: "person.badge.key")
                }
                .disabled(presentation.operation != nil || controlPlane == nil || presentation.bootstrap == nil)
            }
            Text(L10n.Settings.DeviceSync.First.Official.privacy)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(L10n.Settings.Remote.differentControlCenter, isOn: $customControlPlane)
                .toggleStyle(.checkbox)
                .font(.caption)
                .disabled(presentation.operation != nil || official.account != nil)
            if customControlPlane {
                SheetField(
                    label: L10n.Settings.DeviceSync.First.Official.controlAddress,
                    problem: !controlPlaneText.isEmpty && controlPlane == nil
                        ? L10n.Settings.DeviceSync.First.Official.controlAddressInvalid : nil
                ) {
                    TextField(ControlPlaneOrigin.default.text, text: $controlPlaneText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .disabled(presentation.operation != nil || official.account != nil)
                }
            }
        }
    }

    @ViewBuilder
    private var regionRow: some View {
        if official.showsRegionChoice {
            VStack(alignment: .leading, spacing: 4) {
                Picker(L10n.Settings.Misc.region, selection: Binding(
                    get: { official.region?.region.id ?? "" },
                    set: { model.selectOfficialRegion($0) }
                )) {
                    ForEach(official.regions) { timing in
                        // Not timed yet is not "not reachable".
                        Text(official.measuring ? timing.region.name : timing.label)
                            .monospacedDigit()
                            .tag(timing.region.id)
                    }
                }
                // Issued or bound by the server: the choice is made.
                .disabled(presentation.operation != nil || official.regionFixed)
                Text(L10n.Settings.DeviceSync.First.Official.regionNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if official.regions.isEmpty, official.failure != nil, presentation.operation == nil, let controlPlane {
            Button(L10n.Common.retry) { model.perform(.officialRegions(controlPlane: controlPlane)) }
        }
    }

    private func create() {
        guard canCreate, let parsed = DeviceSyncInput.credential(credential),
              let origin = DeviceSyncInput.relay(relay) else { return }
        creating = Created(group: parsed.workspace, relay: origin.url.absoluteString)
        model.perform(.createWorkspace(credential: parsed, origin: origin, recoverySaved: hasSavedKey))
    }
}

// MARK: - Recover

private struct RecoverSheet: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var group = ""
    @State private var relay = ""
    @State private var kept: Set<String> = []
    @State private var hasRecovered = false
    @State private var hasAttempted = false

    private var presentation: DeviceSyncPresentation { model.presentation }

    private var isWorking: Bool {
        presentation.operation == .preparingRecovery || presentation.operation == .recovering
    }

    var body: some View {
        SheetFrame(
            density: density,
            title: L10n.Settings.DeviceSync.Recover.title,
            subtitle: presentation.recoveryDevices == nil && !hasRecovered ? L10n.Settings.DeviceSync.Recover.subtitle : nil,
            progress: progress,
            footnote: footnote,
            error: hasRecovered ? nil : presentation.error?.message(during: .recover),
            height: 390
        ) {
            if hasRecovered {
                SheetOutcome(title: L10n.Settings.DeviceSync.Recover.done, detail: L10n.Settings.DeviceSync.Recover.doneDetail)
            } else if let devices = presentation.recoveryDevices {
                deviceList(devices)
            } else {
                form
            }
        } buttons: {
            buttons
        }
        .interactiveDismissDisabled(presentation.operation == .recovering)
        .onAppear { model.closeFlow() }
        .onChange(of: presentation.operation) { old, new in
            guard old == .recovering, new == nil, presentation.recoveryDevices == nil else { return }
            hasRecovered = true
            key = ""
        }
        .onDisappear {
            key = ""
            // Stopped with the key accepted and nothing sent: the group has
            // not changed, so nothing of this is worth keeping. Once a
            // takeover was sent it may have arrived, and then it resumes.
            let unfinished = presentation.recoveryDevices != nil && !hasAttempted
            model.closeFlow()
            if unfinished { model.abandonEnrollment() }
        }
    }

    private var progress: String? {
        switch presentation.operation {
        case .preparingRecovery: L10n.Settings.DeviceSync.Recover.checking
        case .recovering: L10n.Settings.DeviceSync.Recover.running
        default: nil
        }
    }

    private var footnote: String? {
        guard !hasRecovered, let devices = presentation.recoveryDevices, devices.count > kept.count else { return nil }
        return L10n.Settings.DeviceSync.Recover.removing(count: devices.count - kept.count)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetField(label: L10n.Settings.DeviceSync.recoveryKey) {
                TextField("XXXX-XXXX-XXXX-XXXX-…", text: $key, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(2, reservesSpace: true)
            }
            SheetField(
                label: L10n.Settings.DeviceSync.groupID,
                problem: !group.isEmpty && DeviceSyncInput.groupID(group) == nil
                    ? L10n.Settings.DeviceSync.groupIDInvalid : nil
            ) {
                TextField("00000000-0000-0000-0000-000000000000", text: $group)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }
            SheetField(
                label: L10n.Settings.DeviceSync.relayAddress,
                problem: !relay.isEmpty && DeviceSyncInput.relay(relay) == nil
                    ? L10n.Settings.DeviceSync.relayAddressInvalid : nil
            ) {
                TextField("https://relay.example.com", text: $relay)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit(check)
            }
        }
        .disabled(isWorking)
    }

    private func deviceList(_ devices: [String: SyncDeviceKind]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if devices.isEmpty {
                Text(L10n.Settings.DeviceSync.Recover.noDevices)
                    .font(.callout)
            } else {
                Text(L10n.Settings.DeviceSync.Recover.devices)
                    .font(.callout.weight(.semibold))
                Text(L10n.Settings.DeviceSync.Recover.devicesDetail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(devices.keys.sorted(), id: \.self) { id in
                            recoveryRow(id, devices[id] ?? .full)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .disabled(isWorking)
    }

    private func recoveryRow(_ id: String, _ kind: SyncDeviceKind) -> some View {
        Toggle(isOn: Binding(
            get: { kept.contains(id) },
            set: { keep in if keep { kept.insert(id) } else { kept.remove(id) } }
        )) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(kind == .full ? L10n.Settings.DeviceSync.Kind.mac : L10n.Settings.DeviceSync.Kind.server)
                    .font(.body.weight(.medium))
                    .frame(minWidth: 52, alignment: .leading)
                Text(id)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var buttons: some View {
        if hasRecovered {
            Button(L10n.Common.done) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        } else {
            Button(L10n.Common.cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(presentation.operation == .recovering)
            if presentation.recoveryDevices == nil {
                Button(L10n.Onboarding.`continue`, action: check)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCheck)
            } else {
                // Not the Return key: what is left unchecked is removed.
                Button(L10n.Settings.DeviceSync.Recover.confirm) {
                    hasAttempted = true
                    model.perform(.recover(keeping: kept))
                }
                .disabled(presentation.operation != nil)
            }
        }
    }

    private var canCheck: Bool {
        presentation.operation == nil && DeviceSyncInput.recoveryKey(key) != nil
            && DeviceSyncInput.groupID(group) != nil && DeviceSyncInput.relay(relay) != nil
    }

    private func check() {
        guard canCheck, let code = DeviceSyncInput.recoveryKey(key), let workspace = DeviceSyncInput.groupID(group),
              let origin = DeviceSyncInput.relay(relay) else { return }
        kept = []
        model.perform(.prepareRecovery(code: code, workspace: workspace, origin: origin))
    }
}
