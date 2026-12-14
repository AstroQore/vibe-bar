import SwiftUI
import VibeBarCore

/// Everything scattered across the agents' own skills folders, and one button
/// that gathers it into the shared library.
///
/// The sheet is the confirmation: it lists what will happen, item by item,
/// before anything does. Copies that match the shared one, skills the library
/// does not have yet and dead links need no decision and start checked; a
/// copy whose content differs is left alone until the user picks a version.
struct SkillTidySheet: View {
    let density: Theme.Density
    @StateObject private var tidy: SkillTidyModel

    @Environment(\.dismiss) private var dismiss
    @State private var comparing: SkillCopiesRequest?
    @State private var showsIdentical = false

    init(density: Theme.Density, manager: SkillsManagerModel) {
        self.density = density
        _tidy = StateObject(wrappedValue: manager.makeTidyModel())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 760, height: 620)
        .interactiveDismissDisabled(tidy.isWorking)
        .task(id: tidy.loadRevision) { await tidy.load() }
        .sheet(item: $comparing, onDismiss: tidy.reload) { request in
            SkillCopiesSheet(density: density, skillID: request.id, model: tidy.manager)
                .vibeBarNoInitialFocus()
                .vibeBarSystemControlFocus()
        }
    }

    // MARK: - Chrome

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.Workbench.Skills.Tidy.title)
                .font(.system(size: density.titleFontSize, weight: .semibold))
            // What is about to happen; the result speaks for itself.
            if !tidy.isFinished {
                Text(L10n.Workbench.Skills.Tidy.subtitle)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, density.popoverPaddingH)
        .padding(.vertical, 12)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            footerStatus
            Spacer(minLength: 8)
            footerButtons
        }
        // One height for every phase, so the buttons do not move.
        .frame(minHeight: 24)
        .padding(.horizontal, density.popoverPaddingH)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var footerStatus: some View {
        Group {
            switch tidy.phase {
            case let .working(action):
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(action == .apply ? L10n.Workbench.Skills.Tidy.working : L10n.Workbench.Skills.Tidy.undoing)
                }
            case .planning:
                if let draft = tidy.draft, !draft.isEmpty {
                    Text(L10n.Workbench.Skills.Tidy.selectedCount(count: draft.selectedCount))
                        .monospacedDigit()
                }
            case .loading, .loadFailed, .finished:
                EmptyView()
            }
        }
        .font(.system(size: density.subtitleFontSize))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var footerButtons: some View {
        switch tidy.phase {
        case let .finished(report):
            if report.canUndo {
                Button(L10n.Workbench.Skills.Tidy.undo) { tidy.undo(report.batchID) }
                    .buttonStyle(.bordered)
            }
            doneButton
        case .planning where tidy.draft?.isEmpty == true:
            doneButton
        case .loading, .loadFailed, .planning, .working:
            Button(L10n.Common.cancel) { dismiss() }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .disabled(tidy.isWorking)
            Button(L10n.Workbench.Skills.Tidy.apply) { tidy.apply() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canApply)
        }
    }

    private var doneButton: some View {
        Button(L10n.Common.done) { dismiss() }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
    }

    private var canApply: Bool {
        guard case .planning = tidy.phase, let draft = tidy.draft else { return false }
        return draft.selectedCount > 0
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch tidy.phase {
        case let .finished(report):
            SkillTidyResultView(density: density, report: report, draft: tidy.draft)
        case .loadFailed:
            VStack(spacing: 12) {
                previousLine
                message(
                    systemImage: "exclamationmark.triangle",
                    title: L10n.Workbench.Skills.Tidy.loadFailed
                ) {
                    Button(L10n.Common.retry) { tidy.reload() }
                        .buttonStyle(WorkbenchPillButtonStyle())
                }
            }
            .padding(.horizontal, density.popoverPaddingH)
            .padding(.vertical, density.popoverPaddingV)
        case .loading, .planning, .working:
            if let draft = tidy.draft {
                plan(draft)
                    .disabled(tidy.isWorking)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.Workbench.Skills.Tidy.loading)
                        .font(.system(size: density.subtitleFontSize))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func plan(_ draft: SkillTidyDraft) -> some View {
        if draft.isEmpty {
            VStack(spacing: 12) {
                previousLine
                message(
                    systemImage: "checkmark.circle",
                    title: L10n.Workbench.Skills.Tidy.empty,
                    detail: L10n.Workbench.Skills.Tidy.emptyDetail
                ) { EmptyView() }
            }
            .padding(.horizontal, density.popoverPaddingH)
            .padding(.vertical, density.popoverPaddingV)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: density.interSectionSpacing) {
                    previousLine
                    if !draft.identical.isEmpty { identicalSection(draft) }
                    if !draft.conflicts.isEmpty || !draft.contests.isEmpty { differsSection(draft) }
                    if !draft.onlyInApp.isEmpty {
                        listSection(
                            draft, .onlyInApp,
                            title: L10n.Workbench.Skills.Copies.noShared,
                            detail: L10n.Workbench.Skills.Tidy.unsharedDetail
                        )
                    }
                    if !draft.brokenLinks.isEmpty {
                        listSection(
                            draft, .brokenLinks,
                            title: L10n.Workbench.Skills.Tidy.brokenLinks,
                            detail: L10n.Workbench.Skills.Tidy.brokenLinksDetail
                        )
                    }
                }
                .padding(.horizontal, density.popoverPaddingH)
                .padding(.vertical, density.popoverPaddingV)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private func message(
        systemImage: String,
        title: String,
        detail: String? = nil,
        @ViewBuilder action: () -> some View
    ) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: density.titleFontSize, weight: .semibold))
            if let detail {
                Text(detail)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
            }
            action()
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// What went wrong last, then the tidy-up that can still be undone.
    @ViewBuilder
    private var previousLine: some View {
        if let failure = tidy.failure {
            notice(
                systemImage: "exclamationmark.triangle.fill", tint: .orange,
                text: failure.localizedDescription
            ) { EmptyView() }
        }
        if let batch = tidy.previous {
            let when = SkillDateText.recent(batch.createdAt)
            notice(
                systemImage: batch.interrupted ? "exclamationmark.triangle.fill" : "clock.arrow.circlepath",
                tint: batch.interrupted ? .orange : .secondary,
                text: batch.interrupted
                    ? L10n.Workbench.Skills.Tidy.interrupted(when: when)
                    : L10n.Workbench.Skills.Tidy.previous(when: when, count: batch.itemCount)
            ) {
                Button(batch.interrupted ? L10n.Workbench.Skills.Backups.restore : L10n.Workbench.Skills.Tidy.undo) {
                    tidy.undo(batch.id)
                }
                .buttonStyle(WorkbenchPillButtonStyle())
                .disabled(tidy.isWorking)
            }
        }
    }

    private func notice(
        systemImage: String,
        tint: Color,
        text: String,
        @ViewBuilder action: () -> some View
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            action()
        }
        .font(.system(size: density.subtitleFontSize))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(minHeight: 40)
        .workbenchFieldSurface()
    }

    // MARK: - Sections

    private func identicalSection(_ draft: SkillTidyDraft) -> some View {
        CardShell(density: density, spacing: density.cardSpacing) {
            sectionToggle(draft, .identical, title: L10n.Workbench.Skills.Tidy.identical)
            detailText(L10n.Workbench.Skills.Tidy.identicalDetail)
            DisclosureGroup(isExpanded: $showsIdentical) {
                itemList(draft, draft.identical)
                    .padding(.top, 6)
            } label: {
                Text(L10n.Workbench.Skills.Tidy.selectedOf(
                    selected: draft.includedCount(in: .identical), total: draft.identical.count
                ))
                .font(.system(size: density.subtitleFontSize).monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    private func listSection(
        _ draft: SkillTidyDraft,
        _ section: SkillTidyDraft.Section,
        title: String,
        detail: String
    ) -> some View {
        CardShell(density: density, spacing: density.cardSpacing) {
            sectionToggle(draft, section, title: title)
            detailText(detail)
            itemList(draft, draft.items(in: section))
        }
    }

    private func itemList(_ draft: SkillTidyDraft, _ items: [SkillTidyItem]) -> some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                SkillTidyItemRow(
                    density: density,
                    item: item,
                    isOn: Binding(
                        get: { draft.isIncluded(item) },
                        set: { isOn in tidy.edit { $0.setIncluded(isOn, item) } }
                    )
                )
            }
        }
        // Under the section's checkbox, not beside it.
        .padding(.leading, 20)
    }

    /// A checkbox for the whole section, dashed while only part of it is on.
    private func sectionToggle(
        _ draft: SkillTidyDraft,
        _ section: SkillTidyDraft.Section,
        title: String
    ) -> some View {
        let included = draft.includedCount(in: section)
        let total = draft.items(in: section).count
        let set: (Bool) -> Void = { isOn in tidy.edit { $0.setIncluded(isOn, section: section) } }
        return HStack(spacing: 8) {
            // "Any on" and "all on" are enough to show on, off and mixed
            // without a source per row.
            Toggle(
                sources: [
                    Binding(get: { included > 0 }, set: set),
                    Binding(get: { included == total }, set: set),
                ],
                isOn: \.self
            ) {
                Text(title)
                    .font(.system(size: density.bucketTitleFontSize, weight: .semibold))
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 8)
            sectionCount(total)
        }
    }

    private func sectionCount(_ count: Int) -> some View {
        Text(AppLocale.number(count))
            .font(.system(size: max(10, density.resetCountdownFontSize), design: .rounded).monospacedDigit())
            .foregroundStyle(.tertiary)
    }

    private func detailText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: density.subtitleFontSize))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Different content

    private func differsSection(_ draft: SkillTidyDraft) -> some View {
        CardShell(density: density, spacing: density.cardSpacing) {
            HStack(spacing: 8) {
                Text(L10n.Workbench.Skills.Tidy.differs)
                    .font(.system(size: density.bucketTitleFontSize, weight: .semibold))
                Spacer(minLength: 8)
                sectionCount(draft.conflicts.count + draft.contests.count)
            }
            if !draft.conflicts.isEmpty {
                detailText(L10n.Workbench.Skills.Tidy.differsDetail)
                ForEach(draft.conflicts) { item in
                    Divider().opacity(0.5)
                    conflictRow(draft, item)
                }
            }
            if !draft.contests.isEmpty {
                if !draft.conflicts.isEmpty { Divider().opacity(0.5) }
                detailText(L10n.Workbench.Skills.Tidy.contestDetail)
                ForEach(draft.contests) { contest in
                    Divider().opacity(0.5)
                    contestRow(draft, contest)
                }
            }
        }
    }

    private func conflictRow(_ draft: SkillTidyDraft, _ item: SkillTidyItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                rowTitle(item.displayName)
                SkillTidyVersionLine(density: density, app: item.app, changedAt: item.copy?.modifiedAt)
                SkillTidyVersionLine(density: density, app: nil, changedAt: item.shared?.modifiedAt)
            }
            Spacer(minLength: 8)
            if let id = item.sharedSkillID, tidy.comparable.contains(id) {
                Button(L10n.Workbench.Skills.Tidy.compare) { comparing = SkillCopiesRequest(id: id) }
                    .buttonStyle(WorkbenchPillButtonStyle())
            }
            choiceMenu(
                label: [item.displayName, item.app.displayName].joined(separator: ", "),
                selection: Binding(
                    get: { draft.choices[item.id] },
                    set: { choice in tidy.edit { $0.setChoice(choice, for: item) } }
                )
            ) {
                Text(L10n.Workbench.Skills.Tidy.later).tag(SkillTidyChoice?.none)
                Divider()
                Text(L10n.Workbench.Skills.Tidy.useShared).tag(SkillTidyChoice?.some(.useShared))
                Text(L10n.Workbench.Skills.Tidy.useCopy).tag(SkillTidyChoice?.some(.useCopy))
                Text(L10n.Workbench.Skills.Tidy.keepBoth).tag(SkillTidyChoice?.some(.keepBoth))
            }
        }
    }

    private func contestRow(_ draft: SkillTidyDraft, _ contest: SkillTidyDraft.Contest) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                rowTitle(contest.name)
                ForEach(contest.items) { item in
                    SkillTidyVersionLine(density: density, app: item.app, changedAt: item.copy?.modifiedAt)
                }
            }
            Spacer(minLength: 8)
            choiceMenu(
                label: contest.name,
                selection: Binding(
                    get: { draft.winners[contest.id] },
                    set: { app in tidy.edit { $0.setWinner(app, in: contest) } }
                )
            ) {
                Text(L10n.Workbench.Skills.Tidy.later).tag(SkillAppTarget?.none)
                Divider()
                ForEach(contest.items) { item in
                    Text(L10n.Workbench.Skills.Tidy.useApp(app: item.app.displayName))
                        .tag(SkillAppTarget?.some(item.app))
                }
            }
        }
    }

    private func rowTitle(_ name: String) -> some View {
        Text(name)
            .font(.system(size: density.bucketTitleFontSize, weight: .medium))
            .lineLimit(1)
    }

    private func choiceMenu<Value: Hashable>(
        label: String,
        selection: Binding<Value?>,
        @ViewBuilder options: () -> some View
    ) -> some View {
        Picker(L10n.Workbench.Skills.Tidy.choice(skill: label), selection: selection, content: options)
            .pickerStyle(.menu)
            .labelsHidden()
            // One width, so the menus line up whatever each one offers.
            .buttonSizing(.flexible)
            .frame(width: 160)
    }
}

