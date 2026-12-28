import SwiftUI
import VibeBarCore

// The parts of device sync that say how it is going: the summary line, the
// compact indicator, "What syncs", the settings that travel and the activity
// list. Every word comes from Core's `DeviceSyncSurfaces`; the model derives
// the rows once per change, so a view here only lays them out.

extension DeviceSyncTone {
    var color: Color {
        switch self {
        case .good: .green
        case .quiet: .secondary
        case .active: .accentColor
        case .attention: .orange
        }
    }
}

/// A dot and a word, in the tone's colour where it matters.
struct DeviceSyncStateChip: View {
    let label: String
    let tone: DeviceSyncTone
    var fontSize: CGFloat = 11

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tone.color).frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(label)
                .font(.system(size: fontSize, weight: .medium))
                .lineLimit(1)
                .fixedSize()
        }
        .foregroundStyle(tone == .quiet ? Color.secondary : tone.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(tone.color.opacity(0.10)))
    }
}

/// Settings' top line: the overall state and when everything last agreed.
struct DeviceSyncSummaryLine: View {
    let status: DeviceSyncOverallStatus
    let onSync: (() -> Void)?
    /// Opens the pending list; `nil` while nothing waits.
    var onReview: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(status.tone.color).frame(width: 9, height: 9)
                .accessibilityHidden(true)
            PageClock(interval: 30) { now in
                VStack(alignment: .leading, spacing: 1) {
                    Text(status.title(now: now))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(status.tone == .attention ? Color.orange : Color.primary)
                    Text(status.detail(now: now))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 8)
            if let onReview {
                Button(L10n.Settings.DeviceSync.Attention.review, action: onReview)
                    .buttonStyle(.borderedProminent)
            }
            if let onSync {
                Button {
                    onSync()
                } label: {
                    Label(L10n.Settings.Remote.syncNow, systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(status.kind == .syncing)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(status.tone.color.opacity(status.tone == .quiet ? 0.06 : 0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(status.tone.color.opacity(0.22), lineWidth: 0.6)
        )
    }
}

/// The compact form for page headers and the Workbench sidebar: a dot and a
/// few words; a click opens Settings › Device Sync. Static apart from the
/// half-minute clock that ages "1 minute ago".
struct DeviceSyncIndicator: View {
    @ObservedObject var model: DeviceSyncModel
    var fontSize: CGFloat = 10.5
    let open: () -> Void

    @State private var isHovering = false

    var body: some View {
        if let status = model.overall {
            Button {
                // Something waits: the click goes straight to the list of it.
                if case .attention = status.kind { model.showsAttention = true }
                open()
            } label: {
                PageClock(interval: 30) { now in
                    HStack(spacing: 5) {
                        Circle().fill(status.tone.color).frame(width: 6, height: 6)
                        Text(status.title(now: now))
                            .font(.system(size: fontSize, weight: .medium))
                            .foregroundStyle(status.tone == .attention ? Color.orange : Color.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.primary.opacity(isHovering ? 0.08 : 0.0001)))
                    .contentShape(Capsule())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.Settings.DeviceSync.Summary.accessibility(state: status.title(now: now)))
                }
            }
            .buttonStyle(.vibeBar(cornerRadius: 9))
            .onHover { isHovering = $0 }
            .help(L10n.Settings.DeviceSync.Summary.openHelp)
            .accessibilityHint(L10n.Settings.DeviceSync.Summary.openHelp)
        }
    }
}

// MARK: - What syncs

struct DeviceSyncScopesCard: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel
    /// Another sheet of this page is up, such as joining or adding a device.
    var isBusy = false

    @State private var turningOff: DeviceSyncRange?
    @State private var asksForAmounts = false
    /// An agreement that waits for an earlier withdrawal to finish.
    @State private var agreeing = false

    /// An installation that was already syncing quota is asked once. The
    /// question waits for any other sheet of the page.
    private var shouldAsk: Bool {
        model.shouldPromptForQuotaAmounts && !isBusy && !model.showsAttention && !agreeing
    }

    /// Every kind of data's notice opens the same list of pending items.
    private var review: () -> Void { { [model] in model.showsAttention = true } }

    var body: some View {
        SettingsSectionCard(title: L10n.Settings.DeviceSync.Range.sectionTitle, density: density) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.rangeRows) { row in
                    DeviceSyncScopeRow(
                        row: row,
                        prepush: model.presentation.preferences.prepushTranscripts,
                        setEnabled: { enabled in
                            if enabled { model.setRange(row.range, enabled: true) } else { turningOff = row.range }
                        },
                        setPrepush: { model.setPrepushTranscripts($0) },
                        amounts: agreeing || model.quotaAmountsConsent == .agreed,
                        amountsPending: agreeing,
                        // Turning it on is the consent itself, so it always
                        // goes through the sheet that states the scope.
                        setAmounts: { enabled in
                            if enabled { asksForAmounts = true } else { model.declineQuotaAmounts() }
                        },
                        review: review
                    )
                    .equatable()
                    if row.range == .usage, let shared = model.sharedSurface {
                        Divider().opacity(0.45).padding(.vertical, 2)
                        SharedUsageRow(
                            surface: shared, activity: model.sharedActivity,
                            canPresent: !isBusy && !model.showsAttention && !asksForAmounts,
                            run: { [model] in model.runShared($0) },
                            cancelPrompt: { [model] in model.cancelSharedPrompt() },
                            review: review
                        )
                    }
                    if row.id != model.rangeRows.last?.id {
                        Divider().opacity(0.45).padding(.vertical, 2)
                    }
                }
            }
        }
        .confirmationDialog(
            turningOff.map { L10n.Settings.DeviceSync.Range.Off.title(scope: DeviceSyncRangeRow.title($0)) } ?? "",
            isPresented: Binding(get: { turningOff != nil }, set: { if !$0 { turningOff = nil } }),
            titleVisibility: .visible,
            presenting: turningOff
        ) { range in
            Button(L10n.Settings.DeviceSync.Range.Off.confirm, role: .destructive) {
                model.setRange(range, enabled: false)
            }
            Button(L10n.Common.cancel, role: .cancel) {}
        } message: { _ in
            Text(L10n.Settings.DeviceSync.Range.Off.detail)
        }
        .sheet(isPresented: $asksForAmounts) {
            DeviceSyncAmountsConsentSheet(
                agree: {
                    agreeing = true
                    Task {
                        await model.agreeToQuotaAmounts()
                        agreeing = false
                    }
                },
                decline: { model.declineQuotaAmounts() }
            )
            .vibeBarNoInitialFocus()
            .vibeBarSystemControlFocus()
        }
        .onAppear { if shouldAsk { asksForAmounts = true } }
        .onChange(of: shouldAsk) { _, ask in if ask { asksForAmounts = true } }
    }
}

