import AppKit
import SwiftUI
import VibeBarCore

extension SkillAppTarget {
    /// The provider this agent CLI shares a brand mark with, when there is
    /// one. Every visible managed harness has a real provider asset, so the
    /// toggle row never falls back to an empty or unrelated glyph.
    var brandTool: ToolType? { ToolType(rawValue: rawValue) }

    var fallbackSystemImage: String {
        switch self {
        case .hermes: return "cross.case"
        case .opencode: return "chevron.left.forwardslash.chevron.right"
        case .claude, .codex, .gemini, .grok, .antigravity, .cursor, .muse, .mistralVibe:
            return "puzzlepiece.extension"
        }
    }

    var accent: Color {
        brandTool.map(Theme.providerAccent(for:)) ?? .accentColor
    }
}

/// One agent CLI's mark at a given size — brand icon where the app has one,
/// SF Symbol where it does not.
struct SkillAppGlyph: View {
    let app: SkillAppTarget
    var size: CGFloat = 13

    var body: some View {
        if let tool = app.brandTool {
            ToolBrandIconView(tool: tool, size: size)
        } else if app == .hermes, let image = hermesImage {
            Image(nsImage: image)
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(.primary)
                .accessibilityHidden(true)
        } else {
            Image(systemName: app.fallbackSystemImage)
                .font(.system(size: size * 0.92, weight: .semibold))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    /// Official Hermes mark from NousResearch's hermes-agent site:
    /// https://github.com/NousResearch/hermes-agent/blob/main/website/static/img/favicon.svg
    private var hermesImage: NSImage? {
        let filename = "ProviderIcon-hermes.svg"
        let bundled = Bundle.main.url(
            forResource: "ProviderIcon-hermes",
            withExtension: "svg",
            subdirectory: "ProviderIcons"
        )
        let local = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/ProviderIcons/\(filename)")
        guard let url = bundled ?? (FileManager.default.fileExists(atPath: local.path) ? local : nil),
              let image = NSImage(contentsOf: url)
        else { return nil }
        image.size = NSSize(width: size, height: size)
        image.isTemplate = true
        return image
    }
}

/// The circle every harness switch draws — Skills' enable bits and the
/// Library's share toggles — so "lit in this harness's accent" means the
/// same thing on every page. The caller owns the button, the dimming and the
/// badge; this owns only the shape.
struct HarnessToggleCircle<Badge: View>: View {
    let app: SkillAppTarget
    let isOn: Bool
    let isHovered: Bool
    var diameter: CGFloat = 25
    var glyphSize: CGFloat = 13
    @ViewBuilder var badge: Badge

    var body: some View {
        let accent = app.accent
        SkillAppGlyph(app: app, size: glyphSize)
            .frame(width: diameter, height: diameter)
            .background(
                Circle().fill(accent.opacity(isOn ? 0.18 : isHovered ? 0.10 : 0.05))
            )
            .overlay(
                Circle().stroke(accent.opacity(isOn ? 0.6 : isHovered ? 0.42 : 0.20), lineWidth: 0.8)
            )
            .overlay(alignment: .topTrailing) {
                badge.offset(x: 2, y: -2)
            }
    }
}

/// One circular brand button per locally manageable core harness.
///
/// Used both as a live control (an installed skill's enable bits) and as a
/// selection (which apps a pending install should be enabled for) — the two
/// read identically on purpose, because they mean the same thing.
struct SkillAppToggleRow: View {
    let state: (SkillAppTarget) -> SkillActivationState
    let isProjected: (SkillAppTarget) -> Bool
    let action: (SkillAppTarget, SkillActivationAction) -> Void
    let showsNativeActions: Bool
    var diameter: CGFloat
    var glyphSize: CGFloat
    var spacing: CGFloat
    /// A whole-sentence tooltip for the selection form, where a circle means
    /// "install into" rather than "currently on". A closure rather than a
    /// suffix: a translated sentence cannot be assembled by appending a noun
    /// phrase to an English frame.
    var helpOverride: ((SkillAppTarget) -> String)?

    @State private var hoveredApp: SkillAppTarget?

    /// Selection-only form used before installation. It remains a binary
    /// choice and does not offer native runtime actions.
    init(
        isOn: @escaping (SkillAppTarget) -> Bool,
        toggle: @escaping (SkillAppTarget) -> Void,
        diameter: CGFloat = 25,
        glyphSize: CGFloat = 13,
        spacing: CGFloat = 4,
        helpOverride: ((SkillAppTarget) -> String)? = nil
    ) {
        self.state = { isOn($0) ? .enabled : .notProjected }
        self.isProjected = isOn
        self.action = { app, _ in toggle(app) }
        self.showsNativeActions = false
        self.diameter = diameter
        self.glyphSize = glyphSize
        self.spacing = spacing
        self.helpOverride = helpOverride
    }

    /// Installed-skill form. It exposes projection and native harness state
    /// as separate choices.
    init(
        state: @escaping (SkillAppTarget) -> SkillActivationState,
        isProjected: @escaping (SkillAppTarget) -> Bool,
        action: @escaping (SkillAppTarget, SkillActivationAction) -> Void,
        diameter: CGFloat = 25,
        glyphSize: CGFloat = 13,
        spacing: CGFloat = 4,
        helpOverride: ((SkillAppTarget) -> String)? = nil
    ) {
        self.state = state
        self.isProjected = isProjected
        self.action = action
        self.showsNativeActions = true
        self.diameter = diameter
        self.glyphSize = glyphSize
        self.spacing = spacing
        self.helpOverride = helpOverride
    }

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(SkillAppTarget.managedHarnesses, id: \.self) { app in
                button(for: app)
            }
        }
    }

