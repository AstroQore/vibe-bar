import AppKit
import Observation
import UniformTypeIdentifiers
import VibeBarCore

/// "Export Markdown…" and "Copy as Markdown" for the open session.
///
/// The only write is the file the user picks in the save panel — a user's
/// explicit save, not a write to any agent's directory (`AGENTS.md` § 5).
/// What is exported is what the page shows: the turns the turn view draws
/// (Codex, Claude Code, Cowork — a log within the 32 MiB full-parse limit),
/// otherwise the raw transcript as read under the Raw view's head bound, or
/// as far as the user already loaded it. The document is built off the main
/// actor (`SessionMarkdownExport`), with a spinner and a Cancel button.
@MainActor
@Observable
final class SessionMarkdownExporter {
    /// The session being exported, while an export runs.
    private(set) var running: SessionSummary?

    @ObservationIgnored private let manager: SessionManagerModel
    @ObservationIgnored private let structure: SessionStructureService
    @ObservationIgnored private var task: Task<Void, Never>?

    init(manager: SessionManagerModel, structure: SessionStructureService) {
        self.manager = manager
        self.structure = structure
    }

    // MARK: Entry points

    func exportToFile(_ summary: SessionSummary, title: String, stats: SessionStats?) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = SessionMarkdownExport.suggestedFileName(
            harness: summary.effectiveHarness.displayName,
            title: title,
            sessionID: summary.sessionID,
            date: stats?.startedAt ?? summary.createdAt ?? summary.lastActiveAt
        )
        let accessory = ExportOptionsAccessory(thinkingAvailable: SessionStructureService.supports(summary.provider))
        panel.accessoryView = accessory.view
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.start(summary, title: title, stats: stats, options: accessory.options) { text in
                let data = Data(text.utf8)
                try await Task.detached(priority: .userInitiated) {
                    try data.write(to: url, options: .atomic)
                }.value
                return L10n.Workbench.Sessions.Export.saved(file: url.lastPathComponent)
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    func copyToClipboard(_ summary: SessionSummary, title: String, stats: SessionStats?) {
        start(summary, title: title, stats: stats, options: SessionMarkdownExport.Options()) { text in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            return L10n.Workbench.Sessions.Export.copied
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        running = nil
    }

    // MARK: Building

    private func start(
        _ summary: SessionSummary,
        title: String,
        stats: SessionStats?,
        options: SessionMarkdownExport.Options,
        deliver: @escaping @MainActor (String) async throws -> String
    ) {
        task?.cancel()
        running = summary
        let labels = Self.labels()
        let structure = self.structure
        let manager = self.manager
        task = Task { [weak self] in
            let message: String?
            do {
                let text = try await Self.build(
                    summary,
                    title: title,
                    stats: stats,
                    options: options,
                    labels: labels,
                    structure: structure,
                    manager: manager
                )
                try Task.checkCancellation()
                message = try await deliver(text)
            } catch is CancellationError {
                message = nil
            } catch is SessionMarkdownExport.Cancelled {
                message = nil
            } catch let failure as ExportFailure {
                message = failure.message
            } catch {
                message = L10n.Workbench.Sessions.Export.failed(reason: error.localizedDescription)
            }
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            self.running = nil
            if let message { manager.notify(message) }
        }
    }

    private struct ExportFailure: Error {
        let message: String
    }

    private static func build(
        _ summary: SessionSummary,
        title: String,
        stats: SessionStats?,
        options: SessionMarkdownExport.Options,
        labels: SessionMarkdownExport.Labels,
        structure: SessionStructureService,
        manager: SessionManagerModel
    ) async throws -> String {
        var metadata = SessionMarkdownExport.Metadata(
            harness: summary.effectiveHarness.displayName,
            title: title,
            projectDirectory: summary.projectDir,
            startedAt: stats?.startedAt ?? summary.createdAt,
            endedAt: stats?.endedAt ?? summary.lastActiveAt,
            models: stats?.models ?? [summary.model].compactMap { $0 },
            sessionID: summary.sessionID
        )
        // The turn view's own reading when it has one in full detail.
        if SessionStructureService.supports(summary.provider),
           let full = await structure.structure(for: summary, detail: .full),
           full.detail == .full {
            try Task.checkCancellation()
            if metadata.models.isEmpty { metadata.models = full.stats.models }
            let turns = full.turns
            let header = metadata
            return try await detached {
                try SessionMarkdownExport.render(
                    turns: turns,
                    metadata: header,
                    options: options,
                    labels: labels,
                    formatDate: Self.formatDate,
                    isCancelled: { Task.isCancelled }
                )
            }
        }
        try Task.checkCancellation()
        guard let read = await manager.transcriptForExport(summary) else {
            try Task.checkCancellation()
            throw ExportFailure(message: L10n.Workbench.Sessions.Export.unreadable)
        }
        if let truncation = read.truncation {
            metadata.partialNote = truncation.canLoadAll
                ? L10n.Workbench.Sessions.Export.partial(count: AppLocale.number(truncation.shownMessages))
                : L10n.Workbench.Sessions.Remote.excerptHead(head: truncation.shownMessages)
        }
        let messages = read.document.messages
        let header = metadata
        return try await detached {
            try SessionMarkdownExport.render(
                messages: messages,
                metadata: header,
                options: options,
                labels: labels,
                formatDate: Self.formatDate,
                isCancelled: { Task.isCancelled }
            )
        }
    }

    /// Runs `work` off the main actor and passes cancellation through.
    private static func detached(
        _ work: @escaping @Sendable () throws -> String
    ) async throws -> String {
        let handle = Task.detached(priority: .userInitiated) { try work() }
        return try await withTaskCancellationHandler {
            try await handle.value
        } onCancel: {
            handle.cancel()
        }
    }

    private nonisolated static func formatDate(_ date: Date) -> String {
        AppLocale.string(date, dateStyle: .medium, timeStyle: .short)
    }

    /// The document's words, in the app's language at the time of export.
    private static func labels() -> SessionMarkdownExport.Labels {
        var labels = SessionMarkdownExport.Labels()
        labels.harness = L10n.Usage.Table.Column.harness
        labels.project = L10n.Workbench.Sessions.Export.Field.project
        labels.time = L10n.Usage.Table.Column.time
        labels.models = L10n.Workbench.Sessions.Export.Field.models
        labels.sessionID = L10n.Workbench.Sessions.Export.Field.sessionID
        labels.user = L10n.Workbench.Sessions.Role.user
        labels.assistant = L10n.Workbench.Sessions.Role.assistant
        labels.tool = L10n.Workbench.Sessions.Role.tool
        labels.system = L10n.Workbench.Sessions.Role.system
        labels.other = L10n.Workbench.Sessions.Role.other
        labels.thinking = L10n.Workbench.Sessions.Turn.thinking
        labels.turn = { L10n.Workbench.Sessions.Turn.ordinal(number: AppLocale.number($0)) }
        return labels
    }
}

/// The save panel's options: what to include, and whether thinking
/// summaries go in.
@MainActor
private final class ExportOptionsAccessory {
    let view: NSView
    private let scope: NSPopUpButton
    private let thinking: NSButton

    init(thinkingAvailable: Bool) {
        let label = NSTextField(labelWithString: L10n.Workbench.Sessions.Export.scopeLabel)
        scope = NSPopUpButton(frame: .zero, pullsDown: false)
        scope.addItems(withTitles: [
            L10n.Workbench.Sessions.Export.scopeConversation,
            L10n.Workbench.Sessions.Export.scopeMessages
        ])
        thinking = NSButton(checkboxWithTitle: L10n.Workbench.Sessions.Export.includeThinking, target: nil, action: nil)
        thinking.state = .off
        thinking.isEnabled = thinkingAvailable
        let row = NSStackView(views: [label, scope])
        row.orientation = .horizontal
        row.spacing = 8
        let stack = NSStackView(views: [row, thinking])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        view = stack
    }

    var options: SessionMarkdownExport.Options {
        SessionMarkdownExport.Options(
            scope: scope.indexOfSelectedItem == 1 ? .messagesOnly : .conversation,
            includeThinking: thinking.isEnabled && thinking.state == .on
        )
    }
}
