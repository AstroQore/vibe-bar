import AppKit
import SwiftUI
import VibeBarCore

// Device sync on the Library pages: skills offered by other devices, one
// skill's sync state and choices, and AGENTS.md's state and section-by-section
// conflict resolution. Text from other devices is laid out verbatim, bounded,
// and never as Markdown (`DeviceSyncRemoteText`).

/// "3 skills available from your other devices", above the Skills list.
/// Installs nothing by itself; hidden for the window's life by its ×.
struct DeviceSyncOfferedSkillsBanner: View {
    let density: Theme.Density
    let count: Int
    let review: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.Settings.DeviceSync.Library.Offered.title(count: count))
                    .font(.system(size: density.subtitleFontSize + 1, weight: .semibold))
                Text(L10n.Settings.DeviceSync.Library.Offered.detail)
                    .font(.system(size: density.subtitleFontSize - 0.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(L10n.Settings.DeviceSync.Library.Offered.review, action: review)
                .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
            BorderlessIconButton(systemImage: "xmark", help: L10n.Common.dismiss, action: dismiss)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
            .fill(Color.accentColor.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
            .stroke(Color.accentColor.opacity(0.25), lineWidth: 0.6))
        .accessibilityElement(children: .contain)
    }
}

/// Every skill another device offers, each installed only by name.
struct DeviceSyncOfferedSkillsSheet: View {
    @ObservedObject var model: DeviceSyncModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.Settings.DeviceSync.Library.Offered.title(count: model.offeredSkills.count))
                .font(.headline)
            Text(L10n.Settings.DeviceSync.Library.Offered.sheetDetail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(model.offeredSkills) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: "puzzlepiece.extension")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: DeviceSyncActivityRow.itemName(entry.item))
                                    .font(.callout.weight(.medium))
                                if let device = entry.deviceName {
                                    Text(L10n.Settings.DeviceSync.fromDevice(device: device))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            if model.libraryBusy == entry.item {
                                ProgressView().controlSize(.small)
                            }
                            Button(DeviceSyncLibraryChoice.notNow.title) { model.decide(entry, .notNow) }
                                .disabled(model.libraryBusy != nil)
                            Button(DeviceSyncLibraryChoice.install.title) { model.decide(entry, .install) }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.libraryBusy != nil)
                        }
                        .padding(.vertical, 8)
                        Divider().opacity(0.5)
                    }
                    if model.offeredSkills.isEmpty {
                        Text(L10n.Settings.DeviceSync.Library.Offered.none)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    }
                }
            }
            .frame(minHeight: 120, maxHeight: 320)
            if let failure = model.libraryFailure {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: failure.message)
            }
            HStack {
                Spacer()
                Button(L10n.Common.done) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// One skill's sync state, where its other version comes from, what
/// differs, and the choices.
struct DeviceSyncSkillSheet: View {
    let name: String
    @ObservedObject var model: DeviceSyncModel
    @Environment(\.dismiss) private var dismiss

    private var entry: DeviceSyncLibraryEntry {
        model.skillEntries[name] ?? DeviceSyncLibraryEntry(item: .skill(name), source: nil, excluded: false, names: [:])
    }

    var body: some View {
        let entry = entry
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(verbatim: name)
                    .font(.headline)
                    .lineLimit(1)
                DeviceSyncStateChip(label: entry.chip.label, tone: entry.chip.tone)
            }
            Text(explanation(entry))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let note = entry.notice?.explanation {
                // Why it stays here: a note, not something to fix.
                Label(note, systemImage: "link")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let files = entry.candidate?.files, entry.chip.isPending, !entry.choices.contains(.removeLocal) {
                DeviceSyncFileDiffList(files: files, summary: entry.fileSummary)
            }
            if case let .problem(error) = entry.chip {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: error.message)
            }
            if let failure = model.libraryFailure {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: failure.message)
            }
            HStack(spacing: 8) {
                Button(L10n.Common.done) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if model.libraryBusy != nil { ProgressView().controlSize(.small) }
                Spacer()
                // Keep removal choices in the same order as the pending list.
                ForEach(entry.choices.contains(.removeLocal) ? entry.choices : Array(entry.choices.reversed()), id: \.self) { choice in
                    if choice == entry.choices.first {
                        Button(choice.title) { model.decide(entry, choice) }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.libraryBusy != nil)
                    } else {
                        Button(choice.title) { model.decide(entry, choice) }
                            .disabled(model.libraryBusy != nil)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private func explanation(_ entry: DeviceSyncLibraryEntry) -> String {
        let device = entry.deviceName ?? ""
        switch entry.chip {
        case .inSync: return L10n.Settings.DeviceSync.Library.Explain.inSync
        case .shared: return L10n.Settings.DeviceSync.Library.Explain.shared
        case .newerHere: return L10n.Settings.DeviceSync.Library.Explain.newerHere
        case .update: return L10n.Settings.DeviceSync.Library.Explain.update(device: device)
        case .conflict: return entry.conflictExplanation ?? entry.chip.label
        case .onlyOn: return L10n.Settings.DeviceSync.Library.Explain.onlyOn(device: device)
        case let .removedOn(remover): return L10n.Settings.DeviceSync.Attention.Problem.removed(devices: remover)
        case .kept: return L10n.Settings.DeviceSync.Library.Explain.kept
        case .notSynced: return L10n.Settings.DeviceSync.Library.Explain.notSynced
        case .problem: return L10n.Settings.DeviceSync.Library.Explain.problem
        }
    }
}

/// Which files differ in another device's version.
struct DeviceSyncFileDiffList: View {
    let files: DeviceSyncLibraryFileDiff
    let summary: String?

    private static let shown = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let summary {
                Text(summary)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            let lines = files.added.map { ("plus", Color.green, $0) } + files.modified.map { ("pencil", Color.accentColor, $0) }
                + files.removed.map { ("minus", Color.red, $0) }
            ForEach(Array(lines.prefix(Self.shown).enumerated()), id: \.offset) { _, line in
                HStack(spacing: 6) {
                    Image(systemName: line.0)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(line.1)
                        .frame(width: 12)
                    Text(verbatim: DeviceSyncRemoteText.plain(line.2, limit: 200))
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if lines.count > Self.shown {
                Text(L10n.Settings.DeviceSync.Library.Files.more(count: lines.count - Self.shown))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}

// MARK: - AGENTS.md

/// AGENTS.md's sync state on the Instructions page: the state, how to keep a
/// block on this Mac, and the way through a conflict.
struct DeviceSyncInstructionsCard: View {
    let density: Theme.Density
    @ObservedObject var model: DeviceSyncModel

    @State private var resolving = false
    /// The version under review; `nil` takes the leading one.
    @State private var reviewing: DeviceSyncLibrarySelection?
    @State private var showsMarker = false

    private static let marker = "<!-- vibebar:local-only -->\n\n<!-- /vibebar:local-only -->"

    var body: some View {
        if model.presentation.isMember, model.presentation.preferences.library.instructions {
            CardShell(density: density) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.secondary)
                    Text(L10n.Settings.DeviceSync.Library.Instructions.title)
                        .font(.system(size: density.titleFontSize, weight: .semibold))
                    if let entry = model.instructionsEntry {
                        DeviceSyncStateChip(label: entry.chip.label, tone: entry.chip.tone, fontSize: 10.5)
                    } else {
                        DeviceSyncStateChip(label: DeviceSyncLibraryChip.shared.label, tone: .good, fontSize: 10.5)
                    }
                    Spacer(minLength: 8)
                    actions
                }
                Text(L10n.Settings.DeviceSync.Library.Instructions.detail)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(isExpanded: $showsMarker) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.Settings.DeviceSync.Library.Instructions.markerHow)
                            .font(.system(size: density.subtitleFontSize - 0.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(alignment: .top) {
                            Text(verbatim: Self.marker)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                            DeviceSyncCopyButton(title: L10n.Common.copy, text: Self.marker)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text(L10n.Settings.DeviceSync.Library.Instructions.markerTitle)
                        .font(.system(size: density.subtitleFontSize, weight: .medium))
                }
                if let failure = model.libraryFailure {
                    DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: failure.message)
                }
            }
            .task {
                // A demo capture of the conflict sheet.
                guard DeviceSyncDemo.opens == "resolve" else { return }
                try? await Task.sleep(for: .milliseconds(900))
                resolving = true
            }
            // The pending list's "Open item" or "Resolve…": this version's
            // section review, once the Settings sheet that asked has gone.
            .onChange(of: model.focusedInstructions, initial: true) { _, selection in
                guard let selection else { return }
                model.focusedInstructions = nil
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    reviewing = selection
                    resolving = true
                }
            }
            .sheet(isPresented: $resolving, onDismiss: { reviewing = nil }) {
                if let entry = model.instructionsEntry, let candidate = candidate(entry) {
                    DeviceSyncSectionResolver(entry: entry, candidate: candidate, model: model)
                        .vibeBarNoInitialFocus()
                        .vibeBarSystemControlFocus()
                }
            }
        }
    }

    /// The version chosen for review, else the entry's leading one.
    private func candidate(_ entry: DeviceSyncLibraryEntry) -> DeviceSyncLibraryCandidate? {
        guard let reviewing else { return entry.candidate }
        let item = model.presentation.library.scopes[.instructions]?.items.first { $0.id == .instructions }
        return item?.candidates.first { $0.selection == reviewing } ?? entry.candidate
    }

    @ViewBuilder
    private var actions: some View {
        if let entry = model.instructionsEntry {
            switch entry.chip {
            case .conflict:
                Button(L10n.Settings.DeviceSync.Library.Instructions.resolve) { resolving = true }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
            case .update, .onlyOn, .kept:
                Button(DeviceSyncLibraryChoice.useTheirs.title) { model.decide(entry, .useTheirs) }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                    .disabled(model.libraryBusy != nil)
                if entry.choices.contains(.keepMine) {
                    Button(DeviceSyncLibraryChoice.keepMine.title) { model.decide(entry, .keepMine) }
                        .buttonStyle(WorkbenchPillButtonStyle())
                        .disabled(model.libraryBusy != nil)
                }
            default:
                EmptyView()
            }
        }
        if let last = model.activityRows.first(where: { $0.item == .instructions && $0.canUndo }) {
            Button(L10n.Workbench.Skills.Tidy.undo) { model.runLibrary(.undo(last.id), item: .instructions) }
                .buttonStyle(WorkbenchPillButtonStyle())
                .disabled(model.libraryBusy != nil)
                .help(last.detail)
        }
    }
}

/// A conflict in AGENTS.md, one section at a time: this Mac's text or the
/// other device's, and what the file will hold.
struct DeviceSyncSectionResolver: View {
    let entry: DeviceSyncLibraryEntry
    let candidate: DeviceSyncLibraryCandidate
    @ObservedObject var model: DeviceSyncModel
    @Environment(\.dismiss) private var dismiss

    @State private var resolution: DeviceSyncSectionResolution

    init(entry: DeviceSyncLibraryEntry, candidate: DeviceSyncLibraryCandidate, model: DeviceSyncModel) {
        self.entry = entry
        self.candidate = candidate
        self.model = model
        _resolution = State(initialValue: DeviceSyncSectionResolution(conflicts: candidate.sections,
                                                                      choices: candidate.sectionChoices))
    }

    private var device: String {
        let id = candidate.selection.deviceID
        return model.devices.first(where: { $0.id == id })?.name
            ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(id.prefix(4)).uppercased())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.Settings.DeviceSync.Library.Instructions.resolveTitle)
                .font(.headline)
            Text(entry.unrelatedDeviceIDs.contains(candidate.selection.deviceID)
                 ? L10n.Settings.DeviceSync.Library.Instructions.resolveUnrelatedDetail(device: device)
                 : L10n.Settings.DeviceSync.Library.Instructions.resolveDetail(device: device))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(resolution.conflicts) { conflict in
                        section(conflict)
                    }
                }
            }
            .frame(minHeight: 260, maxHeight: 460)
            if let failure = model.libraryFailure {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: failure.message)
            }
            HStack(spacing: 8) {
                Text(resolution.isComplete ? L10n.Settings.DeviceSync.Library.Instructions.ready
                     : L10n.Settings.DeviceSync.Library.Instructions.remaining(count: resolution.remaining))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.libraryBusy != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.Common.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.Settings.DeviceSync.Library.Instructions.apply) {
                    model.runLibrary(.resolveInstructions(candidate.selection, expectedLocalHash: entry.localHash,
                                                          choices: resolution.choices), item: .instructions)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!resolution.isComplete || model.libraryBusy != nil)
            }
        }
        .padding(20)
        .frame(width: 720)
    }

    private func section(_ conflict: DeviceSyncLibrarySectionConflict) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: resolution.title(conflict))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Picker(resolution.title(conflict), selection: Binding(
                    get: { resolution.choices[conflict.id] },
                    set: { resolution.choices[conflict.id] = $0 }
                )) {
                    Text(L10n.Settings.DeviceSync.thisMac).tag(DeviceSyncLibrarySectionChoice?.some(.local))
                    Text(verbatim: device)
                        .tag(DeviceSyncLibrarySectionChoice?.some(.remote))
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 300)
            }
            HStack(alignment: .top, spacing: 8) {
                sectionText(L10n.Settings.DeviceSync.thisMac, conflict.local,
                            chosen: resolution.choices[conflict.id] == .local)
                sectionText(device, conflict.remote,
                            chosen: resolution.choices[conflict.id] == .remote)
            }
            if let result = resolution.result(conflict) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.Settings.DeviceSync.Library.Instructions.result)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(verbatim: result.map { DeviceSyncRemoteText.plain($0, limit: 4_000) }
                         ?? L10n.Settings.DeviceSync.Library.Instructions.removed)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(result == nil ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.green.opacity(0.07)))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
    }

    private func sectionText(_ title: String, _ text: String?, chosen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(chosen ? Color.accentColor : .secondary)
            Text(verbatim: text.map { DeviceSyncRemoteText.plain($0, limit: 4_000) }
                 ?? L10n.Settings.DeviceSync.Library.Instructions.removed)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(text == nil ? .secondary : .primary)
                .textSelection(.enabled)
                .lineLimit(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6)
                    .stroke(chosen ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.1), lineWidth: chosen ? 1.2 : 0.6))
        }
        .frame(maxWidth: .infinity)
    }
}