    private func button(for app: SkillAppTarget) -> some View {
        let activation = state(app)
        let on = activation == .enabled
        return Button {
            action(app, defaultAction(for: app, state: activation))
        } label: {
            HarnessToggleCircle(
                app: app,
                isOn: on,
                isHovered: hoveredApp == app,
                diameter: diameter,
                glyphSize: glyphSize
            ) {
                stateBadge(activation)
            }
        }
        .buttonStyle(.vibeBar)
        // An off app has to stay readable — the user is picking from these —
        // but must not wear the accent, which is the only signal that says
        // "this skill is live here".
        .opacity(on ? 1 : activation == .notProjected ? 0.62 : 0.82)
        .saturation(on ? 1 : activation == .notProjected ? 0.45 : 0.65)
        .onHover { hovering in hoveredApp = hovering ? app : nil }
        .help(helpText(app: app, state: activation))
        .contextMenu {
            if showsNativeActions {
                Button(L10n.Workbench.Skills.contextEnableIn(app: app.displayName)) {
                    action(app, .enable)
                }
                if app.supportsNativeSkillActivation {
                    Button(
                        L10n.Workbench.Skills.contextDisableKeepProjection(app: app.displayName)
                    ) {
                        action(app, .disableInHarness)
                    }
                }
                Divider()
                Button(L10n.Workbench.Skills.contextRemoveProjection(app: app.displayName)) {
                    action(app, .removeProjection)
                }
                .disabled(!isProjected(app))
            }
        }
        .accessibilityLabel(app.displayName)
        .accessibilityValue(accessibilityValue(activation))
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    private func defaultAction(
        for app: SkillAppTarget,
        state: SkillActivationState
    ) -> SkillActivationAction {
        switch state {
        case .notProjected: return .enable
        case .enabled:
            if app.supportsNativeSkillActivation && showsNativeActions {
                return .disableInHarness
            }
            // A shared-root harness's projection is redundant — deleting it
            // from a plain click would look like an off switch that doesn't
            // work (the skill stays discovered). Route the click to the
            // explanatory no-op and keep removal in the context menu.
            return app.discoversSharedSkillRoot ? .enable : .removeProjection
        case .coupled:
            return app.supportsNativeSkillActivation && showsNativeActions
                ? .disableInHarness
                : .enable
        case .disabledInHarness, .unknown: return .enable
        }
    }

    @ViewBuilder
    private func stateBadge(_ state: SkillActivationState) -> some View {
        switch state {
        case .disabledInHarness:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.orange)
                .background(Circle().fill(.background))
        case .unknown:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.orange)
                .background(Circle().fill(.background))
        case .coupled:
            // Informational, not a warning: the skill *is* available — the
            // harness reads a root Vibe Bar doesn't gate. Orange is reserved
            // for the two states that actually need attention.
            Image(systemName: "link.circle.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .background(Circle().fill(.background))
        case .enabled, .notProjected:
            EmptyView()
        }
    }

