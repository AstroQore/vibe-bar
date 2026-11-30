import SwiftUI
import VibeBarCore

/// Managed blocks across the instruction files: one card per block id,
/// listing every file that holds it and the agents each file reaches.
struct LibraryBlocksSection: View {
    let density: Theme.Density
    @ObservedObject var model: AgentLibraryManagerModel

    var body: some View {
        HStack {
            Text(L10n.Workbench.Library.Block.section).font(.system(size: density.titleFontSize, weight: .semibold))
            Spacer()
            Button(L10n.Workbench.Library.Block.new) { model.beginNewBlock() }
                .buttonStyle(WorkbenchPillButtonStyle()).disabled(model.isBusy)
        }
        Text(L10n.Workbench.Library.Block.intro).font(.caption).foregroundStyle(.secondary)
        ForEach(model.blockFiles.filter(\.hasCorruptMarkers)) { file in
            Text(file.file.libraryDisplayName + ": " + L10n.Workbench.Library.Block.corrupt).font(.caption).foregroundStyle(.orange)
        }
        if model.blockGroups.isEmpty {
            CardShell(density: density) { Text(L10n.Workbench.Library.Block.empty).foregroundStyle(.secondary) }
        }
        ForEach(model.blockGroups, id: \.id) { group in card(id: group.id, files: group.files) }
    }

    private func card(id: String, files: [AgentManagedBlockFile]) -> some View {
        CardShell(density: density) {
            HStack {
                Text(id).font(.system(size: density.titleFontSize, weight: .semibold, design: .monospaced))
                Spacer()
                Button(L10n.Workbench.Library.edit) { model.editBlock(id: id) }
                    .buttonStyle(WorkbenchPillButtonStyle()).disabled(model.isBusy)
            }
            ForEach(files) { file in
                let block = file.blocks.first { $0.blockID == id }
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(file.file.libraryDisplayName).font(.caption.weight(.semibold))
                        if block?.modified == true {
                            Text(L10n.Workbench.Library.Block.modified).font(.caption).foregroundStyle(.orange)
                        } else if block?.owned != true {
                            Text(L10n.Workbench.Library.Block.foreign).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if block?.owned == true {
                            Button(L10n.Workbench.Library.Block.removeFrom(file: file.file.libraryDisplayName), role: .destructive) {
                                model.removeBlock(id: id, from: file)
                            }.buttonStyle(.link).font(.caption).disabled(model.isBusy)
                        }
                    }
                    LibrarySourcePath(title: L10n.Workbench.Skills.Wiring.source, path: file.resolvedPath ?? file.path)
                    if !file.affectedTargets.isEmpty {
                        Text(L10n.Workbench.Library.Block.affects(agents: file.affectedTargets.map(\.libraryDisplayName)
                            .joined(separator: ", "))).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// Block id (new blocks only), content and the files to write it into. Each
/// file names the agents a write there reaches; a linked file says the block
/// lands in the shared source.
struct LibraryBlockEditor: View {
    let draft: LibraryBlockDraft
    @ObservedObject var model: AgentLibraryManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var blockID: String
    @State private var content: String
    @State private var selected: Set<AgentInstructionFile>

    init(draft: LibraryBlockDraft, model: AgentLibraryManagerModel) {
        self.draft = draft; self.model = model
        _blockID = State(initialValue: draft.blockID)
        _content = State(initialValue: draft.content)
        _selected = State(initialValue: Set(draft.current.keys))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? L10n.Workbench.Library.Block.new : draft.blockID).font(.headline)
            TextField(L10n.Workbench.Library.Block.id, text: $blockID).disabled(!draft.isNew)
            Text(L10n.Workbench.Library.Block.idHelp).font(.caption).foregroundStyle(.secondary)
            Text(L10n.Workbench.Library.Block.content).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $content).font(.system(.body, design: .monospaced))
                .frame(minHeight: 180).workbenchFieldSurface(cornerRadius: 8)
            Text(L10n.Workbench.Library.Block.targets).font(.caption.weight(.semibold))
            ForEach(draft.files.filter { !$0.hasCorruptMarkers && ($0.status == .ready || $0.status == .missing) }) { file in
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(file.file.libraryDisplayName, isOn: Binding(
                        get: { selected.contains(file.file) },
                        set: { if $0 { selected.insert(file.file) } else { selected.remove(file.file) } }))
                    if !file.affectedTargets.isEmpty {
                        Text(L10n.Workbench.Library.Block.affects(agents: file.affectedTargets.map(\.libraryDisplayName)
                            .joined(separator: ", "))).font(.caption).foregroundStyle(.secondary)
                    }
                    if let resolved = file.resolvedPath, resolved != file.path {
                        Text(L10n.Workbench.Library.Block.linked).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            LibraryMessage(message: model.message)
            HStack {
                Spacer()
                Button(L10n.Common.cancel) { dismiss() }.disabled(model.isBusy)
                Button(L10n.Common.save) {
                    model.saveBlock(draft, id: blockID.trimmingCharacters(in: .whitespaces), content: content, selected: selected)
                }.buttonStyle(WorkbenchPillButtonStyle(prominent: true)).disabled(model.isBusy)
            }
        }.textFieldStyle(.roundedBorder).padding(20).frame(minWidth: 620, minHeight: 520)
            .vibeBarNoInitialFocus().vibeBarSystemControlFocus()
    }
}
