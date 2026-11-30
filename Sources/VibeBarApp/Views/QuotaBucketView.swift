import SwiftUI
import VibeBarCore

struct QuotaBucketView: View {
    let bucket: QuotaBucket
    let mode: DisplayMode
    let now: Date

    var body: some View {
        let percent = bucket.displayPercent(mode)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(QuotaGroupLabelLocalizer.displayComposed(bucket.title))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(L10n.Common.percent(value: Int(percent.rounded())))
                    .font(.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Theme.barColor(percent: percent, mode: mode))
            }
            QuotaBarShape(percent: percent, mode: mode, height: 12)
            HStack {
                if bucket.notStarted {
                    Text(L10n.Quota.Window.notStarted)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if let s = ResetCountdownFormatter.stringWithAbsoluteTime(from: bucket.countdownResetAt, now: now) {
                    Text(L10n.Quota.Reset.`in`(when: s))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text(L10n.Quota.Bucket.noResetInfo)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Text(modeCaption(mode))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func modeCaption(_ mode: DisplayMode) -> String {
        switch mode {
        case .remaining: return L10n.Quota.Mode.remaining
        case .used: return L10n.Quota.Mode.used
        }
    }
}