    private func accessibilityValue(_ state: SkillActivationState) -> String {
        switch state {
        case .notProjected: L10n.Workbench.Skills.State.notProjected
        case .enabled: L10n.Workbench.Skills.State.enabled
        case .disabledInHarness: L10n.Workbench.Skills.State.disabledInHarness
        case .coupled: L10n.Workbench.Skills.State.coupled
        case .unknown: L10n.Workbench.Skills.State.unknown
        }
    }

    private func helpText(app: SkillAppTarget, state: SkillActivationState) -> String {
        if let helpOverride { return helpOverride(app) }
        let name = app.displayName
        switch state {
        case .notProjected:
            return L10n.Workbench.Skills.ToggleState.notProjected(app: name)
        case .enabled where app.supportsNativeSkillActivation:
            return L10n.Workbench.Skills.ToggleState.enabledNative(app: name)
        case .enabled where app.discoversSharedSkillRoot:
            return L10n.Workbench.Skills.ToggleState.enabledSharedRoot(app: name)
        case .enabled:
            return L10n.Workbench.Skills.ToggleState.enabled(app: name)
        case .disabledInHarness:
            return L10n.Workbench.Skills.ToggleState.disabledInHarness(app: name)
        case .coupled where app.discoversSharedSkillRoot:
            return L10n.Workbench.Skills.ToggleState.coupledSharedRoot(app: name)
        case .coupled:
            return L10n.Workbench.Skills.ToggleState.coupledGemini(app: name)
        case .unknown:
            return L10n.Workbench.Skills.ToggleState.unknown(app: name)
        }
    }
}

/// What a row can ask the page to do. Grouped so the row itself compares by
/// its data alone (`Equatable`): a closure has no equality, and a row that
/// could not be compared was re-rendered on every change anywhere on the
/// page — a toast, a busy key, a keystroke.
struct SkillRowActions {
    var setActivation: (SkillAppTarget, SkillActivationAction) -> Void
    var update: () -> Void
    var acceptLocalChanges: () -> Void
    var requestUninstall: () -> Void
    var showCopies: () -> Void
    var reconfirmSource: () -> Void
    var requestConversion: () -> Void
    /// Opens what device sync knows of this skill.
    var showSync: () -> Void = {}
}

/// One installed skill: a mark, its name and state tags, what it is for,
/// and which agent CLIs see it.
///
/// The source repository is the group heading above the row, so the row
/// no longer repeats it; a linked row names the folder it links to instead.
struct SkillListRow: View, Equatable {
    let density: Theme.Density
    let skill: Skill
    let updateState: SkillUpdateState?
    let isBusy: Bool
    /// Device sync's state of this skill; `nil` while skills do not sync.
    var syncEntry: DeviceSyncLibraryEntry?
    let actions: SkillRowActions
    /// Taken when the page builds the row. Badges, menu items and tooltips
    /// are all localized strings derived in `body`, so a language change
    /// with no data change must still fail the comparison (`LanguageStamp`).
    private let language = LanguageStamp.current

    @State private var isHovering = false
    @State private var showingWiring = false

    static func == (lhs: SkillListRow, rhs: SkillListRow) -> Bool {
        lhs.skill == rhs.skill
            && lhs.updateState == rhs.updateState
            && lhs.isBusy == rhs.isBusy
            && lhs.syncEntry == rhs.syncEntry
            && lhs.density == rhs.density
            && lhs.language == rhs.language
    }

