import SwiftUI
import VibeBarCore

/// The Library's own hooks: one card per hook with a circle per agent that
/// can run it. Every state shown here comes from `hookLibraryInventory`,
/// read off the main thread.
struct LibraryHooksSection: View {
    let density: Theme.Density
    @ObservedObject var model: AgentLibraryManagerModel

    var body: some View {
        Text(LibraryResourceCopy.hooksIntro).font(.caption).foregroundStyle(.secondary)
        if let store = model.hookLibrary, store.storeStatus != .ready && store.storeStatus != .missing {
            CardShell(density: density) { LibraryStatusLabel(status: store.storeStatus, errorCode: store.storeErrorCode) }
        }
        let groups = model.hookLibrary?.groups ?? []
        if groups.isEmpty {
            CardShell(density: density) { Text(LibraryResourceCopy.emptyLibraryHooks).foregroundStyle(.secondary) }
        }
        ForEach(groups) { group in card(group) }
    }

    private func card(_ group: AgentHookGroup) -> some View {
        let definition = group.definition
        return CardShell(density: density) {
            HStack(alignment: .center, spacing: 8) {
                Text(definition.name).font(.system(size: density.titleFontSize, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                LibraryHarnessToggleRow(
                    targets: AgentHookFormat.targets,
                    resource: group.id,
                    state: { group.targets[$0]?.share ?? .off },
                    activeToggle: model.activeToggle,
                    failedToggle: model.failedToggle,
                    isBusy: model.isBusy,
                    detail: { target in Self.detail(group.targets[target]) },
                    action: { model.toggleHook(group, target: $0) },
                    menu: { _ in EmptyView() }
                )
            }
            Text(Self.eventLabel(definition.event) + (definition.matcher.map { " · " + $0 } ?? ""))
                .font(.caption.weight(.semibold))
            Text(AgentLibraryService.redactHookText(definition.command))
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
            ForEach(AgentHookFormat.targets, id: \.self) { target in
                if let status = group.targets[target], let note = Self.note(status) {
                    Text(target.libraryDisplayName + ": " + note).font(.caption)
                        .foregroundStyle(status.modified ? .orange : .secondary)
                }
            }
            HStack {
                Button(LibraryResourceCopy.shareAll) { model.planShareAll(group) }
                Button(L10n.Workbench.Library.edit) { model.editHook(group) }
                Button(L10n.Common.delete, role: .destructive) { model.message = nil; model.pendingHookDelete = group }
                Spacer()
            }.buttonStyle(WorkbenchPillButtonStyle()).disabled(model.isBusy)
        }
    }

    static func eventLabel(_ event: AgentHookEvent) -> String {
        switch event {
        case .portable(let portable): LibraryResourceCopy.portableEvent(portable)
        case .native(let target, let name): LibraryResourceCopy.ownEvent(agent: target.libraryDisplayName) + ": " + name
        }
    }

    static func note(_ status: AgentHookTargetStatus) -> String? {
        if status.modified { return LibraryResourceCopy.hookModified }
        if status.outdated { return LibraryResourceCopy.hookOutdated }
        switch status.codexTrust {
        case .awaitingReview?: return LibraryResourceCopy.codexAwaiting
        case .reviewRecorded?: return LibraryResourceCopy.codexRecorded
        case nil: return nil
        }
    }

    static func detail(_ status: AgentHookTargetStatus?) -> String? {
        guard let status else { return nil }
        return ([status.nativeEvent, status.path] + [note(status)]).compactMap { $0 }.joined(separator: "\n")
    }
}

/// Name, event, matcher, command and timeout. Saving stores the definition
/// only; no agent file changes until a share is confirmed.
struct LibraryHookEditor: View {
    let draft: LibraryHookDraft
    @ObservedObject var model: AgentLibraryManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var eventKey: String
    @State private var nativeName: String
    @State private var matcher: String
    @State private var command: String
    @State private var timeout: String

    init(draft: LibraryHookDraft, model: AgentLibraryManagerModel) {
        self.draft = draft; self.model = model
        let definition = draft.definition
        _name = State(initialValue: definition.name)
        _matcher = State(initialValue: definition.matcher ?? "")
        _command = State(initialValue: definition.command)
        _timeout = State(initialValue: definition.timeout.map(String.init) ?? "")
        switch definition.event {
        case .portable(let event):
            _eventKey = State(initialValue: event.rawValue); _nativeName = State(initialValue: "")
        case .native(let target, let event):
            _eventKey = State(initialValue: "native:" + target.rawValue); _nativeName = State(initialValue: event)
        }
    }

    private var nativeTarget: AgentLibraryTarget? {
        eventKey.hasPrefix("native:") ? AgentLibraryTarget(rawValue: String(eventKey.dropFirst(7))) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? LibraryResourceCopy.newHook : draft.definition.name).font(.headline)
            TextField(L10n.Common.name, text: $name).disabled(!draft.isNew)
            Picker(LibraryResourceCopy.hookEvent, selection: $eventKey) {
                ForEach(AgentHookPortableEvent.allCases) { Text(LibraryResourceCopy.portableEvent($0)).tag($0.rawValue) }
                ForEach(AgentHookFormat.targets, id: \.self) { target in
                    Text(LibraryResourceCopy.ownEvent(agent: target.libraryDisplayName)).tag("native:" + target.rawValue)
                }
            }
            if let target = nativeTarget, let format = AgentHookFormat.format(target) {
                Picker(LibraryResourceCopy.nativeEventName, selection: $nativeName) {
                    ForEach(format.nativeEvents, id: \.self) { Text($0).tag($0) }
                }
                TextField(LibraryResourceCopy.hookMatcher, text: $matcher)
                Text(LibraryResourceCopy.hookMatcherHelp).font(.caption).foregroundStyle(.secondary)
            }
            Text(LibraryResourceCopy.hookCommand).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $command).font(.system(.body, design: .monospaced))
                .frame(minHeight: 120).workbenchFieldSurface(cornerRadius: 8)
            TextField(LibraryResourceCopy.hookTimeout, text: $timeout)
            LibraryMessage(message: model.message)
            HStack {
                Spacer()
                Button(L10n.Common.cancel) { dismiss() }.disabled(model.isBusy)
                Button(L10n.Common.save) { model.saveHook(draft, definition: definition) }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true)).disabled(model.isBusy)
            }
        }.textFieldStyle(.roundedBorder).padding(20).frame(minWidth: 620, minHeight: 460)
            .vibeBarNoInitialFocus().vibeBarSystemControlFocus()
            .onChange(of: eventKey) { _, _ in
                if let target = nativeTarget, let format = AgentHookFormat.format(target),
                   !format.nativeEvents.contains(nativeName) { nativeName = format.nativeEvents.first ?? "" }
            }
    }

    private var definition: AgentHookDefinition {
        let event: AgentHookEvent = nativeTarget.map { .native($0, nativeName) }
            ?? .portable(AgentHookPortableEvent(rawValue: eventKey) ?? .turnEnd)
        let trimmed = matcher.trimmingCharacters(in: .whitespaces)
        return .init(name: name.trimmingCharacters(in: .whitespaces), event: event,
                     matcher: nativeTarget == nil || trimmed.isEmpty ? nil : trimmed,
                     command: command, timeout: Int(timeout.trimmingCharacters(in: .whitespaces)))
    }
}

