import SwiftUI
import VibeBarCore

/// The Sessions page's conversation pane for a session that ran on another
/// device: what that device shared of it, as plain text.
///
/// Everything here came from another machine and is untrusted: titles and
/// messages are laid out verbatim (`Text(verbatim:)`), never parsed as
/// Markdown, never turned into links, and already stripped of control and
/// format characters and bounded per message (`DeviceSyncRemoteText`).
struct RemoteSessionPane: View {
    let density: Theme.Density
    let model: RemoteSessionModel

    private var summary: SessionSummary { model.row.summary }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            masthead
            WorkbenchColumnDivider(axis: .horizontal)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var masthead: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                HarnessBrandBadge(harness: summary.effectiveHarness, iconSize: 17, containerSize: 26, brandColored: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: DeviceSyncRemoteText.plain(summary.title ?? summary.sessionID, limit: 300))
                        .font(.system(size: density.titleFontSize + 1, weight: .semibold))
                        .lineLimit(2)
                        .textSelection(.enabled)
                    HStack(spacing: 8) {
                        RemoteDeviceChip(name: model.deviceName, platform: nil, fontSize: 10.5)
                        if let model = summary.model {
                            Text(verbatim: DeviceSyncRemoteText.plain(model, limit: 80))
                                .lineLimit(1)
                        }
                        if let project = summary.projectDir {
                            Label {
                                Text(verbatim: DeviceSyncRemoteText.plain(project, limit: 300))
                            } icon: {
                                Image(systemName: "folder")
                            }
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                        if let stamp = summary.lastActiveAt ?? summary.createdAt {
                            Text(AppLocale.string(stamp, dateStyle: .medium, timeStyle: .short))
                                .lineLimit(1)
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            Label(L10n.Workbench.Sessions.Remote.localOnly(device: model.deviceName), systemImage: "info.circle")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case let .loaded(transcript):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if transcript.isExcerpt {
                        Label(excerptNote(transcript), systemImage: "scissors")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    }
                    if model.messages.isEmpty {
                        Text(L10n.Workbench.Sessions.Remote.empty)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    let gapAt = transcript.coverage.flatMap { $0.mode == .headAndTail ? $0.headCount : nil }
                    ForEach(model.messages) { message in
                        if message.id == gapAt {
                            gap(transcript.coverage?.omittedCount)
                        }
                        RemoteMessageRow(density: density, message: message)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .frame(maxWidth: 820, alignment: .leading)
            }
        default:
            statusView
        }
    }

    /// Where an excerpt leaves out the middle of the conversation.
    private func gap(_ omitted: Int?) -> some View {
        HStack(spacing: 10) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
            Text(omitted.map { L10n.Workbench.Sessions.Remote.gap(count: $0) } ?? L10n.Workbench.Sessions.Remote.gapUnknown)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize()
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
        }
        .padding(.vertical, 2)
    }

    private func excerptNote(_ transcript: DeviceSyncTranscript) -> String {
        guard let coverage = transcript.coverage else { return L10n.Workbench.Sessions.Remote.excerpt }
        return coverage.mode == .headAndTail
            ? L10n.Workbench.Sessions.Remote.excerptHeadTail(head: coverage.headCount, tail: coverage.tailCount)
            : L10n.Workbench.Sessions.Remote.excerptHead(head: coverage.headCount)
    }

    private var statusView: some View {
        let device = model.deviceName
        let state = model.state
        return VStack(spacing: 10) {
            if state == .fetching {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: symbol(state))
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.secondary)
            }
            if let title = state.title(device: device) {
                Text(title)
                    .font(.system(size: density.titleFontSize, weight: .semibold))
                    .multilineTextAlignment(.center)
            }
            if let detail = state.detail(device: device) {
                Text(detail)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .waiting = state {
                Button(L10n.Common.retry) { model.load() }
                    .buttonStyle(WorkbenchPillButtonStyle())
            } else if state == .unavailable {
                Button(L10n.Common.retry) { model.load() }
                    .buttonStyle(WorkbenchPillButtonStyle())
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    private func symbol(_ state: DeviceSyncTranscriptState) -> String {
        switch state {
        case .waiting(false): "hourglass"
        case .waiting(true): "moon.zzz"
        case .notShared: "lock"
        case .notFound: "questionmark.folder"
        default: "exclamationmark.triangle"
        }
    }
}

private struct RemoteMessageRow: View {
    let density: Theme.Density
    let message: RemoteSessionModel.Message

    private var roleLabel: String {
        switch message.role {
        case .user: L10n.Workbench.Sessions.Role.user
        case .assistant: L10n.Workbench.Sessions.Role.assistant
        case .tool: L10n.Workbench.Sessions.Role.tool
        case .system: L10n.Workbench.Sessions.Role.system
        case .other: L10n.Workbench.Sessions.Role.other
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(roleLabel)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(message.role == .user ? Color.accentColor : Color.secondary)
                if let time = message.time {
                    Text(AppLocale.string(time, dateStyle: .none, timeStyle: .short))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            Text(verbatim: message.text)
                .font(.system(size: message.role == .tool ? density.subtitleFontSize - 1 : density.subtitleFontSize + 0.5,
                              design: message.role == .tool ? .monospaced : .default))
                .foregroundStyle(message.role == .tool ? Color.secondary : Color.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(message.role == .user ? Color.accentColor.opacity(0.07) : Color.primary.opacity(0.035))
        )
    }
}

/// A device's mark and name: on remote session rows and the remote pane.
struct RemoteDeviceChip: View {
    let name: String
    let platform: DeviceSyncDevice.Platform?
    var fontSize: CGFloat = 10

    private var systemImage: String {
        switch platform {
        case .linux, .other: "server.rack"
        case .windows: "pc"
        case .phone: "iphone"
        case .mac, nil: "desktopcomputer"
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.system(size: fontSize - 1, weight: .semibold))
            Text(verbatim: name)
                .lineLimit(1)
        }
        .font(.system(size: fontSize, weight: .medium))
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 5)
        .frame(minHeight: 15)
        .background(Capsule().fill(Color.accentColor.opacity(0.11)))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.Settings.DeviceSync.fromDevice(device: name))
    }
}
