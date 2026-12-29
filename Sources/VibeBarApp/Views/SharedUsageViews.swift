import SwiftUI
import VibeBarCore

// The shared totals on this Mac: their row in "What syncs", the switches of
// the Linux machines that can share their history, and the overview's time.
// Every word and state comes from Core's `SharedUsageSurface`, which the
// model derives once per change; none of these exist while it is `nil`.

/// One row, with the same switch as the kinds of data around it.
struct SharedUsageRow: View {
    let surface: SharedUsageSurface
    let activity: SharedUsageActivity
    /// Another sheet of the page is up; the question waits for it.
    let canPresent: Bool
    let run: (SharedUsageOperation) -> Void
    let cancelPrompt: () -> Void
    let review: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @State private var isTurningOff = false

    /// A machine's switch and an answer show their progress where they are.
    private var isRunning: Bool {
        guard let running = activity.running else { return false }
        return running.machineID == nil && running.question == nil
    }

    private var isOn: Bool {
        switch activity.running {
        case .enable: true
        case .disable: false
        default: surface.isOn
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.Settings.DeviceSync.Unified.title)
                        .font(.callout.weight(.medium))
                    Text(L10n.Settings.DeviceSync.Unified.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if isRunning {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(L10n.Settings.DeviceSync.State.syncing)
                } else {
                    DeviceSyncStateChip(label: surface.chip.label, tone: surface.chip.tone, fontSize: 10.5)
                }
                Toggle(L10n.Settings.DeviceSync.Unified.title, isOn: Binding(get: { isOn }, set: setOn))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(activity.running == .disable || !surface.hasUsage)
                    .accessibilityLabel(L10n.Settings.DeviceSync.Unified.title)
                    .accessibilityValue(surface.chip.label)
            }
            if surface.isOn { counter }
            ForEach(surface.hints, id: \.self) { hint($0) }
            if let notice { noticeView(notice) }
        }
        .padding(.vertical, 7)
        .confirmationDialog(L10n.Settings.DeviceSync.Unified.Off.title, isPresented: $isTurningOff, titleVisibility: .visible) {
            Button(L10n.Settings.DeviceSync.Unified.Off.confirm, role: .destructive) { run(.disable) }
            Button(L10n.Common.cancel, role: .cancel) {}
        } message: {
            Text(L10n.Settings.DeviceSync.Unified.Off.detail)
        }
        .sheet(isPresented: Binding(get: { canPresent && activity.prompt != nil }, set: { if !$0 { cancelPrompt() } })) {
            if let prompt = activity.prompt {
                SharedUsagePromptSheet(prompt: prompt, waitingFor: surface.waitingFor, isRunning: activity.running != nil,
                                       confirm: { run(.confirm(prompt.id)) }, cancel: cancelPrompt)
                    .vibeBarNoInitialFocus()
                    .vibeBarSystemControlFocus()
            }
        }
    }

    private func setOn(_ on: Bool) {
        if on { run(.enable) } else if surface.isPublisher { isTurningOff = true } else { run(.disable) }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var counter: some View {
        if surface.publisher != nil {
            HStack(spacing: 6) {
                PageClock(interval: 30) { now in
                    if let text = surface.countedBy(now: now) { hint(text) }
                }
                if surface.isPublisher { DeviceSyncLocalTag() }
                Spacer(minLength: 8)
                if surface.canCountHere, notice == nil {
                    Button(L10n.Settings.DeviceSync.Unified.countHere) { run(.takeOver) }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(activity.running != nil)
                }
            }
        }
    }

    /// A request that failed here comes first: its retry is what was asked.
    private var notice: SharedUsageSurface.Notice? {
        if let failed = activity.failed, failed.operation.machineID == nil, failed.operation.question == nil {
            return .init(failed)
        }
        return surface.notice
    }

    private func noticeView(_ notice: SharedUsageSurface.Notice) -> some View {
        DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: notice.text) {
            if notice.hasButton, notice.action != .checkForUpdates || environment.updateController.isConfigured {
                Button(notice.buttonTitle) {
                    switch notice.action {
                    case let .run(operation): run(operation)
                    case .review: review()
                    case .checkForUpdates: environment.updateController.checkForUpdates()
                    }
                }
                .controlSize(.small)
                .disabled(activity.running != nil)
            }
        }
    }
}

/// Asks before the group's figures change or a part of them is given up.
struct SharedUsagePromptSheet: View {
    let prompt: SharedUsagePrompt
    var waitingFor: String?
    let isRunning: Bool
    let confirm: () -> Void
    let cancel: () -> Void