/// The one place a hook is allowed into an agent: the full command, event,
/// matcher and file for every agent, then an explicit Write or Remove.
struct LibraryHookPlanSheet: View {
    let plan: AgentHookPlan
    @ObservedObject var model: AgentLibraryManagerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.isWithdrawal ? LibraryResourceCopy.confirmWithdrawTitle : LibraryResourceCopy.confirmShareTitle)
                .font(.headline)
            Text(LibraryResourceCopy.confirmBody).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(plan.items) { item in row(item) }
                    ForEach(Array(plan.problems.enumerated()), id: \.offset) { _, problem in
                        Text((problem.target?.libraryDisplayName ?? "") + ": " + AgentLibraryManagerModel.message(code: problem.code))
                            .font(.caption).foregroundStyle(.orange)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            LibraryMessage(message: model.message)
            HStack {
                Spacer()
                Button(L10n.Common.cancel) { model.hookPlan = nil; dismiss() }.disabled(model.isBusy)
                Button(plan.isWithdrawal ? LibraryResourceCopy.confirmRemove : LibraryResourceCopy.confirmWrite,
                       role: plan.isWithdrawal ? .destructive : nil) { model.confirmHookPlan(plan) }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                    .disabled(model.isBusy || !plan.items.contains(where: \.acts))
            }
        }.padding(20).frame(minWidth: 640, minHeight: 420)
            .vibeBarNoInitialFocus().vibeBarSystemControlFocus()
    }

    private func row(_ item: AgentHookPlanItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.target.libraryDisplayName + " · " + LibraryResourceCopy.planAction(item.action))
                .font(.subheadline.weight(.semibold))
            LibrarySourcePath(title: LibraryResourceCopy.planFile, path: item.path)
            if item.action == .release {
                Text(LibraryResourceCopy.releaseNote).font(.caption).foregroundStyle(.secondary)
            } else {
                details(item)
            }
        }
    }

    @ViewBuilder
    private func details(_ item: AgentHookPlanItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(LibraryResourceCopy.hookEvent, value: item.nativeEvent).font(.caption)
            LabeledContent(LibraryResourceCopy.hookMatcher, value: item.matcher ?? LibraryResourceCopy.allTools).font(.caption)
            if let timeout = item.timeout {
                LabeledContent(LibraryResourceCopy.hookTimeout, value: String(timeout)).font(.caption)
            }
            // The raw command, exactly what is written: this is the confirmation.
            Text(item.command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading).workbenchFieldSurface(cornerRadius: 6)
            if !item.alsoRunBy.isEmpty {
                Text(LibraryResourceCopy.alsoRunBy(agents: item.alsoRunBy.map(\.libraryDisplayName).joined(separator: ", ")))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if item.needsCodexReview { Text(LibraryResourceCopy.codexReviewNote).font(.caption).foregroundStyle(.orange) }
        }
    }
}
