import SwiftUI
import VibeBarCore

/// The line above a company card's quota bar: name, when it resets or
/// expires, and the percentage. One size and one scale floor for every
/// provider, on the Overview and the provider page alike.
struct QuotaRowHeader: View {
    let title: String
    let caption: QuotaWindowStart.Caption
    /// `nil` while the allowance is still being learned.
    let percent: String?
    let percentStyle: AnyShapeStyle
    let density: Theme.Density
    /// Moves a caption that does not fit below the title. For a credit, whose
    /// longer name and dated expiry overrun the narrow column of a provider
    /// page.
    var wrapsCaption = false

    var body: some View {
        if wrapsCaption {
            ViewThatFits(in: .horizontal) {
                line(showsCaption: true)
                VStack(alignment: .leading, spacing: 2) {
                    line(showsCaption: false)
                    captionText
                }
            }
        } else {
            line(showsCaption: true)
        }
    }

    private func line(showsCaption: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: density.bucketTitleFontSize, weight: .semibold))
                .lineLimit(1).layoutPriority(2)
            if showsCaption { captionText }
            Spacer(minLength: 6)
            if let percent {
                Text(percent)
                    .font(.system(size: density.bucketPercentFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(percentStyle)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    @ViewBuilder
    private var captionText: some View {
        switch caption {
        case .reset(let status): captionLabel(status.label, help: status.label)
        case .notStarted: captionLabel(L10n.Quota.Window.notStarted, help: L10n.Quota.Window.notStartedHelp)
        case .none: EmptyView()
        }
    }

    private func captionLabel(_ text: String, help: String) -> some View {
        Text(text)
            .font(.system(size: density.resetCountdownFontSize))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.9)
            .layoutPriority(1)
            .help(help)
    }
}