    private var isLoss: Bool { if case .loss = prompt { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(prompt.title)
                .font(.headline)
            ForEach(Array(prompt.lines(waitingFor: waitingFor).enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(index == 0 || isLoss ? .callout : .caption)
                    .foregroundStyle(index == 0 || isLoss ? Color.primary : Color.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if isRunning {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(L10n.Settings.DeviceSync.State.syncing)
                }
                Button(L10n.Common.cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isRunning)
                // Return must not give up history.
                if isLoss {
                    Button(prompt.confirm, role: .destructive, action: confirm)
                        .foregroundStyle(.red)
                        .disabled(isRunning)
                } else {
                    Button(prompt.confirm, action: confirm)
                        .keyboardShortcut(.defaultAction)
                        .disabled(isRunning)
                }
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 460)
        .interactiveDismissDisabled(isRunning)
    }
}

// MARK: - Linux history

struct SharedMachinesInput {
    let surface: SharedUsageSurface
    var machines: [SharedUsageSurface.Machine] = []
    /// With the totals off here, what is still shared can only be stopped.
    var onlyStops: Bool { !surface.isOn }
    let activity: SharedUsageActivity
    let run: (SharedUsageOperation) -> Void
}

/// One switch per Linux machine. Turning one on is the consent itself, so it
/// always goes through the sheet that says who can read what.
struct SharedMachinesSection: View {
    let density: Theme.Density
    let input: SharedMachinesInput
    let details: (SharedUsageState.Machine) -> String?

    @State private var sharing: SharedUsageSurface.Machine?
    @State private var stopping: SharedUsageSurface.Machine?

    var body: some View {
        SettingsSectionCard(title: input.onlyStops ? L10n.Settings.DeviceSync.Unified.title : L10n.Settings.Remote.costAggregation,
                            density: density) {
            if !input.onlyStops {
                Text(L10n.Settings.DeviceSync.Unified.Share.intro)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(input.machines) { row($0) }
            if let failed = input.activity.failed, let machine = input.machines.first(where: { $0.id == failed.operation.machineID }) {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: failed.text) {
                    if failed.stopsSharing {
                        Button(L10n.Settings.DeviceSync.Unified.Share.Stop.confirm) { stopping = machine }
                            .controlSize(.small)
                    } else if failed.canRetry {
                        Button(L10n.Common.retryNow) { input.run(failed.operation) }
                            .controlSize(.small)
                    }
                }
            }
        }
        .sheet(item: $sharing) { machine in
            SharedMachineConsentSheet(name: machine.name, timeZoneNote: machine.timeZoneNote()) { input.run(.share(machine.source)) }
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .confirmationDialog(
            L10n.Settings.DeviceSync.Unified.Share.Stop.title(device: stopping?.name ?? ""),
            isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } }),
            titleVisibility: .visible, presenting: stopping
        ) { machine in
            Button(L10n.Settings.DeviceSync.Unified.Share.Stop.confirm, role: .destructive) {
                input.run(.stopSharing(machine.source))
            }
            Button(L10n.Common.cancel, role: .cancel) {}
        } message: { _ in
            Text(L10n.Settings.DeviceSync.Unified.Share.Stop.detail)
        }
    }

    private func row(_ machine: SharedUsageSurface.Machine) -> some View {
        let running: Bool? = switch input.activity.running {
        case let .share(target)? where target.id == machine.id: true
        case let .stopSharing(target)? where target.id == machine.id: false
        default: nil
        }
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(machine.name)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if let detail = machine.detail ?? details(machine.source) {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let gap = machine.gap {
                    Text(gap)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if running != nil {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(L10n.Settings.DeviceSync.State.syncing)
            } else if machine.needsAttention {
                DeviceSyncStateChip(label: L10n.Status.Overview.needsAttention, tone: .attention, fontSize: 10.5)
            }
            if input.onlyStops {
                Button(L10n.Settings.DeviceSync.Unified.Share.Stop.confirm) { stopping = machine }
                    .controlSize(.small)
                    .disabled(running != nil)
                    .accessibilityLabel(L10n.Settings.DeviceSync.Unified.Share.Stop.title(device: machine.name))
            } else {
                Toggle(machine.name, isOn: Binding(
                    get: { running ?? machine.isShared },
                    set: { on in if on { sharing = machine } else { stopping = machine } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!machine.canChange || (machine.isShared ? running != nil : input.activity.running != nil))
                .accessibilityLabel(L10n.Settings.DeviceSync.Unified.Share.title(device: machine.name))
            }
        }
    }
}

struct SharedMachineConsentSheet: View {
    let name: String
    let timeZoneNote: String?
    let agree: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.Settings.DeviceSync.Unified.Share.title(device: name))
                .font(.headline)
            Text(L10n.Settings.DeviceSync.Unified.Share.detail)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let timeZoneNote {
                Text(timeZoneNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L10n.Settings.DeviceSync.Library.Choice.notNow) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.Settings.DeviceSync.Unified.Share.confirm) {
                    agree()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 460)
    }
}

// MARK: - Overview

/// Whose count the figures are, over the device list's note. Opens the row in
/// Settings that says more and turns it off.
struct SharedUsageSource: View {
    let surface: SharedUsageSurface
    let open: () -> Void

    var body: some View {
        if surface.showsGroupTotals {
            Button(action: open) {
                HStack(spacing: 4) {
                    PageClock(interval: 30) { now in
                        Text(surface.countedBy(now: now, besideFigures: true) ?? "")
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.vibeBar)
            .help(L10n.Settings.DeviceSync.Summary.openHelp)
            .accessibilityHint(L10n.Settings.DeviceSync.Summary.openHelp)
        }
    }
}

/// When the totals on show were made. The only part of the cost card that
/// observes device sync, so its updates redraw this line and nothing else.
struct SharedUsageTimestamp: View {
    @ObservedObject var model: DeviceSyncModel
    let fallback: Date?
    let fontSize: CGFloat
    let openSettings: () -> Void

    var body: some View {
        let surface = model.sharedSurface
        let date = surface?.showsGroupTotals == true ? surface?.shownAsOf : fallback
        // With no date the card itself says "Unavailable" and opens Settings.
        if surface?.notice != nil, let date {
            Button(action: openSettings) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    time(date).foregroundStyle(.secondary)
                }
                .font(.system(size: fontSize))
                .contentShape(Rectangle())
            }
            .buttonStyle(.vibeBar)
            .help(surface?.notice?.text ?? "")
            .accessibilityElement(children: .combine)
            .accessibilityLabel(surface?.notice?.text ?? "")
            .accessibilityHint(L10n.Settings.DeviceSync.Summary.openHelp)
        } else if let date {
            time(date)
                .font(.system(size: fontSize))
                .foregroundStyle(.tertiary)
        }
    }

    private func time(_ date: Date) -> some View {
        PageClock(interval: 30) { now in
            Text(ResetCountdownFormatter.updatedAgo(from: date, now: now))
        }
    }
}
