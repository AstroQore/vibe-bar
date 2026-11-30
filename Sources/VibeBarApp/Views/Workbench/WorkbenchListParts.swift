import SwiftUI
import VibeBarCore

/// The pieces the Skills and MCP pages draw their lists with, so a skill row
/// and a server row read as the same kind of thing: a leading mark, a name
/// with its tags, quieter lines under it, and the per-agent circles on the
/// right; a hairline between rows; section and group headings in one style.

/// A path as the user thinks of it: the home folder spelled `~`. Display
/// only — every action keeps using the full path.
enum WorkbenchPath {
    static func abbreviated(_ path: String) -> String {
        let home = RealHomeDirectory.path
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

/// The rounded square at the head of a row.
struct WorkbenchListMark: View {
    let systemImage: String
    var tint: Color = .secondary
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(tint.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .stroke(tint.opacity(0.18), lineWidth: 0.6)
            )
            .accessibilityHidden(true)
    }
}

/// A small capsule beside a row's name: a state, a kind, a count.
struct WorkbenchTag: View {
    let title: String
    var tint: Color = .secondary
    var systemImage: String?
    var density: Theme.Density

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: max(8, density.resetCountdownFontSize - 3), weight: .bold))
            }
            Text(title)
                .font(.system(size: max(10, density.resetCountdownFontSize - 2), weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(tint.opacity(0.12)))
        .overlay(Capsule().stroke(tint.opacity(0.32), lineWidth: 0.6))
        .contentShape(Capsule())
        .fixedSize()
    }
}

/// A list's section heading: a title, an optional count or note, and room
/// for trailing controls.
struct WorkbenchListSectionHeader<Trailing: View>: View {
    let title: String
    var detail: String?
    var density: Theme.Density
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: density.subtitleFontSize, weight: .semibold))
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.system(size: max(10, density.resetCountdownFontSize - 1)).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            trailing
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, density.cardSpacing + 4)
        .padding(.bottom, density.cardSpacing / 2)
    }
}

extension WorkbenchListSectionHeader where Trailing == EmptyView {
    init(title: String, detail: String? = nil, density: Theme.Density) {
        self.init(title: title, detail: detail, density: density) { EmptyView() }
    }
}

extension View {
    /// Row chrome shared by every list row on the two pages: a hover wash
    /// and the hairline under the row.
    func workbenchListRow(isHovering: Bool, verticalPadding: CGFloat = 10) -> some View {
        self
            .padding(.horizontal, 6)
            .padding(.vertical, verticalPadding)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.045) : .clear)
            )
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.primary.opacity(0.06))
                    .frame(height: 0.5)
                    .padding(.horizontal, 2)
            }
            .contentShape(Rectangle())
    }

    /// Small neutral toolbar actions use the porcelain hairline; the one
    /// primary action of a page opts into the accent.
    func porcelainToolbarButton(prominent: Bool = false) -> some View {
        modifier(PorcelainToolbarButtonStyle(prominent: prominent))
    }
}

struct PorcelainToolbarButtonStyle: ViewModifier {
    let prominent: Bool

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 11)
            .frame(minHeight: 27)
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(prominent ? Color.accentColor : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(prominent ? Color.accentColor.opacity(0.72) : Color.primary.opacity(0.12), lineWidth: 0.7)
            )
    }
}

/// The label inside a porcelain toolbar button: a glyph (or a spinner while
/// busy) and a title.
struct WorkbenchToolbarLabel: View {
    let systemImage: String
    let title: String
    var busy = false
    let density: Theme.Density

    var body: some View {
        HStack(spacing: 5) {
            if busy {
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 12, height: 12)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: max(9, density.segmentedFontSize - 1), weight: .semibold))
            }
            Text(title)
                .font(.system(size: max(10, density.segmentedFontSize - 1), weight: .semibold))
                .lineLimit(1)
        }
        .frame(minHeight: 28)
    }
}

/// The rounded filter field at the head of a list toolbar.
struct WorkbenchSearchField: View {
    let placeholder: String
    @Binding var text: String
    let clearLabel: String
    let density: Theme.Density
    var width: CGFloat = 250

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: max(10, density.segmentedFontSize - 1), weight: .semibold))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: max(12, density.segmentedFontSize)))
                // A text field draws nothing of its own to say keyboard focus
                // arrived; the system ring comes back for it alone.
                .vibeBarSystemControlFocus()
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.vibeBar)
                .accessibilityLabel(clearLabel)
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 30)
        .frame(width: width)
        .workbenchFieldSurface(cornerRadius: 15)
    }
}

/// One agent's count in a toolbar: its mark and a number, dimmed at zero.
struct WorkbenchAgentCountPill: View {
    let app: SkillAppTarget
    let count: Int
    let density: Theme.Density

    var body: some View {
        HStack(spacing: 4) {
            SkillAppGlyph(app: app, size: density.segmentedFontSize)
            Text(AppLocale.number(count))
                .font(.system(size: max(10, density.segmentedFontSize - 1), weight: .semibold,
                              design: .rounded).monospacedDigit())
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 28)
        .background(Capsule().fill(app.accent.opacity(count == 0 ? 0.05 : 0.14)))
        .overlay(Capsule().stroke(app.accent.opacity(count == 0 ? 0.16 : 0.45), lineWidth: 0.8))
        .opacity(count == 0 ? 0.5 : 1)
        .saturation(count == 0 ? 0.2 : 1)
        .contentShape(Capsule())
    }
}
