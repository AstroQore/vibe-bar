import SwiftUI
import VibeBarCore

/// A read-only list of skills or MCP servers an agent loads on its own.
/// No circle, no edit, no adopt: these rows only say what is there.
struct LibraryProvidedSection: View {
    let density: Theme.Density
    let items: [AgentProvidedItem]

    var body: some View {
        Text(L10n.Workbench.Library.Provided.section).font(.system(size: density.titleFontSize, weight: .semibold))
        Text(L10n.Workbench.Library.Provided.intro).font(.caption).foregroundStyle(.secondary)
        if items.isEmpty {
            CardShell(density: density) { Text(L10n.Workbench.Library.Provided.empty).foregroundStyle(.secondary) }
        }
        ForEach(items) { item in
            CardShell(density: density) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.name).font(.system(size: density.titleFontSize, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(.secondary)
                    Text(item.target.libraryDisplayName).font(.caption).foregroundStyle(.secondary)
                    Text(Self.origin(item.origin)).font(.caption).foregroundStyle(.tertiary)
                    if let transport = item.transport { Text(transport.rawValue).font(.caption).foregroundStyle(.tertiary) }
                    if item.enabled == false { Text(L10n.Workbench.Library.Provided.off).font(.caption).foregroundStyle(.orange) }
                    Spacer(minLength: 8)
                }
                if let description = item.description, !description.isEmpty {
                    Text(description).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
                }
                LibrarySourcePath(title: L10n.Workbench.Skills.Wiring.source, path: item.path)
            }
        }
    }

    static func origin(_ origin: AgentProvidedOrigin) -> String {
        switch origin {
        case .builtIn: L10n.Workbench.Library.Provided.builtIn
        case .plugin(let name): L10n.Workbench.Library.Provided.plugin(name: name)
        }
    }
}

/// The Skills page's read-only list of plugin skills, loaded with the
/// Library model so the Skills sync engine never sees them.
struct LibraryProvidedSkillsSection: View {
    let density: Theme.Density
    @ObservedObject var library: AgentLibraryManagerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !library.providedSkills.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: density.cardSpacing) {
                        LibraryProvidedSection(density: density, items: library.providedSkills)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 240)
            }
        }
        .task { await library.refresh(.provided) }
    }
}
