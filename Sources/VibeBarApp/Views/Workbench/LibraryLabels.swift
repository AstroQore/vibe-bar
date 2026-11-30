import VibeBarCore

/// Picks the catalogue string for a Library hook event or plan action.
/// Every string comes from `L10n`; this only chooses the key.
enum LibraryLabels {
    static func portableEvent(_ event: AgentHookPortableEvent) -> String {
        switch event {
        case .turnEnd: L10n.Workbench.Library.Hook.Event.turnEnd
        case .beforeTool: L10n.Workbench.Library.Hook.Event.beforeTool
        case .afterTool: L10n.Workbench.Library.Hook.Event.afterTool
        case .prompt: L10n.Workbench.Library.Hook.Event.prompt
        case .sessionStart: L10n.Workbench.Library.Hook.Event.sessionStart
        }
    }

    static func planAction(_ action: AgentHookPlanItem.Action) -> String {
        switch action {
        case .add: L10n.Workbench.Library.Hook.Action.add
        case .update: L10n.Workbench.Library.Hook.Action.update
        case .remove: L10n.Common.remove
        case .unchanged: L10n.Workbench.Library.Hook.Action.unchanged
        case .reuse: L10n.Workbench.Library.Hook.Action.reuse
        case .release: L10n.Workbench.Library.Hook.Action.release
        case .reuseRemovingOwn: L10n.Workbench.Library.Hook.Action.reuseRemovingOwn
        }
    }
}
