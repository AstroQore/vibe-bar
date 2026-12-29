import AppKit
import SwiftUI
import VibeBarCore

/// Settings › Device Sync: what this Mac shares with the user's other
/// devices, and with which. The older remote feature is folded under it.
///
/// The sheets hang off the outermost container, so a state change behind an
/// open sheet never rebuilds it or the text typed into it.
struct DeviceSyncSettingsSection: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var environment: AppEnvironment

    @State private var sheet: DeviceSyncFlow?
    @State private var removing: DeviceSyncDevice?
    @State private var isRemoving = false
    @State private var isLeaving = false
    @State private var isStopping = false
    /// The setting row "Open item" scrolled to, marked for a moment.
    @State private var highlightedSetting: DeviceSyncLibrarySetting?

    private var presentation: DeviceSyncPresentation { model.presentation }

    private var issue: DeviceSyncIssue? { DeviceSyncIssue(presentation.status.local) }

    var body: some View {
        ScrollViewReader { proxy in
            content
                .onAppear {
                    // A demo capture of a card further down the page.
                    guard let anchor = DeviceSyncDemo.opens else { return }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(700))
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                }
                .onAppear { if model.showsSharedRow { revealShared(proxy) } }
                .onChange(of: model.showsSharedRow) { _, shows in if shows { revealShared(proxy) } }
                .sheet(isPresented: $model.showsAttention) {
                    DeviceSyncAttentionSheet(
                        model: model,
                        open: { row in open(row, proxy: proxy) },
                        choose: { row, choice in choose(row, choice) }
                    )
                    .vibeBarNoInitialFocus()
                    .vibeBarSystemControlFocus()
                }
        }
    }

    // MARK: - Pending items

    /// Closes the list and goes where the item is decided: a skill's sync
    /// details on the Skills page, AGENTS.md's review on its page, a
    /// setting's row in Settings that sync, or a kind of data's row.
    private func open(_ row: DeviceSyncAttentionRow, proxy: ScrollViewProxy) {
        model.showsAttention = false
        switch row.place {
        case let .skill(name):
            model.focusedSkill = name
            environment.showWorkbench(page: .skillsManager)
        case .instructions:
            model.focusedInstructions = row.item.candidates.first { !$0.sections.isEmpty }?.selection
            environment.showWorkbench(page: .libraryInstructions)
        case let .setting(key):
            reveal(Self.settingAnchor(key), proxy: proxy)
            highlightedSetting = key
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                if highlightedSetting == key { highlightedSetting = nil }
            }
        case .range, .sharedUsage:
            reveal("scopes", proxy: proxy)
        }
    }

    /// Scrolls once the sheet has gone, so the page under it can move.
    private func reveal(_ anchor: String, proxy: ScrollViewProxy) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(anchor, anchor: .center) }
        }
    }

    private func revealShared(_ proxy: ScrollViewProxy) {
        model.showsSharedRow = false
        reveal("scopes", proxy: proxy)
    }

    private func choose(_ row: DeviceSyncAttentionRow, _ choice: DeviceSyncAttentionRow.Choice) {
        switch choice.action {
        case let .library(action):
            model.runLibrary(action, item: row.libraryItem)
        case let .reviewInstructions(selection, _):
            model.showsAttention = false
            model.focusedInstructions = selection
            environment.showWorkbench(page: .libraryInstructions)
        case .retrySync:
            model.perform(.syncNow)
        case let .answerSharedUsage(question, same):
            model.runShared(.answer(question, sameMachine: same))
        }
    }

    static func settingAnchor(_ key: DeviceSyncLibrarySetting) -> String { "setting." + key.rawValue }

    private var content: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            switch DeviceSyncStage(presentation, privacyMode: settingsStore.settings.costData.privacyModeEnabled) {
            case .paused:
                pausedCard
                // Signing out stays possible in Privacy Mode; it only
                // deletes the token here.
                if let account = presentation.official.account { officialAccountCard(account) }
            case .notSetUp: introCard
            case .joining: joiningCard
            case .recovering: recoveringCard
            case .member:
                if let overall = model.overall {
                    DeviceSyncSummaryLine(status: overall, onSync: issue == .removed ? nil : { model.perform(.syncNow) },
                                          onReview: model.attentionCount > 0 ? { model.showsAttention = true } : nil)
                }
                thisMacCard
                DeviceSyncScopesCard(density: density, model: model, isBusy: sheet != nil)
                    .id("scopes")
                if !model.devices.isEmpty { devicesCard.id("devices") }
                if presentation.preferences.library.settings {
                    DeviceSyncSettingsListCard(density: density, model: model, highlighted: highlightedSetting)
                        .id("settings")
                }
                if !model.activityRows.isEmpty {
                    DeviceSyncActivityCard(density: density, model: model)
                        .id("activity")
                }
                foldersCard
                if let account = presentation.official.account { officialAccountCard(account) }
                leaveCard
            }
            PreviousRemoteSection(density: density, service: environment.remoteProbeService, shared: sharedMachines)
        }
        .onAppear {
            model.syncPageOpened()
            model.refreshOfficialAccount()
        }
        .sheet(item: $sheet) { flow in
            DeviceSyncSheet(flow: flow, density: density, model: model)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .onAppear { sheet = sheet ?? DeviceSyncDemo.takeSheet() }
    }

    /// Which Linux machines share their history. The older feature's own
    /// switches stay in place while the totals are off here.
    private var sharedMachines: SharedMachinesInput? {
        guard let surface = model.sharedSurface, surface.isOn || !surface.machines.isEmpty else { return nil }
        return SharedMachinesInput(surface: surface, activity: model.sharedActivity) { [model] in model.runShared($0) }
    }

    // MARK: - Hosted relay account

    private func officialAccountCard(_ account: String) -> some View {
        SettingsSectionCard(title: L10n.Settings.DeviceSync.Official.accountTitle, density: density) {
            officialAccountRow(account)
        }
    }

    /// The sign-in kept for creating groups on the hosted relay. Syncing
    /// never uses it, so signing out changes nothing about the group.
    private func officialAccountRow(_ account: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            officialAccountLine(account)
            // The vault kept the token: still signed in, and saying so.
            if sheet == nil, presentation.official.failure == .keychain {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange,
                                 title: L10n.Settings.DeviceSync.Error.unexpected)
            }
        }
    }

    private func officialAccountLine(_ account: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.Settings.DeviceSync.Official.account(account: account))
                    .font(.callout)
                    .lineLimit(1)
                Text(L10n.Settings.DeviceSync.Official.accountDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L10n.Settings.DeviceSync.Official.signOut) {
                model.perform(.officialSignOut(controlPlane: presentation.preferences.controlPlaneOrigin))
            }
            .disabled(presentation.operation != nil)
        }
    }

    // MARK: - Not set up

    private var introCard: some View {
        SettingsSectionCard(title: L10n.Settings.Section.deviceSync, density: density) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.Settings.DeviceSync.intro)
                        .font(.callout)
                    Text(L10n.Settings.DeviceSync.privacy)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                if presentation.keyRemovalDeferred {
                    DeviceSyncNotice(
                        systemImage: "key", tint: .secondary,
                        title: L10n.Settings.DeviceSync.leftKeysBehind
                    )
                }
                failureNotice
                HStack(spacing: 10) {
                    Button(L10n.Settings.DeviceSync.joinButton) { sheet = .join }
                        .buttonStyle(.borderedProminent)
                    Button(L10n.Settings.DeviceSync.firstButton) { sheet = .first }
                    Button(L10n.Settings.DeviceSync.recoverButton) { sheet = .recover }
                        .buttonStyle(.link)
                }
                if let account = presentation.official.account {
                    Divider()
                    officialAccountRow(account)
                }
            }
        }
    }

    private var pausedCard: some View {
        SettingsSectionCard(title: L10n.Settings.Section.deviceSync, density: density) {
            DeviceSyncNotice(
                systemImage: "pause.circle", tint: .secondary,
                title: L10n.Settings.DeviceSync.Paused.title,
                detail: L10n.Settings.DeviceSync.Paused.detail
            ) {
                Button(L10n.Settings.Section.costData) { environment.showSettings(.page(.costData)) }
            }
        }
    }

    // MARK: - Part way in

    private var joiningCard: some View {
        SettingsSectionCard(title: L10n.Settings.Section.deviceSync, density: density) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.Settings.DeviceSync.Joining.title)
                    .font(.callout.weight(.semibold))
                Text(L10n.Settings.DeviceSync.Join.check)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let number = presentation.verification {
                    DeviceSyncNumberView(number: number, size: 26)
                }
                failureNotice
                HStack(spacing: 10) {
                    Button(L10n.Settings.DeviceSync.Joining.resume) { sheet = .join }
                        .buttonStyle(.borderedProminent)
                    stopButton(L10n.Settings.DeviceSync.Joining.stop)
                }
            }
        }
    }

    private var recoveringCard: some View {
        SettingsSectionCard(title: L10n.Settings.Section.deviceSync, density: density) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.Settings.DeviceSync.Recovering.title)
                    .font(.callout.weight(.semibold))
                Text(L10n.Settings.DeviceSync.Recovering.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button(L10n.Settings.DeviceSync.Recovering.resume) { sheet = .recover }
                        .buttonStyle(.borderedProminent)
                    Button(L10n.Settings.DeviceSync.Recovering.stop) { model.abandonEnrollment() }
                }
            }
        }
    }

    private func stopButton(_ title: String) -> some View {
        Button(title) { isStopping = true }
            .confirmationDialog(
                L10n.Settings.DeviceSync.Joining.stopTitle, isPresented: $isStopping, titleVisibility: .visible
            ) {
                Button(L10n.Settings.DeviceSync.Joining.stop, role: .destructive) { model.abandonEnrollment() }
                Button(L10n.Common.cancel, role: .cancel) {}
            } message: {
                Text(L10n.Settings.DeviceSync.Joining.stopDetail)
            }
    }

    // MARK: - This Mac

    private var thisMacCard: some View {
        SettingsSectionCard(title: L10n.Settings.DeviceSync.thisMac, density: density) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    DeviceSyncIcon(platform: .mac, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.devices.first(where: \.isLocal)?.name ?? DeviceSyncModel.computerName)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        // When it last synced is the summary line's, above.
                        localStatus
                    }
                    Spacer(minLength: 8)
                }
                if let issue {
                    DeviceSyncIssueNotice(issue: issue) {
                        switch issue.remedy {
                        case .none, .retry: EmptyView()
                        case .leave: Button(L10n.Settings.DeviceSync.Leave.button) { isLeaving = true }
                        }
                    }
                } else {
                    failureNotice
                }
            }
        }
    }

    @ViewBuilder
    private var localStatus: some View {
        if presentation.operation == .syncing {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text(L10n.Settings.DeviceSync.State.syncing)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            DeviceSyncStatusLabel(
                status: model.devices.first(where: \.isLocal)?.status
                    ?? .init(presentation.status.local, isLocal: true),
                fontSize: 11
            )
        }
    }

    // MARK: - Devices

    private var canManageDevices: Bool { issue.map { !$0.needsAttention } ?? true }

    private var devicesCard: some View {
        SettingsSectionCard(title: L10n.Popover.Tab.devices, density: density) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.devices) { device in
                    deviceRow(device)
                    if device.id != model.devices.last?.id { Divider().opacity(0.5) }
                }
                if model.devices.count == 1 {
                    Text(L10n.Settings.DeviceSync.onlyThisMac)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button(L10n.Settings.DeviceSync.Add.button) { sheet = .add }
                        .disabled(!canManageDevices)
                    if presentation.operation == .removing { ProgressView().controlSize(.small) }
                }
            }
        }
        .confirmationDialog(
            L10n.Settings.DeviceSync.Remove.title(device: removing?.name ?? ""),
            isPresented: $isRemoving, titleVisibility: .visible, presenting: removing
        ) { device in
            Button(L10n.Common.remove, role: .destructive) { model.perform(.remove(device: device.id)) }
            Button(L10n.Common.cancel, role: .cancel) {}
        } message: { _ in
            Text(L10n.Settings.DeviceSync.Remove.detail)
        }
    }

    private func deviceRow(_ device: DeviceSyncDevice) -> some View {
        HStack(spacing: 10) {
            DeviceSyncIcon(platform: device.platform, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if device.isLocal { DeviceSyncLocalTag() }
                    if let role = device.roleLabel { DeviceSyncRoleTag(text: role) }
                }
                if let detail = device.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            // Recovering asks about devices by this identifier.
            .help(device.id)
            Spacer(minLength: 8)
            if presentation.preferences.syncUsage {
                Toggle(L10n.Settings.DeviceSync.includeOlderDailyHistory, isOn: Binding(
                    get: { !presentation.preferences.excludedLegacyDevices.contains(device.id) },
                    set: { model.setDevice(device.id, includeLegacyHistory: $0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
            }
            // This Mac's is in its own card, right above.
            if !device.isLocal {
                VStack(alignment: .trailing, spacing: 2) {
                    DeviceSyncStatusLabel(status: device.status, fontSize: 11)
                    if let lastSeen = device.lastSeen {
                        DeviceSyncLastSeen(date: lastSeen, fontSize: 10)
                    }
                }
            }
            if !device.isLocal, device.status != .removed {
                BorderlessIconButton(
                    systemImage: "minus.circle",
                    help: L10n.Settings.DeviceSync.Remove.label(device: device.name)
                ) {
                    removing = device
                    isRemoving = true
                }
                .disabled(!canManageDevices || presentation.operation != nil)
            } else {
                Color.clear.frame(width: 22, height: 22)
            }
        }
        .opacity(device.status == .removed ? 0.6 : 1)
    }

    // MARK: - Folders

    private var foldersCard: some View {
        SettingsSectionCard(title: L10n.Settings.DeviceSync.Folders.title, density: density) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.Settings.DeviceSync.Folders.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(presentation.preferences.excludedDirectories, id: \.self) { path in
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(DeviceSyncText.path(path))
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(path)
                        BorderlessIconButton(
                            systemImage: "minus.circle",
                            help: L10n.Settings.DeviceSync.Folders.remove(folder: DeviceSyncText.path(path))
                        ) {
                            model.setExcludedDirectories(presentation.preferences.excludedDirectories.filter { $0 != path })
                        }
                        Spacer(minLength: 0)
                    }
                }
                Button(L10n.Settings.DeviceSync.Folders.add) { addFolders() }
            }
        }
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = L10n.Settings.DeviceSync.Folders.detail
        panel.prompt = L10n.Settings.DeviceSync.Folders.choose
        guard panel.runModal() == .OK else { return }
        var paths = model.presentation.preferences.excludedDirectories
        for url in panel.urls where !paths.contains(url.path) { paths.append(url.path) }
        model.setExcludedDirectories(paths)
    }

    // MARK: - Leaving

    private var leaveCard: some View {
        SettingsSectionCard(title: L10n.Settings.DeviceSync.Leave.title, density: density) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.Settings.DeviceSync.Leave.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button(L10n.Settings.DeviceSync.Leave.button, role: .destructive) { isLeaving = true }
                        .disabled(presentation.operation != nil && presentation.operation != .syncing)
                    if presentation.operation == .leaving { ProgressView().controlSize(.small) }
                }
            }
        }
        .confirmationDialog(
            L10n.Settings.DeviceSync.Leave.confirmTitle, isPresented: $isLeaving, titleVisibility: .visible
        ) {
            Button(L10n.Settings.DeviceSync.Leave.confirm, role: .destructive) { model.leave() }
            Button(L10n.Common.cancel, role: .cancel) {}
        } message: {
            Text(isLastDevice ? L10n.Settings.DeviceSync.Leave.confirmLast : L10n.Settings.DeviceSync.Leave.confirmDetail)
        }
    }

    /// A group still being finished has no other device yet either.
    private var isLastDevice: Bool {
        if presentation.finishing != nil { return true }
        return model.devices.contains(where: \.isLocal) && !model.devices.contains { !$0.isLocal && $0.status != .removed }
    }

    @ViewBuilder
    private var failureNotice: some View {
        // An error a sheet is showing is the sheet's to explain.
        if sheet == nil, let error = presentation.error {
            DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: error.message())
        }
    }
}