/// One checkable item: the skill, and the agent whose folder it sits in.
private struct SkillTidyItemRow: View {
    let density: Theme.Density
    let item: SkillTidyItem
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: $isOn) {
                Text(item.displayName)
                    .font(.system(size: density.subtitleFontSize))
                    .lineLimit(1)
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel([item.displayName, item.app.displayName].joined(separator: ", "))
            // Where a broken link points; the other rows' folders are real.
            .help(item.brokenLinkTarget ?? "")
            Spacer(minLength: 8)
            SkillTidyAppLabel(density: density, app: item.app)
                .accessibilityHidden(true)
        }
    }
}

private struct SkillTidyAppLabel: View {
    let density: Theme.Density
    let app: SkillAppTarget

    var body: some View {
        HStack(spacing: 5) {
            SkillAppGlyph(app: app, size: 11)
            Text(app.displayName)
                .font(.system(size: max(10, density.resetCountdownFontSize)))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

/// Where one version is and when it last changed; no app means the shared
/// library.
private struct SkillTidyVersionLine: View {
    let density: Theme.Density
    let app: SkillAppTarget?
    let changedAt: Date?

    var body: some View {
        HStack(spacing: 5) {
            Group {
                if let app {
                    SkillAppGlyph(app: app, size: 11)
                } else {
                    Image(systemName: "tray.full")
                        .font(.system(size: 9.5, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 13)
            Text(text)
                .font(.system(size: max(10, density.resetCountdownFontSize)))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
    }

    private var text: String {
        let place = app?.displayName ?? L10n.Workbench.Skills.Tidy.sharedCopy
        guard let changedAt else { return place }
        return L10n.Workbench.Skills.Tidy.versionChanged(place: place, date: SkillDateText.recent(changedAt))
    }
}

/// What a tidy-up or its undo did: how many, and by name what it did not do.
private struct SkillTidyResultView: View {
    let density: Theme.Density
    let report: SkillTidyReport
    /// Only for the skills' names.
    let draft: SkillTidyDraft?

    private var isPartial: Bool { !report.changed.isEmpty || !report.failed.isEmpty }

    var body: some View {
        if isPartial {
            ScrollView {
                VStack(alignment: .leading, spacing: density.interSectionSpacing) {
                    headline
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                    if !report.changed.isEmpty {
                        CardShell(density: density, spacing: density.cardSpacing) {
                            title(L10n.Workbench.Skills.Tidy.skipped)
                            ForEach(report.changed, id: \.self) { row($0, reason: nil) }
                        }
                    }
                    if !report.failed.isEmpty {
                        CardShell(density: density, spacing: density.cardSpacing) {
                            title(L10n.Workbench.Sessions.Step.failed)
                            ForEach(report.failed) { row($0.id, reason: $0.reason) }
                        }
                    }
                }
                .padding(.horizontal, density.popoverPaddingH)
                .padding(.vertical, density.popoverPaddingV)
            }
        } else {
            headline
        }
    }

    private var headline: some View {
        VStack(spacing: 8) {
            Image(systemName: report.doneCount == 0 ? "minus.circle"
                : report.action == .apply ? "checkmark.circle" : "arrow.uturn.backward.circle")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(report.doneCount == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.green))
                .accessibilityHidden(true)
            Text(headlineText)
                .font(.system(size: density.titleFontSize, weight: .semibold))
            if report.canUndo {
                Text(L10n.Workbench.Skills.Tidy.doneDetail)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
    }

    private var headlineText: String {
        guard report.doneCount > 0 else { return L10n.Workbench.Skills.Tidy.nothingChanged }
        return switch report.action {
        case .apply: L10n.Workbench.Skills.Tidy.done(count: report.doneCount)
        case .undo: L10n.Workbench.Skills.Tidy.undone(count: report.doneCount)
        }
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.system(size: density.bucketTitleFontSize, weight: .semibold))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ id: SkillTidyItem.ID, reason: SkillTidyFailure?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                Text(draft?.name(for: id) ?? id.directoryName)
                    .font(.system(size: density.subtitleFontSize))
                    .lineLimit(1)
                Spacer(minLength: 8)
                SkillTidyAppLabel(density: density, app: id.app)
            }
            if let reason {
                Text(reason.localizedDescription)
                    .font(.system(size: max(10, density.resetCountdownFontSize)))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
