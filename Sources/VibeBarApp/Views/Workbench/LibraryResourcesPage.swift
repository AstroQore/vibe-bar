import SwiftUI
import VibeBarCore

/// Subagents, slash commands and hooks kept once in the Library and written
/// into each agent's own files (hooks only after an explicit confirmation),
/// plus a read-only list of the hooks already in the agents' files. Every
/// list is drawn from inventories the model reads off the main thread and
/// groups once per change.
struct LibraryResourcesPage: View {
    let density: Theme.Density
    @ObservedObject var model: AgentLibraryManagerModel
    @State private var section: Section = .subagents

    enum Section: String, CaseIterable, Identifiable {
        case subagents, commands, hooks
        var id: String { rawValue }
        var title: String {
            switch self {
            case .subagents: L10n.Workbench.Library.subagents
            case .commands: L10n.Workbench.Library.commands
            case .hooks: L10n.Workbench.Library.hooks
            }
        }
        var kind: AgentResourceKind? {
            switch self {
            case .subagents: .subagent
            case .commands: .command
            case .hooks: nil
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            HStack {
                Picker(L10n.Workbench.Library.resources, selection: $section) {
                    ForEach(Section.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if model.isBusy { ProgressView().controlSize(.small) }
                if let kind = section.kind {
                    Button(kind == .subagent ? L10n.Workbench.Library.newSubagent : L10n.Workbench.Library.newCommand) {
                        model.beginNewResource(kind)
                    }.buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                } else {
                    Button(L10n.Workbench.Library.Hook.new) { model.beginNewHook() }
                        .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                }
                Button(L10n.Common.refresh) { Task { await refresh() } }
                    .buttonStyle(WorkbenchPillButtonStyle())
            }.disabled(model.isBusy)
            LibraryMessage(message: model.message)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: density.interSectionSpacing) {
                    if let kind = section.kind { resources(kind) } else { hooks }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, density.popoverPaddingH).padding(.vertical, density.popoverPaddingV)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $model.resourceEditor) { draft in LibraryResourceDefinitionEditor(draft: draft, model: model) }
        .sheet(item: $model.hookEditor) { draft in LibraryHookEditor(draft: draft, model: model) }
        .sheet(item: $model.hookPlan) { plan in LibraryHookPlanSheet(plan: plan, model: model) }
        .confirmationDialog(
            model.pendingHookDelete.map { L10n.Workbench.Library.Hook.confirmDelete(name: $0.definition.name) } ?? "",
            isPresented: Binding(get: { model.pendingHookDelete != nil },
                                 set: { if !$0 { model.pendingHookDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let group = model.pendingHookDelete {
                Button(L10n.Common.delete, role: .destructive) { model.deleteHook(group) }
                Button(L10n.Common.cancel, role: .cancel) { model.pendingHookDelete = nil }
            }
        }
        .confirmationDialog(
            model.pendingResourceDelete.map { L10n.Workbench.Library.confirmDeleteResource(name: $0.definition.name) } ?? "",
            isPresented: Binding(get: { model.pendingResourceDelete != nil },
                                 set: { if !$0 { model.pendingResourceDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let group = model.pendingResourceDelete {
                Button(L10n.Common.delete, role: .destructive) { model.deleteResource(group) }
                Button(L10n.Common.cancel, role: .cancel) { model.pendingResourceDelete = nil }
            }
        }
        .task {
            model.message = nil
            await refresh()
        }
    }

    private func refresh() async {
        await model.refresh(.resources)
        await model.refresh(.hookLibrary)
        await model.refresh(.hooks)
    }

    @ViewBuilder
    private func resources(_ kind: AgentResourceKind) -> some View {
        let groups = model.resourceGroups[kind] ?? []
        let found = model.unmanagedResources[kind] ?? []
        if let store = model.resources, store.storeStatus != .ready && store.storeStatus != .missing {
            CardShell(density: density) { LibraryStatusLabel(status: store.storeStatus, errorCode: store.storeErrorCode) }
        }
        if groups.isEmpty {
            CardShell(density: density) { Text(L10n.Workbench.Library.emptyResources).foregroundStyle(.secondary) }
        }
        ForEach(groups) { group in card(group) }
        if !found.isEmpty {
            Text(L10n.Workbench.Library.foundInAgents).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(found) { file in foundCard(file) }
        }
    }

    private func card(_ group: AgentResourceGroup) -> some View {
        let definition = group.definition
        return CardShell(density: density) {
            HStack(alignment: .center, spacing: 8) {
                Text(definition.name).font(.system(size: density.titleFontSize, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                LibraryHarnessToggleRow(
                    targets: definition.kind.targets,
                    resource: group.id,
                    state: { group.states[$0] ?? .off },
                    activeToggle: model.activeToggle,
                    failedToggle: model.failedToggle,
                    isBusy: model.isBusy,
                    detail: { target in
                        var lines: [String] = []
                        if let omitted = group.omittedFields[target], !omitted.isEmpty {
                            lines.append(L10n.Workbench.Library.willNotInclude(agent: target.libraryDisplayName,
                                                                            fields: omitted.joined(separator: ", ")))
                        }
                        if let file = group.files[target] { lines.append(file.path) }
                        return lines.isEmpty ? nil : lines.joined(separator: "\n")
                    },
                    action: { model.toggleResource(group, target: $0) },
                    menu: { _ in EmptyView() }
                )
            }
            if !definition.description.isEmpty {
                Text(definition.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let native = definition.nativeTarget, !definition.nativeFields.isEmpty {
                Text(L10n.Workbench.Library.keptFor(agent: native.libraryDisplayName,
                                                 fields: definition.nativeFields.map(\.key).joined(separator: ", ")))
                    .font(.caption).foregroundStyle(.tertiary)
            }
            let managed = group.managedTargets
            if !managed.isEmpty {
                Text(L10n.Workbench.Library.managed + ": " + managed.map(\.libraryDisplayName).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(L10n.Workbench.Library.edit) { model.editResource(group) }
                Button(L10n.Common.delete, role: .destructive) { model.message = nil; model.pendingResourceDelete = group }
                Spacer()
            }.buttonStyle(WorkbenchPillButtonStyle()).disabled(model.isBusy)
        }
    }

    private func foundCard(_ file: AgentResourceFile) -> some View {
        CardShell(density: density) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(file.name).font(.system(size: density.titleFontSize, weight: .semibold)).lineLimit(1)
                Text(file.target.libraryDisplayName).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if file.isAdoptable {
                    Button(L10n.Workbench.Library.adopt) { model.adoptResource(file) }
                        .buttonStyle(WorkbenchPillButtonStyle()).disabled(model.isBusy)
                        .help(L10n.Workbench.Library.adoptHelp)
                }
            }
            if let description = file.parsed?.description, !description.isEmpty {
                Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            LibrarySourcePath(title: L10n.Workbench.Skills.Wiring.source, path: file.path)
            if file.isReadOnly {
                Text(L10n.Workbench.Library.unsupportedFolder(agent: file.target.libraryDisplayName))
                    .font(.caption).foregroundStyle(.orange)
            } else if file.status != .ready {
                LibraryStatusLabel(status: file.status, errorCode: file.errorCode)
            }
        }
    }

    @ViewBuilder
    private var hooks: some View {
        LibraryHooksSection(density: density, model: model)
        Text(L10n.Workbench.Library.foundInAgents).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        Text(L10n.Workbench.Library.hooksFound).font(.caption).foregroundStyle(.secondary)
        if model.hooks?.entries.isEmpty == true {
            CardShell(density: density) { Text(L10n.Workbench.Library.emptyHooks).foregroundStyle(.secondary) }
        }
        ForEach(model.hooks?.sources ?? []) { source in
            CardShell(density: density) {
                Text(source.target.libraryDisplayName).font(.system(size: density.titleFontSize, weight: .semibold))
                LibrarySourcePath(title: L10n.Workbench.Skills.Wiring.source, path: source.path)
                LibraryStatusLabel(status: source.status, errorCode: source.errorCode)
                ForEach(model.hookEntries[source.path] ?? []) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(([entry.event, entry.matcher, entry.handlerType].compactMap { $0 }
                              + (entry.timeout.map {
                                [Duration.seconds($0).formatted(.units(width: .narrow).locale(AppLocale.current))]
                              } ?? [])).joined(separator: " · "))
                            .font(.caption.weight(.semibold))
                        if !entry.summary.isEmpty {
                            Text(entry.summary).font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary).textSelection(.enabled).lineLimit(3)
                        }
                    }
                }
            }
        }
    }
}

/// Name (new definitions only), description and prompt. Native fields from
/// an adopted file are shown, not edited.
struct LibraryResourceDefinitionEditor: View {
    let draft: LibraryResourceDraft
    @ObservedObject var model: AgentLibraryManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var definition: AgentResourceDefinition

    init(draft: LibraryResourceDraft, model: AgentLibraryManagerModel) {
        self.draft = draft; self.model = model
        _definition = State(initialValue: draft.definition)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? (draft.definition.kind == .subagent ? L10n.Workbench.Library.newSubagent : L10n.Workbench.Library.newCommand)
                 : draft.definition.name).font(.headline)
            TextField(L10n.Common.name, text: $definition.name).disabled(!draft.isNew)
            TextField(L10n.Workbench.Library.description, text: $definition.description, axis: .vertical).lineLimit(1...4)
            Text(L10n.Workbench.Library.prompt).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $definition.body).font(.system(.body, design: .monospaced))
                .frame(minHeight: 300).workbenchFieldSurface(cornerRadius: 8)
            if let native = draft.definition.nativeTarget, !draft.definition.nativeFields.isEmpty {
                Text(L10n.Workbench.Library.keptFor(agent: native.libraryDisplayName,
                                                 fields: draft.definition.nativeFields.map(\.key).joined(separator: ", ")))
                    .font(.caption).foregroundStyle(.secondary)
            }
            LibraryMessage(message: model.message)
            HStack {
                Spacer()
                Button(L10n.Common.cancel) { dismiss() }.disabled(model.isBusy)
                Button(L10n.Common.save) { model.saveResource(draft, definition: definition) }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true)).disabled(model.isBusy)
            }
        }.textFieldStyle(.roundedBorder).padding(20).frame(minWidth: 720, minHeight: 520)
            .vibeBarNoInitialFocus().vibeBarSystemControlFocus()
    }
}
