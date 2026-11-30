import SwiftUI
import VibeBarCore

/// Skills and MCP servers an agent loads on its own are listed at the foot of
/// the Skills and MCP lists (`ProvidedItemRow`): no circle, no edit, no
/// adopt — these rows only say what is there.
enum LibraryProvidedLabels {
    static func origin(_ origin: AgentProvidedOrigin) -> String {
        switch origin {
        case .builtIn: L10n.Workbench.Library.Provided.builtIn
        case .plugin(let name): L10n.Workbench.Library.Provided.plugin(name: name)
        }
    }
}