    private var isMissing: Bool { skill.sharedDirectoryMissing }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            mark
            details
            Spacer(minLength: 8)
            HStack(alignment: .center, spacing: 10) {
                SkillAppToggleRow(
                    state: { skill.activationState(for: $0) },
                    isProjected: { skill.isProjected(for: $0) },
                    action: actions.setActivation,
                    helpOverride: nil
                )
                // Nothing is left to switch on a row whose folder is gone;
                // the circles stay, dimmed, so the row still says where it was.
                .disabled(isBusy || isMissing)
                .opacity(isMissing ? 0.45 : 1)
                overflowMenu
            }
        }
        .workbenchListRow(isHovering: isHovering)
        .opacity(isBusy ? 0.55 : 1)
        .overlay(alignment: .trailing) {
            if isBusy {
                ProgressView().controlSize(.small)
            }
        }
        .onHover { isHovering = $0 }
    }

    @ViewBuilder
    private var mark: some View {
        if isMissing {
            WorkbenchListMark(systemImage: "exclamationmark.triangle", tint: .orange)
        } else if skill.isLinked {
            WorkbenchListMark(systemImage: "link", tint: .secondary)
        } else {
            WorkbenchListMark(systemImage: "puzzlepiece.extension", tint: .secondary)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(skill.name)
                    .font(.system(size: max(12, density.bucketTitleFontSize), weight: .semibold))
                    .foregroundStyle(isMissing ? .secondary : .primary)
                    .lineLimit(1)
                    .help(sourceHelp)
                if isMissing {
                    WorkbenchTag(title: L10n.Workbench.Library.missingSkillFile, tint: .orange, density: density)
                        .help(missingLine)
                } else {
                    if skill.sharedDirectoryUnreadable {
                        // Not "missing": the folder may be there, so every
                        // action keeps its rules and uninstall still backs up
                        // first (and refuses when it cannot).
                        WorkbenchTag(title: L10n.Workbench.Library.unreadable, tint: .orange,
                                     systemImage: "exclamationmark.triangle.fill", density: density)
                            .help(L10n.Workbench.Library.Error.ioFailure)
                    }
                    nativeStateBadge
                    if skill.isLocallyModified {
                        modifiedBadge
                    }
                    if let updateState {
                        updateStatusBadge(updateState)
                    }
                    if skill.actionableCopyCount > 0 {
                        copiesBadge
                    }
                    if let syncEntry {
                        Button(action: actions.showSync) {
                            // The usual state is a quiet mark; only what
                            // differs from the other devices is spelled out.
                            if syncEntry.chip == .inSync || syncEntry.chip == .shared {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: max(9, density.resetCountdownFontSize - 2), weight: .semibold))
                                    .foregroundStyle(Color.green.opacity(0.75))
                                    .padding(.horizontal, 3)
                                    .contentShape(Rectangle())
                            } else {
                                WorkbenchTag(title: syncEntry.chip.label, tint: syncEntry.chip.tone.color,
                                             systemImage: "arrow.triangle.2.circlepath", density: density)
                            }
                        }
                        .buttonStyle(.vibeBar(cornerRadius: 8))
                        .help(syncEntry.notice?.explanation ?? L10n.Settings.DeviceSync.Library.chipHelp)
                        .accessibilityLabel(L10n.Settings.DeviceSync.Library.chipAccessibility(state: syncEntry.chip.label))
                    }
                }
            }
            if isMissing {
                Text(missingLine)
                    .font(.system(size: max(10, density.subtitleFontSize)))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let description = skill.description, !description.isEmpty {
                // One line per row keeps a long library scannable; the whole
                // description is the tooltip.
                Text(description)
                    .font(.system(size: max(10, density.subtitleFontSize)))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(description)
            }
            if let receipt = skill.linkReceipt {
                HStack(spacing: 5) {
                    Text(L10n.Workbench.Library.linkedSource).foregroundStyle(.tertiary)
                    Text(WorkbenchPath.abbreviated(receipt.target))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: max(10, density.resetCountdownFontSize - 1)))
                .help(L10n.Workbench.Skills.sourceLinkedHelp(target: receipt.target))
            }
        }
    }

    /// Where the shared folder was, spelled with `~`.
    private var missingLine: String {
        L10n.Workbench.Skills.Wiring.projectionMissing(
            path: WorkbenchPath.abbreviated(SkillAppCatalog.ssotDirectory().appendingPathComponent(skill.directory).path)
        )
    }

    private var sourceHelp: String {
        if skill.isLinked { return L10n.Workbench.Skills.sourceLinked }
        return skill.repoBranch.map { L10n.Workbench.Skills.sourceBranch(branch: $0) }
            ?? L10n.Workbench.Skills.sourceInstalledLocally
    }

    @ViewBuilder
    private var nativeStateBadge: some View {
        let disabled = SkillAppTarget.managedHarnesses.filter {
            skill.activationState(for: $0) == .disabledInHarness
        }
        if !disabled.isEmpty {
            WorkbenchTag(
                title: disabled.map { L10n.Workbench.Skills.Badge.nativeOff(app: $0.displayName) }.joined(separator: " · "),
                tint: .orange,
                density: density
            )
            .help(L10n.Workbench.Skills.Badge.nativeOffHelp)
        } else if SkillAppTarget.managedHarnesses.contains(where: { skill.activationState(for: $0) == .unknown }) {
            WorkbenchTag(title: L10n.Workbench.Skills.Badge.nativeUnknown, tint: .orange, density: density)
                .help(L10n.Workbench.Skills.Badge.nativeUnknownHelp)
        }
        // `.coupled` deliberately gets no tag: it is the *normal* state for
        // every skill Cursor sees. The circle's small link badge and the
        // wiring popover carry it instead.
    }

    /// Orange like the native-off tag: the row is fine to use, but what is
    /// on disk is no longer what Vibe Bar installed. A button: the sheet it
    /// opens shows what changed.
    private var modifiedBadge: some View {
        Button(action: actions.showCopies) {
            WorkbenchTag(title: L10n.Workbench.Skills.Badge.modified, tint: .orange, density: density)
        }
        .buttonStyle(.vibeBar)
        .help(L10n.Workbench.Skills.Badge.modifiedHelp)
    }

    /// The last update check's verdict, read from state the model already
    /// holds — no hashing, no IO. "Up to date" draws nothing.
    @ViewBuilder
    private func updateStatusBadge(_ state: SkillUpdateState) -> some View {
        switch state.status {
        case .updateAvailable:
            Button(action: actions.update) {
                WorkbenchTag(title: L10n.Workbench.Skills.Badge.update, tint: .accentColor,
                             systemImage: "arrow.down", density: density)
            }
            .buttonStyle(.vibeBar)
            .help(L10n.Workbench.Skills.Badge.updateAvailableHelp)
        case .locallyModifiedWithUpdate:
            Button(action: actions.update) {
                WorkbenchTag(title: L10n.Workbench.Skills.Badge.update, tint: .orange,
                             systemImage: "arrow.down", density: density)
            }
            .buttonStyle(.vibeBar)
            .help(L10n.Workbench.Skills.Badge.updateWithLocalChangesHelp)
        case .baselineUnknown:
            Button(action: actions.update) {
                WorkbenchTag(title: L10n.Workbench.Skills.Badge.differsFromUpstream, tint: .orange, density: density)
            }
            .buttonStyle(.vibeBar)
            .help(L10n.Workbench.Skills.Badge.differsFromUpstreamHelp)
        case .upstreamRemoved:
            WorkbenchTag(title: L10n.Workbench.Skills.Badge.upstreamRemoved, density: density)
                .help(L10n.Workbench.Skills.Badge.upstreamRemovedHelp)
        case let .unavailable(reason):
            if case .rateLimited = reason {
                WorkbenchTag(title: L10n.Workbench.Skills.Badge.tryLater, density: density)
                    .help(SkillUpdateLabels.unavailableHelp(reason))
            } else {
                WorkbenchTag(title: L10n.Workbench.Skills.Badge.checkFailed, density: density)
                    .help(SkillUpdateLabels.unavailableHelp(reason))
            }
        case .locallyModified:
            if !skill.isLocallyModified {
                // Edited relative to upstream, but the edit was accepted as
                // the local baseline, so MODIFIED is not showing.
                WorkbenchTag(title: L10n.Workbench.Skills.Badge.modified, tint: .orange, density: density)
                    .help(L10n.Workbench.Skills.Badge.locallyModifiedUpstreamHelp)
            }
        case .upToDate:
            EmptyView()
        }
    }

    /// Only for copies the user has something to decide about: an identical
    /// copy, a harness's built-in and a difference kept on purpose draw none.
    private var copiesBadge: some View {
        Button(action: actions.showCopies) {
            WorkbenchTag(title: L10n.Workbench.Skills.Badge.copiesDiffer(count: skill.actionableCopyCount),
                         tint: .orange, density: density)
        }
        .buttonStyle(.vibeBar)
        .help(L10n.Workbench.Skills.Badge.copiesDifferHelp)
    }

    private var overflowMenu: some View {
        Menu {
            Button(
                L10n.Workbench.Skills.menuWiringDetails,
                systemImage: "point.3.connected.trianglepath.dotted"
            ) {
                showingWiring = true
            }
            if isMissing {
                // Only removal applies: there is no folder to reveal,
                // compare, update or accept.
                Divider()
                Button(L10n.Workbench.Skills.menuUninstall, systemImage: "trash", role: .destructive) {
                    actions.requestUninstall()
                }
            } else {
                Button(L10n.Workbench.Skills.menuCopiesAndDiff, systemImage: "doc.on.doc") {
                    actions.showCopies()
                }
                Button(L10n.Workbench.Skills.menuRevealInFinder, systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([
                        SkillAppCatalog.ssotDirectory()
                            .appendingPathComponent(skill.directory, isDirectory: true)
                    ])
                }
                if let receipt = skill.linkReceipt {
                    Button(L10n.Workbench.Skills.menuRevealSource, systemImage: "arrow.up.forward.square") {
                        NSWorkspace.shared.activateFileViewerSelecting([receipt.resolvedURL])
                    }
                    Divider()
                    Button(L10n.Workbench.Skills.menuReconfirmSource, systemImage: "checkmark.seal") {
                        actions.reconfirmSource()
                    }
                    Button(L10n.Workbench.Skills.menuConvertToCopy, systemImage: "doc.on.doc") {
                        actions.requestConversion()
                    }
                    Divider()
                    Button(L10n.Workbench.Skills.menuUnlink, systemImage: "scissors", role: .destructive) {
                        actions.requestUninstall()
                    }
                } else {
                    Divider()
                    Button(
                        L10n.Workbench.Skills.menuUpdateFromRepository,
                        systemImage: "arrow.down.circle"
                    ) { actions.update() }
                        .disabled(skill.upstreamEligibility != .tracked)
                        .help(skill.upstreamEligibility == .tracked
                            ? L10n.Workbench.Skills.Update.checkHelp
                            : SkillUpdateLabels.notApplicableHelp(skill.upstreamEligibility))
                    Button(
                        L10n.Workbench.Skills.menuAcceptLocalChanges,
                        systemImage: "checkmark.seal"
                    ) { actions.acceptLocalChanges() }
                        .disabled(!skill.isLocallyModified)
                    Divider()
                    Button(L10n.Workbench.Skills.menuUninstall, systemImage: "trash", role: .destructive) {
                        actions.requestUninstall()
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isBusy)
        .accessibilityLabel(L10n.Workbench.Skills.menuMoreActions(skill: skill.name))
        .popover(isPresented: $showingWiring, arrowEdge: .trailing) {
            SkillWiringPopover(skill: skill, density: density)
                .vibeBarNoInitialFocus()
        }
    }
}