/// The older remote feature, unchanged, folded away unless it is in use.
private struct PreviousRemoteSection: View {
    let density: Theme.Density
    @ObservedObject var service: RemoteProbeService
    var shared: SharedMachinesInput?

    @State private var isExpanded: Bool?

    private var expanded: Bool { isExpanded ?? service.hasConfiguration }

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            Divider().padding(.top, 8)
            Button {
                isExpanded = !expanded
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                    Text(L10n.Settings.DeviceSync.probes)
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
            }
            .buttonStyle(.vibeBar)
            .accessibilityValue(expanded ? L10n.Common.on : L10n.Common.off)
            if expanded { RemoteSettingsSection(density: density, service: service, shared: shared) }
        }
    }
}

// MARK: - Shared pieces

enum DeviceSyncText {
    /// "3 hours ago", and "just now" under a minute or for a clock ahead of
    /// this one.
    static func when(_ date: Date, now: Date) -> String { DeviceSyncWhen.text(date, now: now) }

    static func path(_ path: String) -> String {
        let home = RealHomeDirectory.path
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

struct DeviceSyncIcon: View {
    let platform: DeviceSyncDevice.Platform?
    let size: CGFloat

    private var systemImage: String {
        switch platform {
        case .linux, .other: "server.rack"
        case .windows: "pc"
        case .phone: "iphone"
        case .mac, nil: "desktopcomputer"
        }
    }

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.accentColor.opacity(0.14)))
            .accessibilityHidden(true)
    }
}