/// States what syncing amounts sends before this Mac sends any of it.
struct DeviceSyncAmountsConsentSheet: View {
    let agree: () -> Void
    let decline: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var items: [String] {
        [
            L10n.Settings.DeviceSync.Amounts.Consent.Item.balances,
            L10n.Settings.DeviceSync.Amounts.Consent.Item.grants,
            L10n.Settings.DeviceSync.Amounts.Consent.Item.spend,
            L10n.Settings.DeviceSync.Amounts.Consent.Item.resets,
            L10n.Settings.DeviceSync.Amounts.Consent.Item.bucketMoney,
            L10n.Settings.DeviceSync.Amounts.Consent.Item.estimate,
        ]
    }

    private var notes: [String] {
        [
            L10n.Settings.DeviceSync.Amounts.Consent.relay,
            L10n.Settings.DeviceSync.Amounts.Consent.hidden,
            L10n.Settings.DeviceSync.Amounts.Consent.withdraw,
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.Settings.DeviceSync.Amounts.Consent.title)
                .font(.headline)
            Text(L10n.Settings.DeviceSync.Amounts.Consent.intro)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(verbatim: "•").foregroundStyle(.secondary)
                        Text(item).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(notes, id: \.self) { note in
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button(L10n.Settings.DeviceSync.Library.Choice.notNow) {
                    decline()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.Settings.DeviceSync.Amounts.Consent.confirm) {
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

private struct DeviceSyncScopeRow: View, Equatable {
    let row: DeviceSyncRangeRow
    let prepush: Bool
    let setEnabled: (Bool) -> Void
    let setPrepush: (Bool) -> Void
    var amounts = false
    var amountsPending = false
    var setAmounts: (Bool) -> Void = { _ in }
    /// Opens the page where its pending items are decided.
    var review: (() -> Void)?
    private let language = LanguageStamp.current

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.prepush == rhs.prepush && lhs.amounts == rhs.amounts && lhs.amountsPending == rhs.amountsPending && lhs.language == rhs.language
    }

    private var isTranscripts: Bool { row.range == .transcripts }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                        .font(.callout.weight(.medium))
                    Text(row.summary)
                        .font(.caption)
                        .foregroundStyle(isTranscripts ? Color.primary.opacity(0.8) : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                DeviceSyncStateChip(label: row.state.label, tone: row.state.tone, fontSize: 10.5)
                Toggle(row.title, isOn: Binding(get: { row.isEnabled }, set: setEnabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel(row.title)
                    .accessibilityValue(row.state.label)
            }
            if row.isEnabled {
                PageClock(interval: 30) { now in
                    Text(([row.cadence(prepush: prepush)] + row.facts(now: now)).joined(separator: " · "))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let detail = row.detail {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(detail, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if let review, row.state.tone == .attention {
                        Button(L10n.Settings.DeviceSync.Attention.review, action: review)
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            if isTranscripts, row.isEnabled {
                prepushOption
            }
            if row.range == .quota, row.isEnabled {
                amountsOption
            }
        }
        .padding(.vertical, 7)
    }

    private var amountsOption: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: Binding(get: { amounts }, set: setAmounts)) {
                Text(L10n.Settings.DeviceSync.Amounts.Toggle.title)
                    .font(.caption)
            }
            .toggleStyle(.checkbox)
            .disabled(amountsPending)
            Text(L10n.Settings.DeviceSync.Amounts.Toggle.detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .padding(.leading, 20)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 2)
        .padding(.top, 2)
    }

    private var prepushOption: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: Binding(get: { prepush }, set: setPrepush)) {
                Text(L10n.Settings.DeviceSync.Range.Transcripts.prepush)
                    .font(.caption)
            }
            .toggleStyle(.checkbox)
            Text(L10n.Settings.DeviceSync.Range.Transcripts.budget(
                size: Int64(DeviceSyncTranscriptService.defaultByteBudget)
                    .formatted(.byteCount(style: .memory).locale(AppLocale.current))
            ))
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .padding(.leading, 20)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 2)
        .padding(.top, 2)
    }
}

// MARK: - Settings that travel

struct DeviceSyncSettingsListCard: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel
    /// The row the pending list just opened, marked for a moment.
    var highlighted: DeviceSyncLibrarySetting?

    var body: some View {
        SettingsSectionCard(title: L10n.Settings.DeviceSync.Setting.sectionTitle, density: density) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.Settings.DeviceSync.Setting.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(DeviceSyncLibrarySetting.allCases, id: \.self) { key in
                    let entry = model.settingEntries[key]
                    HStack(spacing: 8) {
                        Text(DeviceSyncSettingName.title(key))
                            .font(.callout)
                        Spacer(minLength: 8)
                        if let entry {
                            DeviceSyncStateChip(label: entry.chip.label, tone: entry.chip.tone, fontSize: 10.5)
                                .help(entry.conflictExplanation ?? entry.chip.label)
                            if entry.choices.contains(.useTheirs), entry.chip.isPending {
                                Button(L10n.Settings.DeviceSync.Library.Choice.useTheirs) {
                                    model.decide(entry, .useTheirs)
                                }
                                .controlSize(.small)
                                .disabled(model.libraryBusy != nil)
                                Button(L10n.Settings.DeviceSync.Library.Choice.keepMine) {
                                    model.decide(entry, .keepMine)
                                }
                                .controlSize(.small)
                                .disabled(model.libraryBusy != nil)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(highlighted == key ? 0.14 : 0)))
                    .padding(.horizontal, -6)
                    .animation(.easeOut(duration: 0.3), value: highlighted == key)
                    .id(DeviceSyncSettingsSection.settingAnchor(key))
                }
                if let last = model.lastSettingChange {
                    Divider().opacity(0.4)
                    Text(L10n.Settings.DeviceSync.Setting.lastChange)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    DeviceSyncActivityLine(row: last, isBusy: model.libraryBusy != nil) {
                        model.runLibrary(.undo(last.id), item: nil)
                    }
                }
            }
        }
    }
}

// MARK: - Activity

struct DeviceSyncActivityCard: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    @State private var showsAll = false
    private static let shown = 6

