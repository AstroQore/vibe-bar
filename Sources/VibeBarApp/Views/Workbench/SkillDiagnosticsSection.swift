import SwiftUI
import VibeBarCore

/// The Skills page's read-only diagnostics: skills never triggered, skills
/// whose descriptions overlap, descriptions that are too long or never say
/// when to use them, and skills often dropped right after they fire.
///
/// Collapsed by default so the skill list keeps the page's height; the
/// diagnosis runs off the main actor when the section is opened or the
/// button is pressed, never from `body`. Nothing here changes a skill.
struct SkillDiagnosticsSection: View {
    let density: Theme.Density
    @ObservedObject var insights: SessionInsightsController
    let skills: [Skill]
    @State private var isExpanded = false

    var body: some View {
        if insights.settings.skillDiagnosticsEnabled {
            DisclosureGroup(isExpanded: $isExpanded) {
                content
                    .padding(.top, 6)
            } label: {
                HStack(spacing: 6) {
                    Text(L10n.Workbench.Skills.Diagnostics.title)
                        .font(.system(size: 12, weight: .semibold))
                    if case .done = insights.skillScan, !insights.skillFindings.isEmpty {
                        Text("\(Set(insights.skillFindings.map(\.skillID)).count)")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 5)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                    }
                }
            }
            .onChange(of: isExpanded) { _, open in
                if open, insights.skillScan == .idle { insights.runSkillDiagnostics(skills: skills) }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.Workbench.Skills.Diagnostics.intro)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(L10n.Workbench.Skills.Diagnostics.run) { insights.runSkillDiagnostics(skills: skills) }
                    .buttonStyle(.vibeBar)
                    .disabled(insights.skillScan == .running)
            }
            switch insights.skillScan {
            case .idle:
                EmptyView()
            case .running:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L10n.Workbench.Skills.Diagnostics.running).font(.caption).foregroundStyle(.secondary)
                }
            case let .done(scanned, days, coveredSince):
                Text(scanned < SkillDiagnostics.minimumSessionsForUsage
                     ? L10n.Workbench.Skills.Diagnostics.noUsage
                     : coveredSince.map {
                         L10n.Workbench.Skills.Diagnostics.scannedPartial(
                             count: scanned, since: $0.formatted(.dateTime.year().month().day().locale(AppLocale.current))
                         )
                     } ?? L10n.Workbench.Skills.Diagnostics.scanned(count: scanned, days: days))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if scanned >= SkillDiagnostics.minimumSessionsForUsage, days < SkillDiagnostics.minimumWindowDaysForNeverTriggered {
                    Text(L10n.Workbench.Skills.Diagnostics.windowTooShort(days: days))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if insights.skillFindings.isEmpty {
                    Text(L10n.Workbench.Skills.Diagnostics.`none`).font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(insights.skillFindings) { finding in row(finding) }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }
        }
    }

    private func row(_ finding: SkillFinding) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: finding.isUncertain ? "questionmark.circle" : "exclamationmark.circle")
                .foregroundStyle(finding.isUncertain ? Color.secondary : Color.orange)
            Text(finding.skillName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Text((finding.isUncertain ? L10n.Workbench.Sessions.Insights.Status.uncertain + " · " : "") + SessionInsightLabels.finding(finding.kind))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help(finding.source == .model ? L10n.Workbench.Sessions.Insights.Status.byModel : L10n.Workbench.Sessions.Insights.Status.byRules)
    }
}
