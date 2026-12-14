import SwiftUI
import VibeBarCore

/// The shared instructions file and the agents that read it. The circles on
/// the shared card are the share switches: lit where the agent's file
/// already leads to the shared one — including links the user made, which
/// carry a link badge and are never removed from here.
struct LibraryInstructionsPage: View {
    let density: Theme.Density
    @ObservedObject var model: AgentLibraryManagerModel
    /// The sync group, for AGENTS.md's state across devices.
    var deviceSync: DeviceSyncModel?

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            HStack {
                Spacer()
                if model.isBusy { ProgressView().controlSize(.small) }
                Button(L10n.Common.refresh) { Task { await model.refresh(.instructions); await model.refresh(.blocks) } }
                    .buttonStyle(WorkbenchPillButtonStyle())
            }.disabled(model.isBusy)
            LibraryMessage(message: model.message)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: density.interSectionSpacing) {
                    if let deviceSync { DeviceSyncInstructionsCard(density: density, model: deviceSync) }
                    ForEach(model.instructions.filter { $0.status != .unsupported }) { row in instruction(row) }
                    LibraryBlocksSection(density: density, model: model)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, density.popoverPaddingH).padding(.vertical, density.popoverPaddingV)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .libraryResourceChrome(model: model)
        .sheet(item: $model.blockEditor) { draft in LibraryBlockEditor(draft: draft, model: model) }
        .task {
            model.message = nil
            await model.reconcileOnAppear()
            await model.refresh(.instructions)
            await model.refresh(.blocks)
        }
    }

    private func instruction(_ row: AgentInstructionSummary) -> some View {
        CardShell(density: density) {
            HStack(alignment: .center, spacing: 8) {
                // One file, every agent that reads it: Antigravity reads Gemini CLI's.
                Text(row.isCanonical ? L10n.Workbench.Library.canonical
                     : row.target.map { $0.instructionReaders.map(\.libraryDisplayName).joined(separator: " · ") } ?? row.id)
                    .font(.system(size: density.titleFontSize, weight: .semibold))
                Spacer(minLength: 8)
                if row.isCanonical { shareToggles }
            }
            if !row.path.isEmpty { LibrarySourcePath(title: L10n.Workbench.Skills.Wiring.source, path: row.path) }
            if row.isSymlink, let resolved = row.resolvedPath {
                LibrarySourcePath(title: L10n.Workbench.Library.linkedSource, path: resolved)
            }
            // Antigravity's extra rule files: links to the shared file only.
            ForEach(row.aliases.filter { $0.sharesCanonical || $0.conflict }) { alias in
                LibrarySourcePath(title: alias.target.libraryDisplayName, path: alias.path)
                if alias.conflict {
                    Text(AgentLibraryManagerModel.message(code: AgentLibraryError.sameNameConflict.code))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            LibraryStatusLabel(status: row.status, errorCode: row.errorCode)
            if let target = row.target, !target.instructionCompatReaders.isEmpty {
                Text(L10n.Workbench.Library.Instructions.compatReaders(agents: target.instructionCompatReaders.map(\.libraryDisplayName)
                    .joined(separator: ", "))).font(.caption).foregroundStyle(.secondary)
            }
            if let override = row.overridePath {
                Text(L10n.Workbench.Library.overrideActive(file: override)).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button(L10n.Workbench.Library.editInstructions) { model.editInstruction(row) }
                    .disabled(row.status != .ready && row.status != .missing)
                Spacer()
            }.buttonStyle(WorkbenchPillButtonStyle()).disabled(model.isBusy)
        }
    }

    private var shareToggles: some View {
        let states = model.instructionStates
        let rows = model.instructions
        return LibraryHarnessToggleRow(
            targets: AgentLibraryTarget.allCases.filter { states[$0] != nil },
            resource: "instructions",
            state: { states[$0] ?? .off },
            activeToggle: model.activeToggle,
            failedToggle: model.failedToggle,
            isBusy: model.isBusy,
            detail: { target in
                var lines: [String] = []
                let readers = target.instructionReaders
                if readers.count > 1 {
                    lines.append(L10n.Workbench.Library.availableTo(agents: readers.map(\.libraryDisplayName).joined(separator: ", ")))
                }
                if let row = rows.first(where: { $0.target == target }), row.isSymlink, let resolved = row.resolvedPath {
                    lines.append(L10n.Workbench.Library.linkedSource + ": " + resolved)
                }
                return lines.isEmpty ? nil : lines.joined(separator: "\n")
            },
            action: { model.toggleInstruction($0) },
            menu: { _ in EmptyView() }
        )
    }
}
