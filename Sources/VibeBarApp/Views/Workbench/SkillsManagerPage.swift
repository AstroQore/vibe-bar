import SwiftUI
import UniformTypeIdentifiers
import VibeBarCore

/// The Workbench's Skills page.
///
/// Unlike Usage Stats, which is one scrolling column of cards, this page is a
/// fixed toolbar over a list that owns the remaining height: the installed set
/// is routinely a hundred rows on a machine that already uses skills, and a
/// list that scrolls inside its own frame keeps the search field and the
/// action buttons on screen while the user works through it.
struct SkillsManagerPage: View {
    let density: Theme.Density
    @ObservedObject var model: SkillsManagerModel
    /// Read-only plugin skills come from the Library, never the Skills engine.
    var library: AgentLibraryManagerModel?
    /// Read-only skill diagnostics (`SkillDiagnosticsSection`).
    var insights: SessionInsightsController?
    /// The sync group: each skill's state across devices.
    @ObservedObject var deviceSync: DeviceSyncModel

    @State private var showsZipImporter = false
    @State private var toastDismissal: Task<Void, Never>?
    @State private var showingSyncExplainer = false
    /// The bulk change waiting on its confirmation dialog. Planned when the
    /// menu item is picked so the title quotes the count the loop will act
    /// on; the model re-reads the registry before running it.
    @State private var pendingBulk: SkillBulkPlan?
    /// Source groups the user folded away. Per window, never persisted.
    @State private var foldedGroups: Set<String> = []
    /// The banner of offered skills, closed for this window's life.
    @State private var offeredDismissed = false
    @State private var showsOffered = false
    @State private var syncSkill: SkillSyncTarget?

    struct SkillSyncTarget: Identifiable {
        let name: String
        var id: String { name }
    }

