import SwiftUI
import VibeBarCore

// The list of what waits on the person, in one sheet: every way into it
// (the sidebar indicator, the summary line, a kind of data's notice) opens the
// same list. Its rows come from Core's `DeviceSyncAttentionRow`, derived once
// per change by the model, so the sheet only lays them out.

struct DeviceSyncAttentionSheet: View {
    @ObservedObject var model: DeviceSyncModel
    /// Opens the page where a row's item lives.
    let open: (DeviceSyncAttentionRow) -> Void
    /// Runs one of a row's choices.
    let choose: (DeviceSyncAttentionRow, DeviceSyncAttentionRow.Choice) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.Settings.DeviceSync.Attention.title(count: model.attentionCount))
                .font(.headline)
            Text(L10n.Settings.DeviceSync.Attention.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.attentionGroups) { group in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(group.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)
                                .padding(.bottom, 4)
                            ForEach(group.rows) { row in
                                DeviceSyncAttentionRowView(
                                    row: row,
                                    isBusy: model.libraryBusy != nil || model.sharedActivity.running != nil,
                                    isRunning: row.libraryItem != nil && model.libraryBusy == row.libraryItem
                                        || row.isAnswered(by: model.sharedActivity.running),
                                    open: { open(row) },
                                    choose: { choose(row, $0) }
                                )
                                .equatable()
                                if row.id != group.rows.last?.id {
                                    Divider().opacity(0.5)
                                }
                            }
                        }
                    }
                    if model.attentionGroups.isEmpty {
                        Text(L10n.Settings.DeviceSync.Attention.none)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 160, maxHeight: 460)
            if let failure = model.libraryFailure {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange, title: failure.message)
            }
            if let failed = model.sharedActivity.failed, failed.question != nil {
                DeviceSyncNotice(systemImage: "exclamationmark.triangle.fill", tint: .orange,
                                 title: L10n.Settings.DeviceSync.Error.unexpected) {
                    Button(L10n.Common.retryNow) { model.runShared(failed) }
                        .controlSize(.small)
                }
            }
            HStack {
                Spacer()
                Button(L10n.Common.done) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 580)
    }
}

/// One pending item: what it is, what happened and where, both sides of a
/// conflict, and the choices.
private struct DeviceSyncAttentionRowView: View, Equatable {
    let row: DeviceSyncAttentionRow
    let isBusy: Bool
    let isRunning: Bool
    let open: () -> Void
    let choose: (DeviceSyncAttentionRow.Choice) -> Void
    private let language = LanguageStamp.current

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isBusy == rhs.isBusy && lhs.isRunning == rhs.isRunning && lhs.language == rhs.language
    }

    private var symbol: String {
        switch row.place {
        case .skill: "puzzlepiece.extension"
        case .instructions: "doc.text"
        case .setting: "gearshape"
        case .range: "exclamationmark.triangle"
        case .sharedUsage: "server.rack"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(row.problem)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                // The answer to a question about the totals is right here.
                if row.place != .sharedUsage {
                    Button(L10n.Settings.DeviceSync.Attention.openItem, action: open)
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            if !row.values.isEmpty || !row.versions.isEmpty || row.sections != nil {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(row.values.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                    }
                    ForEach(row.versions) { version in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: version.device)
                                .fontWeight(.medium)
                                .foregroundStyle(version.isLocal ? Color.primary : Color.accentColor)
                                .lineLimit(1)
                            Text(verbatim: version.detail)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let sections = row.sections {
                        Text(verbatim: sections)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                .padding(.leading, 24)
            }
            if !row.choices.isEmpty {
                HStack(spacing: 6) {
                    ForEach(row.choices) { choice in
                        if choice.isProminent {
                            Button(choice.title) { choose(choice) }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button(choice.title) { choose(choice) }
                        }
                    }
                    if isRunning { ProgressView().controlSize(.small) }
                }
                .controlSize(.small)
                .disabled(isBusy)
                .padding(.leading, 24)
            }
        }
        .padding(.vertical, 8)
    }
}