struct DeviceSyncLocalTag: View {
    var body: some View {
        DeviceSyncTag(text: L10n.Settings.DeviceSync.thisMac)
    }
}

/// What a device that is not a full member may do: send usage only, or view
/// only. The same chip as "This Mac" beside it.
struct DeviceSyncRoleTag: View {
    let text: String

    var body: some View {
        DeviceSyncTag(text: text)
    }
}

/// The one small chip beside a device's name.
private struct DeviceSyncTag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.07)))
            .fixedSize()
    }
}

struct DeviceSyncLastSeen: View {
    let date: Date
    let fontSize: CGFloat

    var body: some View {
        PageClock(interval: 30) { now in
            Text(L10n.Settings.DeviceSync.lastSeen(when: DeviceSyncText.when(date, now: now)))
                .font(.system(size: fontSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

/// A dot and a word. Only what needs the user is orange: a laptop that is
/// shut is grey.
struct DeviceSyncStatusLabel: View {
    let status: DeviceSyncDevice.Status
    let fontSize: CGFloat
    var showsCapsule = false

    private var color: Color {
        switch status {
        case .upToDate: .green
        case .needsAttention: .orange
        case .catchingUp: .accentColor
        case .asleep, .notSeenLately, .removed, .unheard, .offline, .waiting, .paused: .secondary
        }
    }

    var body: some View {
        if let label = status.label {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(label)
                    .font(.system(size: fontSize, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(status == .upToDate || status == .needsAttention ? color : Color.secondary)
            .padding(.horizontal, showsCapsule ? 8 : 0)
            .padding(.vertical, showsCapsule ? 4 : 0)
            .background { if showsCapsule { Capsule().fill(color.opacity(0.10)) } }
        }
    }
}

/// Something to read, and at most one thing to do about it.
struct DeviceSyncNotice<Action: View>: View {
    let systemImage: String
    let tint: Color
    let title: String
    var detail: String?
    @ViewBuilder var action: () -> Action

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(detail == nil ? .caption : .callout.weight(.medium))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            action()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.10)))
        .accessibilityElement(children: .contain)
    }
}

extension DeviceSyncNotice where Action == EmptyView {
    init(systemImage: String, tint: Color, title: String, detail: String? = nil) {
        self.init(systemImage: systemImage, tint: tint, title: title, detail: detail) { EmptyView() }
    }
}

struct DeviceSyncIssueNotice<Action: View>: View {
    let issue: DeviceSyncIssue
    @ViewBuilder var action: () -> Action

    private var systemImage: String {
        switch issue {
        case .catchingUp: "arrow.down.circle"
        case .relayUnreachable: "wifi.slash"
        case .suspended: "pause.circle"
        case .keysUnreadable: "key.slash"
        case .removed, .identityInUse, .conflict: "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        DeviceSyncNotice(
            systemImage: systemImage,
            tint: issue.needsAttention ? .orange : .secondary,
            title: issue.title,
            detail: issue.detail,
            action: action
        )
    }
}

/// The six digits two people compare, read out one by one.
struct DeviceSyncNumberView: View {
    let number: String
    var size: CGFloat = 48

    var body: some View {
        HStack(spacing: size * 0.35) {
            Text(number.prefix(3))
            Text(number.dropFirst(3))
        }
        .font(.system(size: size, weight: .semibold, design: .rounded).monospacedDigit())
        .tracking(size * 0.06)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(number.map(String.init).joined(separator: " "))
    }
}

/// Copies, and says so for a moment.
struct DeviceSyncCopyButton: View {
    let title: String
    let text: String
    /// Keys and codes: clipboard managers are asked not to keep them.
    var concealed = false

    @State private var copied = false

    var body: some View {
        Button {
            copy()
        } label: {
            Label(copied ? L10n.Common.copied : title, systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private func copy() {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if concealed { item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) }
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.writeObjects([item])
    }
}