    private var skillsSync: Bool {
        deviceSync.presentation.isMember && deviceSync.presentation.preferences.library.skills
    }

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            toolbar
            if skillsSync, !offeredDismissed, !deviceSync.offeredSkills.isEmpty {
                DeviceSyncOfferedSkillsBanner(density: density, count: deviceSync.offeredSkills.count,
                                              review: { showsOffered = true }, dismiss: { offeredDismissed = true })
            }
            if let insights { SkillDiagnosticsSection(density: density, insights: insights, skills: model.skills) }
            skillList
        }
        .padding(.horizontal, density.popoverPaddingH)
        .padding(.vertical, density.popoverPaddingV)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .bottom) { toastBanner }
        .task {
            model.activate()
            await model.monitorFilesystem()
        }
        // What agents load from their own plugins is listed at the foot of
        // the same list, read once per visit like the Library's pages.
        .task { await library?.refresh(.provided) }
        .task {
            // A demo capture of a sync sheet.
            guard let opens = DeviceSyncDemo.opens else { return }
            try? await Task.sleep(for: .milliseconds(900))
            if opens == "offered" { showsOffered = true }
            if opens.hasPrefix("skill:") { syncSkill = SkillSyncTarget(name: String(opens.dropFirst(6))) }
        }
        // The pending list's "Open item": this skill's sync details.
        .onChange(of: deviceSync.focusedSkill, initial: true) { _, name in
            guard let name else { return }
            deviceSync.focusedSkill = nil
            Task { @MainActor in
                // After the Settings sheet that asked has gone.
                try? await Task.sleep(for: .milliseconds(250))
                syncSkill = SkillSyncTarget(name: name)
            }
        }
        .onChange(of: model.toast) { _, newValue in
            toastDismissal?.cancel()
            guard newValue != nil else { return }
            toastDismissal = Task {
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                model.toast = nil
            }
        }
        .fileImporter(
            isPresented: $showsZipImporter,
            allowedContentTypes: [.zip],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                // An archive can hold several skills, and switching all of
                // them on for every agent CLI is not what picking a file
                // asked for — but the harnesses the user marked as the
                // default for new installs are exactly that ask.
                model.installZip(url: url, apps: model.defaultApps)
            case let .failure(error):
                model.toast = error.localizedDescription
            }
        }
        // The sheets are native forms: no initial selection, but the system
        // focus ring the Workbench window switches off comes back for their
        // fields, toggles, and default-styled buttons.
        .sheet(isPresented: $model.isDiscoverSheetPresented, onDismiss: model.discoverSheetDismissed) {
            SkillDiscoverSheet(density: density, model: model)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .sheet(isPresented: $model.isImportSheetPresented) {
            SkillImportSheet(density: density, model: model)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .sheet(isPresented: $model.isBackupsSheetPresented) {
            SkillBackupsSheet(density: density, model: model)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .sheet(isPresented: $model.isTidySheetPresented) {
            SkillTidySheet(density: density, manager: model)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .sheet(item: $model.copiesSheet) { request in
            SkillCopiesSheet(density: density, skillID: request.id, model: model)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .sheet(isPresented: $showsOffered) {
            DeviceSyncOfferedSkillsSheet(model: deviceSync)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .sheet(item: $syncSkill) { target in
            DeviceSyncSkillSheet(name: target.name, model: deviceSync)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        .sheet(item: $model.sharedPreview) { preview in
            SharedSkillPreviewSheet(preview: preview)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
        // An update that would replace local changes — or a copy whose
        // baseline is unknown — waits here. "Copies and Differences…" is the
        // existing diff view of what changed locally.
        .confirmationDialog(
            model.pendingUpdateConfirmation.map(updateConfirmTitle) ?? "",
            isPresented: Binding(
                get: { model.pendingUpdateConfirmation != nil },
                set: { if !$0 { model.pendingUpdateConfirmation = nil } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingUpdateConfirmation
        ) { skill in
            Button(L10n.Workbench.Skills.menuCopiesAndDiff) {
                model.pendingUpdateConfirmation = nil
                model.presentCopies(skill)
            }
            Button(L10n.Workbench.Skills.Update.updateAnyway, role: .destructive) {
                model.updateSkillOverwritingLocalChanges(skill)
            }
            Button(L10n.Common.cancel, role: .cancel) { model.pendingUpdateConfirmation = nil }
        } message: { _ in
            Text(L10n.Workbench.Skills.Update.confirmMessage)
        }
        .confirmationDialog(
            model.pendingUninstall.map(uninstallConfirmTitle) ?? "",
            isPresented: Binding(
                get: { model.pendingUninstall != nil },
                set: { if !$0 { model.pendingUninstall = nil } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingUninstall
        ) { skill in
            Button(
                skill.isLinked ? L10n.Workbench.Skills.unlink : L10n.Workbench.Skills.uninstall,
                role: .destructive
            ) {
                model.pendingUninstall = nil
                model.uninstall(skill)
            }
            Button(L10n.Common.cancel, role: .cancel) { model.pendingUninstall = nil }
        } message: { skill in
            // A row whose folder is gone has nothing to back up, so the
            // usual "backed up first" sentence would not be true of it.
            if skill.isLinked {
                Text(L10n.Workbench.Skills.unlinkConfirmMessage)
            } else if !skill.sharedDirectoryMissing {
                Text(L10n.Workbench.Skills.uninstallConfirmMessage)
            }
        }
        // The one action that reads the linked folder: a second, explicit
        // confirmation after the menu pick.
        .confirmationDialog(
            model.pendingConversion.map { L10n.Workbench.Skills.convertConfirmTitle(skill: $0.name) } ?? "",
            isPresented: Binding(
                get: { model.pendingConversion != nil },
                set: { if !$0 { model.pendingConversion = nil } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingConversion
        ) { skill in
            Button(L10n.Workbench.Skills.convertToCopy) {
                model.pendingConversion = nil
                model.convertToCopy(skill)
            }
            Button(L10n.Common.cancel, role: .cancel) { model.pendingConversion = nil }
        } message: { _ in
            Text(L10n.Workbench.Skills.convertConfirmMessage)
        }
        .confirmationDialog(
            pendingBulk.map(bulkConfirmTitle) ?? "",
            isPresented: Binding(
                get: { pendingBulk != nil },
                set: { if !$0 { pendingBulk = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingBulk
        ) { plan in
            Button(L10n.Workbench.Skills.Bulk.apply) {
                model.startBulk(plan)
                pendingBulk = nil
            }
            Button(L10n.Common.cancel, role: .cancel) { pendingBulk = nil }
        } message: { _ in
            Text(L10n.Workbench.Skills.Bulk.confirmMessage)
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    searchField
                    actionButtons
                }
                .padding(.vertical, 1)
            }
            .scrollIndicators(.never)
            Divider().opacity(0.35)
            appCountRow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .workbenchToolbarSurface()
    }

    private var searchField: some View {
        WorkbenchSearchField(
            placeholder: L10n.Workbench.Skills.filterPlaceholder,
            text: $model.searchText,
            clearLabel: L10n.Workbench.Skills.filterClear,
            density: density
        )
    }

    // The porcelain pill is part of each button's label, not decoration
    // around it: applied outside the Button its 11 pt side padding sat
    // outside the clickable area, so the pill's edges ignored clicks.
    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button {
                model.checkForUpdates()
            } label: {
                buttonLabel(
                    systemImage: "arrow.triangle.2.circlepath",
                    title: model.updatesAvailableCount > 0
                        ? L10n.Workbench.Skills.checkUpdatesCount(count: model.updatesAvailableCount)
                        : L10n.Workbench.Skills.checkUpdates,
                    busy: model.isBusy(SkillsManagerModel.BusyKey.updates)
                )
                .porcelainToolbarButton()
            }
            .buttonStyle(.vibeBar(cornerRadius: 11))
            .disabled(model.isBusy(SkillsManagerModel.BusyKey.updates))
            .help(L10n.Workbench.Skills.Update.checkHelp)

            if model.safeUpdateCount > 0 {
                Button {
                    model.updateAllSafe()
                } label: {
                    buttonLabel(
                        systemImage: "arrow.down.circle",
                        title: L10n.Workbench.Skills.Update.all(count: AppLocale.number(model.safeUpdateCount)),
                        busy: false
                    )
                    .porcelainToolbarButton()
                }
                .buttonStyle(.vibeBar(cornerRadius: 11))
                .disabled(model.isBusy(SkillsManagerModel.BusyKey.updates))
                .help(L10n.Workbench.Skills.Update.allHelp)
            }

            periodicUpdateToggle

            Button {
                showsZipImporter = true
            } label: {
                buttonLabel(
                    systemImage: "doc.zipper",
                    title: L10n.Workbench.Skills.installFromZip,
                    busy: model.isBusy(SkillsManagerModel.BusyKey.zip)
                )
                .porcelainToolbarButton()
            }
            .buttonStyle(.vibeBar(cornerRadius: 11))

            Button {
                model.presentImportSheet()
            } label: {
                buttonLabel(
                    systemImage: "square.and.arrow.down.on.square",
                    title: L10n.Workbench.Skills.importExisting,
                    busy: model.isBusy(SkillsManagerModel.BusyKey.importing)
                )
                .porcelainToolbarButton()
            }
            .buttonStyle(.vibeBar(cornerRadius: 11))

            Button {
                model.isTidySheetPresented = true
            } label: {
                buttonLabel(
                    systemImage: "wand.and.sparkles",
                    title: L10n.Workbench.Skills.Tidy.open,
                    busy: model.isBusy(SkillsManagerModel.BusyKey.tidy)
                )
                .porcelainToolbarButton()
            }
            .buttonStyle(.vibeBar(cornerRadius: 11))
            // Both rewrite the same folders row by row.
            .disabled(isBulkRunning || model.isBusy(SkillsManagerModel.BusyKey.updates))
            .help(L10n.Workbench.Skills.Tidy.openHelp)

            if !model.builtIns.isEmpty {
                builtInToggle
            }

            Button {
                model.presentBackupsSheet()
            } label: {
                buttonLabel(
                    systemImage: "clock.arrow.circlepath",
                    title: L10n.Workbench.Skills.backups,
                    busy: false
                )
                .porcelainToolbarButton()
            }
            .buttonStyle(.vibeBar(cornerRadius: 11))

            Button {
                model.isDiscoverSheetPresented = true
            } label: {
                buttonLabel(
                    systemImage: "sparkle.magnifyingglass",
                    title: L10n.Workbench.Skills.discover,
                    busy: false
                )
                .porcelainToolbarButton(prominent: true)
            }
            .buttonStyle(.vibeBar(cornerRadius: 11))
            .help(L10n.Workbench.Skills.discoverHelp)
        }
    }

    /// The opt-in daily check, styled like the built-in toggle. Writes the
    /// setting on click only.
    private var periodicUpdateToggle: some View {
        Button {
            model.setPeriodicUpdateCheck(!model.periodicUpdateCheck)
        } label: {
            buttonLabel(
                systemImage: model.periodicUpdateCheck ? "checkmark.square" : "square",
                title: L10n.Workbench.Skills.Update.periodic,
                busy: false
            )
            .porcelainToolbarButton()
        }
        .buttonStyle(.vibeBar(cornerRadius: 11))
        .accessibilityAddTraits(model.periodicUpdateCheck ? [.isSelected] : [])
        .help(L10n.Workbench.Skills.Update.periodicHelp)
    }

    private func updateConfirmTitle(_ skill: Skill) -> String {
        if model.updateState(for: skill)?.status == .baselineUnknown {
            return L10n.Workbench.Skills.Update.confirmTitleUnknown(skill: skill.name)
        }
        return L10n.Workbench.Skills.Update.confirmTitle(skill: skill.name)
    }

    /// Only offered when this Mac has built-ins to show, so the toolbar of
    /// someone without any is unchanged. Writes the setting on click only.
    private var builtInToggle: some View {
        Button {
            model.setShowsBuiltIn(!model.showsBuiltIn)
        } label: {
            buttonLabel(
                systemImage: model.showsBuiltIn ? "checkmark.square" : "square",
                title: L10n.Workbench.Skills.filterBuiltIn,
                busy: false
            )
            .porcelainToolbarButton()
        }
        .buttonStyle(.vibeBar(cornerRadius: 11))
        .accessibilityAddTraits(model.showsBuiltIn ? [.isSelected] : [])
    }

    private func buttonLabel(systemImage: String, title: String, busy: Bool) -> some View {
        WorkbenchToolbarLabel(systemImage: systemImage, title: title, busy: busy, density: density)
    }

    /// How many skills each agent CLI can actually use right now — enabled
    /// plus shared-root discoveries, the number that answers "what does this
    /// harness see", with the enabled/coupled split spelled out in the
    /// tooltip. The old pill counted only `.enabled`, so Cursor claimed three
    /// skills while its shared-root scan saw nearly a hundred.
    private var appCountRow: some View {
        HStack(spacing: 6) {
            ForEach(SkillAppTarget.managedHarnesses, id: \.self) { app in
                let count = model.visibleCount(for: app)
                let enabled = model.installedCount(for: app)
                let nativeDisabled = model.nativeDisabledCount(for: app)
                let coupled = model.coupledCount(for: app)
                WorkbenchAgentCountPill(app: app, count: count, density: density)
                .help(appCountHelp(
                    app: app,
                    count: count,
                    enabled: enabled,
                    coupled: coupled,
                    nativeDisabled: nativeDisabled
                ))
                // Right-click only: a left-click `Menu` would restyle the
                // capsule into a pop-up button, and the pill reads as a count
                // first. The tooltip's second line says the menu is there.
                .contextMenu { bulkMenu(for: app) }
                .disabled(isBulkRunning)
                .accessibilityLabel(
                    L10n.Workbench.Skills.appSeesCount(app: app.displayName, count: count)
                )
            }
            Button {
                showingSyncExplainer = true
            } label: {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: max(10, density.segmentedFontSize), weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.vibeBar)
            .help(L10n.Workbench.Skills.syncExplainerHelp)
            .popover(isPresented: $showingSyncExplainer, arrowEdge: .bottom) {
                SkillSyncExplainerPopover(density: density)
                    .vibeBarNoInitialFocus()
            }
            Spacer(minLength: 8)
            Text(countSummary)
                .font(.system(size: max(10, density.resetCountdownFontSize), design: .rounded)
                    .monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }

    private var isBulkRunning: Bool {
        model.isBusy(SkillsManagerModel.BusyKey.bulk)
    }

    /// Kept to labels and one `contains` lookup: the menu is built with the
    /// capsule on every render, so the plans — and even whether the filter
    /// shows anything — are only worked out on a pick.
    @ViewBuilder
    private func bulkMenu(for app: SkillAppTarget) -> some View {
        let name = app.displayName
        Button(L10n.Workbench.Skills.Bulk.enableForShown(app: name)) {
            requestBulk(app: app, direction: .enable)
        }
        Button(L10n.Workbench.Skills.Bulk.disableForShown(app: name)) {
            requestBulk(app: app, direction: .disable)
        }
        Divider()
        Toggle(
            L10n.Workbench.Skills.Bulk.useAsDefault,
            isOn: Binding(
                get: { model.isDefaultApp(app) },
                set: { model.setDefaultApp(app, isOn: $0) }
            )
        )
    }

    /// Rows that cannot be changed still go through the dialog: its title
    /// quotes how many will actually change, so the "failed" count in the
    /// summary is never a surprise. Only a filter whose every row is already
    /// in the requested state is answered straight away.
    private func requestBulk(app: SkillAppTarget, direction: SkillBulkDirection, skills: [Skill]? = nil) {
        let plan = skills.map { model.bulkPlan(app: app, direction: direction, skills: $0) }
            ?? model.bulkPlan(app: app, direction: direction)
        if !plan.needsConfirmation {
            model.toast = L10n.Workbench.Skills.Toast.bulkDone(app: app.displayName, succeeded: 0)
        } else {
            pendingBulk = plan
        }
    }

    private func bulkConfirmTitle(_ plan: SkillBulkPlan) -> String {
        switch plan.direction {
        case .enable:
            L10n.Workbench.Skills.Bulk.confirmEnableTitle(
                app: plan.app.displayName, count: plan.steps.count
            )
        case .disable:
            L10n.Workbench.Skills.Bulk.confirmDisableTitle(
                app: plan.app.displayName, count: plan.steps.count
            )
        }
    }

    private func appCountHelp(
        app: SkillAppTarget,
        count: Int,
        enabled: Int,
        coupled: Int,
        nativeDisabled: Int
    ) -> String {
        var help = L10n.Workbench.Skills.appSeesCount(app: app.displayName, count: count)
        if coupled > 0 {
            // AntiGravity's coupled skills arrive through the Gemini CLI
            // compatibility root, not the shared root it never scans — name
            // the mechanism the harness actually uses. Each variant is one
            // whole clause: a translated sentence cannot be built by dropping
            // a noun phrase into an English frame.
            let clause = app.discoversSharedSkillRoot
                ? L10n.Workbench.Skills.appCountViaSharedRoot(enabled: enabled, coupled: coupled)
                : L10n.Workbench.Skills.appCountViaGeminiRoot(enabled: enabled, coupled: coupled)
            help += " · " + clause
        }
        if nativeDisabled > 0 {
            help += " · " + L10n.Workbench.Skills.appCountNativeDisabled(count: nativeDisabled)
        }
        // Its own line rather than another " · " clause: the count answers
        // "what does this harness see", the second line says what a
        // right-click does about it.
        return [help, L10n.Workbench.Skills.Bulk.defaultHelp].joined(separator: "\n")
    }

    private var countSummary: String {
        guard model.hasLoadedInventory else { return L10n.Status.Indicator.loading }
        let total = model.skills.count + model.discoveredShared.count
        let shown = model.filteredSkills.count + model.filteredSharedDiscoveries.count
        var parts = [
            shown == total
                ? L10n.Workbench.Skills.countTotal(count: total)
                : L10n.Workbench.Skills.countFiltered(shown: shown, total: total)
        ]
        // Each part is a complete count in its own right, listed with the
        // same " · " the app-count tooltips use — not a clause spliced into
        // the other's sentence.
        let modified = model.locallyModifiedCount
        if modified > 0 { parts.append(L10n.Workbench.Skills.modifiedCount(count: modified)) }
        // Only once anything was ever checked, or the user turned the daily
        // check on: a page that never went online stays as it was.
        if model.lastUpdateCheckAt != nil || model.periodicUpdateCheck {
            parts.append(SkillUpdateLabels.lastChecked(model.lastUpdateCheckAt))
        }
        // What the list shows: already empty while the toggle hides them,
        // and narrowed by the search like the installed count.
        let builtIns = model.filteredBuiltIns.count
        if builtIns > 0 { parts.append(L10n.Workbench.Skills.builtInCount(count: builtIns)) }
        return parts.joined(separator: " · ")
    }

    // MARK: - List

    /// One scrolling list for everything the page knows about: installed
    /// skills grouped by where they came from, then what sits in the shared
    /// root unmanaged, the harnesses' built-ins, and last what agents load
    /// from their own plugins — quieter, read-only, in the same flow rather
    /// than a pane of its own.
    @ViewBuilder
    private var skillList: some View {
        // The empty card and the no-match line both depend on the Library's
        // agent-provided skills, which load on their own schedule: read
        // through an observing child so their arrival redraws the decision.
        if let library {
            LibraryProvidedReader(library: library) { provided in
                skillList(provided: provided)
            }
        } else {
            skillList(provided: [])
        }
    }

    @ViewBuilder
    private func skillList(provided: [AgentProvidedItem]) -> some View {
        let list = model.list
        let shownProvided = ProvidedSkillRows.matching(provided, query: model.searchText)
        if !model.hasLoadedInventory && provided.isEmpty {
            ProgressView(L10n.Status.Indicator.loading)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.skills.isEmpty && model.discoveredShared.isEmpty
            && (!model.showsBuiltIn || model.builtIns.isEmpty) && provided.isEmpty {
            emptyCard
        } else {
            // The container answers the scroll view's size question itself,
            // so the lazy stack is never asked to measure every row.
            LazyScrollContainer {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if list.isEmpty, shownProvided.isEmpty, !model.searchText.isEmpty {
                            Text(L10n.Workbench.Skills.noMatch(query: model.searchText))
                                .font(.system(size: density.subtitleFontSize))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                        ForEach(list.groups) { group in
                            groupSection(group)
                        }
                        if !list.discovered.isEmpty {
                            WorkbenchListSectionHeader(
                                title: L10n.Workbench.Library.discovered,
                                detail: AppLocale.number(list.discovered.count),
                                density: density
                            )
                            ForEach(list.discovered) { entry in
                                SharedSkillDiscoveryRow(
                                    entry: entry,
                                    density: density,
                                    isBusy: model.isBusy(SkillsManagerModel.BusyKey.shared(entry)),
                                    preview: { model.previewSharedSkill(entry) },
                                    onAdoptLink: { model.adoptLink(entry) },
                                    onReconfirm: { model.reconfirmLink(entry) },
                                    onUnlink: { model.unlink(entry) }
                                )
                            }
                        }
                        // Built-ins trail the installed rows: they are the
                        // harnesses' own, read-only, and the list is about the
                        // shared library first.
                        if !list.builtIns.isEmpty {
                            WorkbenchListSectionHeader(
                                title: L10n.Workbench.Skills.builtInCount(count: list.builtIns.count),
                                density: density
                            )
                            ForEach(list.builtIns) { copy in
                                SkillBuiltInRow(
                                    density: density,
                                    copy: copy,
                                    isBusy: model.isBusy(SkillsManagerModel.BusyKey.copy(copy))
                                )
                            }
                        }
                        ProvidedSkillRows(density: density, items: shownProvided)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }
                .scrollIndicators(.automatic)
            }
            .cardSurface(density: density)
            .frame(maxHeight: .infinity)
        }
    }

    /// A source's heading and, unless folded, its rows. A filter opens every
    /// group it matches, so a hit is never hidden behind a fold.
    @ViewBuilder
    private func groupSection(_ group: SkillListGroup) -> some View {
        // Follows the applied (debounced) query, not the live text: opening
        // every group on the first keystroke would mount their unfiltered rows.
        let filtering = !model.appliedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isFolded = !filtering && foldedGroups.contains(group.id)
        SkillGroupHeader(
            density: density,
            group: group,
            isFolded: isFolded,
            isBulkRunning: isBulkRunning,
            toggleFold: {
                if foldedGroups.contains(group.id) { foldedGroups.remove(group.id) } else { foldedGroups.insert(group.id) }
            },
            requestBulk: { app, direction in requestBulk(app: app, direction: direction, skills: group.skills) }
        )
        if !isFolded {
            let syncing = skillsSync
            let entries = deviceSync.skillEntries
            ForEach(group.skills) { skill in
                SkillListRow(
                    density: density,
                    skill: skill,
                    updateState: model.updateState(for: skill),
                    isBusy: model.isBusy(skill: skill),
                    syncEntry: syncing ? entries[skill.directory]
                        ?? DeviceSyncLibraryEntry(item: .skill(skill.directory), source: nil, excluded: false, names: [:]) : nil,
                    actions: rowActions(for: skill)
                )
                .equatable()
            }
        }
    }

    private func rowActions(for skill: Skill) -> SkillRowActions {
        let model = model
        return SkillRowActions(
            setActivation: { model.setActivation(skill: skill, app: $0, action: $1) },
            update: { model.updateSkill(skill) },
            acceptLocalChanges: { model.acceptLocalChanges(skill) },
            requestUninstall: { model.pendingUninstall = skill },
            showCopies: { model.presentCopies(skill) },
            reconfirmSource: { model.reconfirmLink(skill) },
            requestConversion: { model.pendingConversion = skill },
            showSync: { syncSkill = SkillSyncTarget(name: skill.directory) }
        )
    }

    private func uninstallConfirmTitle(_ skill: Skill) -> String {
        skill.isLinked
            ? L10n.Workbench.Skills.unlinkConfirmTitle(skill: skill.name)
            : L10n.Workbench.Skills.uninstallConfirmTitle(skill: skill.name)
    }

    private var emptyCard: some View {
        CardShell(density: density, alignment: .center) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text(L10n.Workbench.Skills.Empty.headline)
                .font(.system(size: density.titleFontSize, weight: .semibold))
            Text(L10n.Workbench.Skills.Empty.body)
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            HStack(spacing: 10) {
                Button(L10n.Workbench.Skills.importExisting) { model.presentImportSheet() }
                    .buttonStyle(WorkbenchPillButtonStyle())
                Button(L10n.Workbench.Skills.discover) { model.isDiscoverSheetPresented = true }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Toast

    @ViewBuilder
    private var toastBanner: some View {
        if let toast = model.toast {
            HStack(spacing: 8) {
                Text(toast)
                    .font(.system(size: density.subtitleFontSize))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    model.toast = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: density.subtitleFontSize - 2, weight: .semibold))
                }
                .buttonStyle(.vibeBar)
                .accessibilityLabel(L10n.Common.dismiss)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 520)
            .workbenchOverlaySurface(
                in: RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
            )
            .padding(.bottom, density.popoverPaddingV)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
