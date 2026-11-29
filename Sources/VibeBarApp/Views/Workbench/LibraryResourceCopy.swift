import VibeBarCore

/// English copy for the Library's subagent, command and hook pages, held
/// here until the shared catalogue (`AstroQore/vibe-bar-i18n`) ships these
/// keys and `Package.swift` pins that tag. Each member names the key it
/// becomes; replace the member with the `L10n` call then and delete this
/// file. Kept out of `Scripts/lint_localization.py`'s manifest on purpose:
/// every other Library file stays linted and reaches this copy by name.
enum LibraryResourceCopy {
    /// workbench.library.resources
    static let page = "Agents & commands"
    /// workbench.library.subagents
    static let subagents = "Subagents"
    /// workbench.library.commands
    static let commands = "Slash commands"
    /// workbench.library.hooks
    static let hooks = "Hooks"
    /// workbench.library.newSubagent
    static let newSubagent = "New subagent"
    /// workbench.library.newCommand
    static let newCommand = "New command"
    /// workbench.library.description
    static let description = "Description"
    /// workbench.library.prompt
    static let prompt = "Prompt"
    /// workbench.library.adopt
    static let adopt = "Adopt"
    /// workbench.library.adoptHelp
    static let adoptHelp = "Record this file as a Library definition so it can be shared with other agents. The file is not moved or rewritten."
    /// workbench.library.emptyResources
    static let empty = "Nothing in the Library yet. Create one, or adopt a file an agent already has."
    /// workbench.library.foundInAgents
    static let foundInAgents = "Found in agents"
    /// workbench.library.willNotInclude — "Sharing to {agent} will not include: {fields}"
    static func willNotInclude(agent: String, fields: String) -> String {
        "Sharing to " + agent + " will not include: " + fields
    }
    /// workbench.library.keptFor — "Kept only for {agent}: {fields}"
    static func keptFor(agent: String, fields: String) -> String { "Kept only for " + agent + ": " + fields }
    /// workbench.library.confirmDeleteResource — "Delete {name}? Copies Vibe Bar manages are removed (backed up first); copies you changed stay."
    static func confirmDelete(name: String) -> String {
        "Delete " + name + "? Copies Vibe Bar manages are removed (backed up first); copies you changed stay."
    }
    /// workbench.library.hooksReadOnly
    static let hooksReadOnly = "Hooks run shell commands, so Vibe Bar only lists them. Nothing here is run, changed or shared; credential-like text is hidden."
    /// workbench.library.emptyHooks
    static let emptyHooks = "No hooks found"
    /// workbench.library.unsupportedFolder — "{agent} no longer reads this folder"
    static func unsupportedFolder(agent: String) -> String { agent + " no longer reads this folder" }
    /// workbench.library.notAvailableFor — "Not available for {agents}"
    static func notAvailableFor(agents: String) -> String { "Not available for " + agents }
}