    var body: some View {
        SettingsSectionCard(title: L10n.Settings.DeviceSync.Activity.title, density: density) {
            VStack(alignment: .leading, spacing: 6) {
                let rows = showsAll ? model.activityRows : Array(model.activityRows.prefix(Self.shown))
                ForEach(rows) { row in
                    DeviceSyncActivityLine(row: row, isBusy: model.libraryBusy != nil) {
                        model.runLibrary(.undo(row.id), item: nil)
                    }
                }
                if model.activityRows.count > Self.shown {
                    Button(showsAll ? L10n.Settings.DeviceSync.Activity.showFewer
                           : L10n.Settings.DeviceSync.Activity.showAll(count: model.activityRows.count)) {
                        showsAll.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                if let failure = model.libraryFailure {
                    DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange,
                                     title: failure.message)
                }
            }
        }
    }
}

struct DeviceSyncActivityLine: View {
    let row: DeviceSyncActivityRow
    let isBusy: Bool
    let undo: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(AppLocale.string(row.time, dateStyle: .short, timeStyle: .short))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 104, alignment: .leading)
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(row.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .strikethrough(row.undone)
            .opacity(row.undone ? 0.55 : 1)
            Spacer(minLength: 8)
            if row.undone {
                Text(L10n.Settings.DeviceSync.Activity.undone)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if row.canUndo {
                Button(L10n.Workbench.Skills.Tidy.undo, action: undo)
                    .controlSize(.small)
                    .disabled(isBusy)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Overview breakdown

/// What each device adds to the Overview's cost headline, This Mac first,
/// and the switch between all of them and this Mac alone.
struct OverviewDeviceBreakdownView: View {
    let breakdown: OverviewDeviceBreakdown
    @Binding var scope: OverviewDeviceScope
    var shared: SharedUsageSurface?
    var openShared: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(L10n.Popover.Overview.Devices.scope, selection: $scope) {
                Text(L10n.Popover.Overview.Devices.all(count: breakdown.deviceCount)).tag(OverviewDeviceScope.allDevices)
                Text(L10n.Settings.DeviceSync.thisMac).tag(OverviewDeviceScope.thisMac)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text(L10n.Popover.Tab.devices)
                    Text(L10n.Cost.Timeframe.today).gridColumnAlignment(.trailing)
                    Text(L10n.Cost.Metric.sevenDay).gridColumnAlignment(.trailing)
                    Text(L10n.Cost.Metric.thirtyDay).gridColumnAlignment(.trailing)
                }
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(breakdown.entries) { entry in
                    GridRow {
                        HStack(spacing: 6) {
                            DeviceSyncIcon(platform: entry.platform, size: 18)
                            Text(entry.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 150, alignment: .leading)
                            if entry.isLocal { DeviceSyncLocalTag() }
                        }
                        if breakdown.unavailableDevices.contains(entry.id) {
                            Text(L10n.Quota.Forecast.Metric.unavailable).gridCellColumns(3)
                        } else {
                            figure(entry.totals.todayCostUSD, unavailable: breakdown.unavailablePeriods.contains(.today))
                            figure(entry.totals.last7DaysCostUSD, unavailable: breakdown.unavailablePeriods.contains(.week))
                            figure(entry.totals.last30DaysCostUSD, unavailable: breakdown.unavailablePeriods.contains(.month))
                        }
                    }
                    .font(.system(size: 11.5))
                    .opacity(scope == .thisMac && !entry.isLocal ? 0.45 : 1)
                    .accessibilityElement(children: .combine)
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    Text(scope == .thisMac ? L10n.Settings.DeviceSync.thisMac : L10n.Common.allDevices)
                        .font(.system(size: 11.5, weight: .semibold))
                    if scope != .thisMac && breakdown.groupWaitingForRepublication {
                        Text(L10n.Settings.DeviceSync.State.syncing).gridCellColumns(3)
                    } else if scope != .thisMac && breakdown.groupUnavailable {
                        Text(L10n.Quota.Forecast.Metric.unavailable).gridCellColumns(3)
                    } else {
                        let shown = scope == .thisMac ? breakdown.local : breakdown.total
                        figure(shown.todayCostUSD, unavailable: scope != .thisMac && breakdown.unavailablePeriods.contains(.today)).fontWeight(.semibold)
                        figure(shown.last7DaysCostUSD, unavailable: scope != .thisMac && breakdown.unavailablePeriods.contains(.week)).fontWeight(.semibold)
                        figure(shown.last30DaysCostUSD, unavailable: scope != .thisMac && breakdown.unavailablePeriods.contains(.month)).fontWeight(.semibold)
                    }
                }
                .font(.system(size: 11.5))
            }
            if let shared, scope != .thisMac { SharedUsageSource(surface: shared, open: openShared) }
            ForEach(shared?.overviewNotes ?? [L10n.Popover.Overview.Devices.note], id: \.self) { note in
                Text(note)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 400)
        .vibeBarNoInitialFocus()
    }

    private func figure(_ value: Double, unavailable: Bool = false) -> some View {
        Text(unavailable ? "—" : UsageFormatting.compactUSD(Int64((value * 1_000_000).rounded())))
            .monospacedDigit()
            .lineLimit(1)
    }
}
