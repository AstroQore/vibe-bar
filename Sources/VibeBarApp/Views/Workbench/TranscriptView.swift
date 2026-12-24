import SwiftUI
import VibeBarCore

/// The raw view of the Sessions page's conversation column: every message
/// of the log in order, for a harness the turn view cannot read and on
/// request. The column draws the session's masthead; this is the body —
/// deliberately a plain vertical stack of cards rather than a chat mock-up,
/// because these are logs being reviewed.
struct TranscriptView: View {
    let density: Theme.Density
    @ObservedObject var model: SessionManagerModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var matches: [Int] = []
    @State private var matchIndex = 0
    @State private var expanded: Set<Int> = []
    @State private var highlighted: Int?
    @State private var showsOutline = false
    @State private var messagePageStart = 0
    /// The message a full-text hit opened the transcript on, and the term
    /// that found it. Kept after the one scroll that lands on it, so the
    /// message stays marked while the search is on.
    @State private var hit: SearchHitMark?
    /// The hit's term was copied into the find field; the find run that
    /// follows starts its counter at the hit instead of scrolling again.
    @State private var seededFindAt: Int?

    private struct SearchHitMark: Equatable {
        let seq: Int
        let query: String
    }

    private static let pageAnchorID = "transcript-page-anchor"

    var body: some View {
        Group {
            // The session the transcript is of: the selection, or a thread
            // the conversation pane opened from it.
            if let summary = model.transcriptSubject {
                content(for: summary)
            } else {
                placeholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.transcriptSubject?.id) { _, _ in resetReadingState() }
        .onChange(of: SessionSearchHighlight.needle(model.searchText) == nil) { _, cleared in
            // Clearing the search clears what it marked, and the find term
            // it filled in.
            guard cleared, let hit else { return }
            if query == hit.query { query = "" }
            self.hit = nil
        }
    }

    // MARK: - Content

    private func content(for summary: SessionSummary) -> some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                // Keep the session's identity and recovery controls in view while
                // reviewing a long log. The scroll view below is intentionally
                // limited to transcript content; the header is a stable reading
                // anchor rather than another item in the transcript.

                HStack(spacing: 8) {
                    searchBar(proxy: proxy)
                    outlineButton(proxy: proxy)
                }
                .padding(.horizontal, density.popoverPaddingH)
                .padding(.vertical, max(8, density.popoverPaddingV / 2))

                Divider().opacity(0.45)

                LazyScrollContainer {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: density.cardSpacing) {
                    if model.isLoadingTranscript {
                        loading
                    } else if let error = model.transcriptError {
                        message(error, systemImage: "exclamationmark.triangle")
                    } else if let document = model.transcript {
                        if let truncation = model.transcriptTruncation {
                            truncationBanner(truncation)
                        }
                        if document.messages.isEmpty {
                            message(
                                L10n.Workbench.Sessions.Transcript.noMessages,
                                systemImage: "text.alignleft"
                            )
                        } else {
                            transcriptPager(document: document, proxy: proxy)
                                .id(Self.pageAnchorID)
                            let range = TranscriptPageWindow.range(
                                itemCount: document.messages.count,
                                start: messagePageStart
                            )
                            let hitSeq = hit?.seq
                            let hitQuery = hit?.query
                            let subjectID = summary.id
                            ForEach(document.messages[range]) { entry in
                                TranscriptMessageCard(
                                    density: density,
                                    message: entry,
                                    accent: summary.provider.accent,
                                    subjectID: subjectID,
                                    query: query.isEmpty && hitSeq == entry.seq ? (hitQuery ?? "") : query,
                                    isExpanded: expanded.contains(entry.seq),
                                    isHighlighted: highlighted == entry.seq,
                                    isSearchHit: hitSeq == entry.seq,
                                    onToggleExpanded: { toggleExpanded(entry.seq) },
                                    onCopy: {
                                        model.copyToClipboard(
                                            entry.text,
                                            note: L10n.Workbench.Sessions.Toast.messageCopied
                                        )
                                    }
                                )
                                .id(entry.seq)
                            }
                        }
                    }
                    }
                    .padding(.horizontal, density.popoverPaddingH)
                    .padding(.vertical, density.popoverPaddingV)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // Keyed on an identity, not on the document: `TranscriptDocument`
            // is `Equatable`, and `onChange` would compare two
            // hundred-thousand-message values on every body evaluation.
            .onChange(of: transcriptIdentity) { _, _ in
                // A new or re-read transcript: no highlight built for the
                // old one may be served for it.
                TranscriptHighlightCache.shared.removeAll()
                focusOnSearchHit(proxy: proxy)
            }
        }
    }

    /// A row picked out of a full-text result arrives with the message that
    /// matched; land on it once the transcript is actually on screen.
    ///
    /// The message stays marked and its term tinted while the search is on,
    /// and the term goes into the find field, so the counter and the
    /// previous / next buttons walk this session's other occurrences. The
    /// find run that follows starts at the hit and does not scroll again.
    private func focusOnSearchHit(proxy: ScrollViewProxy) {
        guard let seq = model.focusSeq, model.transcript != nil else { return }
        model.clearFocus()
        if let needle = SessionSearchHighlight.needle(model.searchText) {
            hit = SearchHitMark(seq: seq, query: needle)
            if query.isEmpty {
                seededFindAt = seq
                query = needle
            }
        }
        expanded.insert(seq)
        scroll(to: seq, proxy: proxy)
    }

    private var placeholder: some View {
        CardShell(density: density, alignment: .center) {
            Image(systemName: "text.bubble")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text(L10n.Workbench.Sessions.Transcript.placeholderTitle)
                .font(.system(size: density.titleFontSize, weight: .semibold))
            Text(L10n.Workbench.Sessions.Transcript.placeholderDetail)
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(density.popoverPaddingH)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var loading: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(L10n.Workbench.Sessions.Transcript.loading)
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(.secondary)
            // A whole-file read of a gigabyte-scale rollout takes long enough
            // that "wait or pick something else" has to be a real choice.
            Button(L10n.Common.cancel) { model.cancelTranscriptLoad() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 24)
    }

    /// What a head-window read says for itself.
    ///
    /// The count is exact — those messages were parsed — but the total is
    /// genuinely unknown: the file was cut at a byte offset before any of it
    /// became messages, which is the whole point. So the banner reports what
    /// it can measure (messages shown, bytes read of bytes on disk) and
    /// offers the unbounded read rather than guessing at a total.
    private func truncationBanner(_ truncation: SessionManagerModel.TranscriptTruncation) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "doc.badge.ellipsis")
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                if truncation.canLoadAll {
                    Text(L10n.Workbench.Sessions.Transcript.truncatedTitle(
                        count: truncation.shownMessages
                    ))
                        .font(.system(size: density.subtitleFontSize, weight: .semibold))
                    Text(L10n.Workbench.Sessions.Transcript.truncatedDetail(
                        parsed: Self.bytes(truncation.parsedBytes),
                        file: Self.bytes(truncation.fileBytes)
                    ))
                        .font(.system(size: max(10, density.resetCountdownFontSize)))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.Workbench.Sessions.Transcript.loadAll) { model.loadEntireTranscript() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Text(L10n.Workbench.Sessions.Remote.excerptHead(head: truncation.shownMessages))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(Color.primary.opacity(0.1), lineWidth: 0.6)
        )
    }

    /// A file size, spelled the way the app's language spells numbers.
    /// Derived per call rather than parked in a `static let` formatter: a
    /// stored one keeps the language it was built in.
    private static func bytes(_ count: Int64) -> String {
        count.formatted(
            .byteCount(style: .file, allowedUnits: [.mb, .gb])
                .locale(AppLocale.current)
        )
    }

    private func message(_ text: String, systemImage: String) -> some View {
        CardShell(density: density, alignment: .center) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - In-transcript search

    private func searchBar(proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "text.magnifyingglass")
                .font(.system(size: density.segmentedFontSize - 1))
                .foregroundStyle(.secondary)
            TextField(L10n.Workbench.Sessions.Find.placeholder, text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: density.segmentedFontSize))
                .onSubmit { step(by: 1, proxy: proxy) }
                // A text field draws nothing of its own to say keyboard focus
                // arrived; the system ring comes back for it alone.
                .vibeBarSystemControlFocus()
            if !query.isEmpty {
                Text(matches.isEmpty
                    ? L10n.Workbench.Sessions.Find.none
                    : L10n.Workbench.Sessions.fraction(
                        shown: matchIndex + 1, total: matches.count
                    ))
                    .font(.system(size: max(9, density.resetCountdownFontSize - 1), design: .rounded)
                        .monospacedDigit())
                    .foregroundStyle(.tertiary)
                BorderlessIconButton(
                    systemImage: "chevron.up",
                    help: L10n.Workbench.Sessions.Find.previous
                ) {
                    step(by: -1, proxy: proxy)
                }
                .disabled(matches.isEmpty)
                BorderlessIconButton(
                    systemImage: "chevron.down",
                    help: L10n.Workbench.Sessions.Find.next
                ) {
                    step(by: 1, proxy: proxy)
                }
                .disabled(matches.isEmpty)
                BorderlessIconButton(
                    systemImage: "xmark.circle.fill",
                    help: L10n.Common.clear
                ) {
                    query = ""
                }
            }
        }
        .padding(.horizontal, 11)
        .frame(minHeight: 30)
        .background(
            Capsule().fill(Color.primary.opacity(0.045))
                .overlay(Capsule().stroke(Color.primary.opacity(0.11), lineWidth: 0.6))
        )
        .accessibilityLabel(L10n.Workbench.Sessions.Find.placeholder)
        // One trigger for both inputs. `.task(id:)` cancels the previous run
        // when the key changes, which is what makes the debounce below a
        // debounce rather than a queue of scans.
        .task(id: findKey) { await runFind(proxy: proxy) }
    }

    /// What a find run depends on. The transcript itself is identified rather
    /// than compared: `TranscriptDocument` is `Equatable`, and comparing two
    /// hundred-thousand-message documents on every keystroke would cost more
    /// than the scan.
    private struct FindKey: Equatable {
        let query: String
        let selectionID: String?
        let messageCount: Int
        let truncated: Bool
    }

    private var findKey: FindKey {
        FindKey(
            query: query,
            selectionID: model.transcriptSubject?.id,
            messageCount: model.transcript?.messages.count ?? 0,
            truncated: model.transcript?.truncated ?? false
        )
    }

    /// The same identity without the query: what "a different transcript is
    /// on screen" means, cheaply.
    private var transcriptIdentity: FindKey {
        FindKey(
            query: "",
            selectionID: model.transcriptSubject?.id,
            messageCount: model.transcript?.messages.count ?? 0,
            truncated: model.transcript?.truncated ?? false
        )
    }

    /// Matches drive three things at once: the counter, the next / previous
    /// buttons, and which collapsed card opens — a hit hidden inside a folded
    /// 40 KB tool result is a hit the user cannot see.
    ///
    /// Debounced and off the main actor: this used to run on every keystroke,
    /// on the main actor, with `.diacriticInsensitive` folding over every
    /// message of the open log, and then expanded *every* matching card at
    /// once — which on a wide match turns one keystroke into hundreds of
    /// re-laid-out bubbles. Only the match being scrolled to is opened now.
    private func runFind(proxy: ScrollViewProxy) async {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, let document = model.transcript else {
            matches = []
            matchIndex = 0
            return
        }
        try? await Task.sleep(for: Self.findDebounce)
        guard !Task.isCancelled else { return }
        let found = await Self.scan(document: document, needle: needle)
        guard !Task.isCancelled else { return }
        matches = found
        if let seeded = seededFindAt {
            seededFindAt = nil
            if let index = found.firstIndex(of: seeded) {
                // Already on screen: the hit's own scroll put it there.
                matchIndex = index
                return
            }
        }
        matchIndex = 0
        guard let first = found.first else { return }
        scroll(to: first, proxy: proxy)
    }

    private static let findDebounce = Duration.milliseconds(250)

    /// `.diacriticInsensitive` is deliberately gone. It forces a full
    /// Unicode fold of every message before the comparison, it disagrees with
    /// what `TranscriptFormatting.highlighted` would tint, and nobody types
    /// "resume" hoping to find "résumé" in a build log.
    private nonisolated static func scan(
        document: TranscriptDocument,
        needle: String
    ) async -> [Int] {
        await Task.detached(priority: .userInitiated) {
            var found: [Int] = []
            for message in document.messages {
                if Task.isCancelled { return found }
                if SessionSearchHighlight.contains(message.text, query: needle) {
                    found.append(message.seq)
                }
            }
            return found
        }.value
    }

    private func step(by offset: Int, proxy: ScrollViewProxy) {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + offset + matches.count) % matches.count
        scroll(to: matches[matchIndex], proxy: proxy)
    }

    private func scroll(to seq: Int, proxy: ScrollViewProxy) {
        guard let document = model.transcript,
              let index = document.messages.firstIndex(where: { $0.seq == seq })
        else { return }
        // Open the card being landed on, and only that one.
        expanded.insert(seq)
        let start = TranscriptPageWindow.start(
            containingItemAt: index,
            itemCount: document.messages.count
        )
        let performScroll = {
            if reduceMotion {
                proxy.scrollTo(seq, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(seq, anchor: .top)
                }
            }
        }
        if start != messagePageStart {
            messagePageStart = start
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                performScroll()
            }
        } else {
            performScroll()
        }
        flash(seq)
    }

    /// A brief tint on arrival, because a scroll that lands mid-transcript
    /// otherwise leaves the reader hunting for what moved.
    private func flash(_ seq: Int) {
        highlighted = seq
        Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard highlighted == seq else { return }
            highlighted = nil
        }
    }

    private func toggleExpanded(_ seq: Int) {
        if expanded.contains(seq) { expanded.remove(seq) } else { expanded.insert(seq) }
    }

    private func resetReadingState() {
        query = ""
        matches = []
        matchIndex = 0
        expanded = []
        highlighted = nil
        showsOutline = false
        messagePageStart = 0
        hit = nil
        seededFindAt = nil
    }

    private func transcriptPager(document: TranscriptDocument, proxy: ScrollViewProxy) -> some View {
        let range = TranscriptPageWindow.range(
            itemCount: document.messages.count,
            start: messagePageStart
        )
        return HStack(spacing: 8) {
            Text(L10n.Workbench.Sessions.Transcript.pageRange(
                first: range.lowerBound + 1,
                last: range.upperBound,
                total: document.messages.count
            ))
                .font(.system(size: max(10, density.resetCountdownFontSize), design: .rounded)
                    .monospacedDigit())
                .foregroundStyle(.tertiary)
            Spacer(minLength: 8)
            Button(L10n.Workbench.Sessions.Page.previous) {
                movePage(direction: -1, document: document, proxy: proxy)
            }
            .disabled(range.lowerBound == 0)
            Button(L10n.Workbench.Sessions.Page.next) {
                movePage(direction: 1, document: document, proxy: proxy)
            }
            .disabled(range.upperBound == document.messages.count)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.bottom, 2)
    }

    private func movePage(direction: Int, document: TranscriptDocument, proxy: ScrollViewProxy) {
        messagePageStart = direction < 0
            ? TranscriptPageWindow.previousStart(
                itemCount: document.messages.count,
                start: messagePageStart
            )
            : TranscriptPageWindow.nextStart(
                itemCount: document.messages.count,
                start: messagePageStart
            )
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(30))
            proxy.scrollTo(Self.pageAnchorID, anchor: .top)
        }
    }

    // MARK: - Outline

    private func outlineButton(proxy: ScrollViewProxy) -> some View {
        Button {
            showsOutline.toggle()
        } label: {
            Image(systemName: "list.bullet.indent")
                .font(.system(size: density.segmentedFontSize, weight: .semibold))
                .frame(width: 28, height: 28)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(L10n.Workbench.Sessions.Outline.help)
        .accessibilityLabel(L10n.Workbench.Sessions.Outline.label)
        .popover(isPresented: $showsOutline, arrowEdge: .trailing) {
            TranscriptToCView(
                density: density,
                entries: outlineEntries,
                onSelect: { seq in
                    showsOutline = false
                    scroll(to: seq, proxy: proxy)
                }
            )
            .vibeBarNoInitialFocus()
        }
    }

    /// The user's own prompts only. An outline of every assistant turn is the
    /// transcript again; the questions are what someone scrolls back for.
    private var outlineEntries: [TranscriptToCView.Entry] {
        guard let document = model.transcript else { return [] }
        return document.messages
            .filter { $0.role == .user }
            .compactMap { entry in
                let stripped = CodexSessionAdapter.strippingIDEEnvelope(entry.text)
                let line = TranscriptFormatting.singleLine(stripped)
                guard !line.isEmpty else { return nil }
                return TranscriptToCView.Entry(
                    seq: entry.seq,
                    preview: TranscriptFormatting.clip(line, limit: 50)
                )
            }
    }
}

/// One turn.
struct TranscriptMessageCard: View {
    let density: Theme.Density
    let message: SessionMessage
    let accent: Color
    /// The session the message belongs to: part of the highlight cache key.
    let subjectID: String
    let query: String
    let isExpanded: Bool
    let isHighlighted: Bool
    /// The message a full-text hit opened the transcript on.
    var isSearchHit = false
    let onToggleExpanded: () -> Void
    let onCopy: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    /// Past this a card stops being a message and starts being a document —
    /// a pasted file, a diff, a directory listing.
    static let collapseThreshold = 3_000
    /// Enough of the head to tell what the block is before opening it.
    static let collapsedLength = 1_500

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Capsule()
                .fill(edgeColor)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 5) {
                header
                body(text: displayedText)
                if isTruncated {
                    Button(isExpanded
                        ? L10n.Workbench.Sessions.Message.showLess
                        : L10n.Workbench.Sessions.Message.showMore(count: message.text.count)) {
                        onToggleExpanded()
                    }
                    .buttonStyle(.vibeBar)
                    .font(.system(size: max(9, density.resetCountdownFontSize), weight: .semibold))
                    .foregroundStyle(accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 9)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(surfaceFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(borderColor, lineWidth: isHovering || isHighlighted || isSearchHit ? 0.8 : 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous))
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isHighlighted)
        .contextMenu {
            Button {
                onCopy()
            } label: {
                Label(L10n.Workbench.Sessions.Message.copy, systemImage: "doc.on.doc")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(roleLabel.uppercased())
                .font(.system(size: max(10, density.resetCountdownFontSize - 1), weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.4)
            if let timestamp = message.timestamp {
                Text(Self.time.string(from: timestamp))
                    .font(.system(size: max(10, density.resetCountdownFontSize - 1), design: .rounded)
                        .monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.primary.opacity(isHovering ? 0.09 : 0)))
            }
            .buttonStyle(.vibeBar)
            .foregroundStyle(isHovering ? .secondary : .tertiary)
            .opacity(isHovering ? 1 : 0.42)
            .help(L10n.Workbench.Sessions.Message.copyHelp)
            .accessibilityLabel(L10n.Workbench.Sessions.Message.copyHelp)
        }
    }

    /// Plain `Text`, deliberately without `.textSelection(.enabled)` and
    /// without an `NSTextView` bridge. Both were tried and both pinned the
    /// main thread at ~99 % with a transcript open: SwiftUI's selection
    /// overlay re-lays out every bubble on each graph update, and an
    /// `NSViewRepresentable` gets `sizeThatFits` / `updateNSView` probed
    /// repeatedly per layout pass, which with dozens of bubbles in a lazy
    /// stack becomes a layout storm. Copy lives on the header button and the
    /// context menu; search hits are still highlighted.
    private func body(text: String) -> some View {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rendered = needle.isEmpty
            ? Text(text)
            : Text(TranscriptHighlightCache.shared.highlighted(
                text,
                key: .init(subjectID: subjectID, seq: message.seq, query: needle, isExpanded: isExpanded || !isTruncated),
                accent: accent
            ))
        return rendered
            .font(.system(size: density.subtitleFontSize, design: isMonospaced ? .monospaced : .default))
            .foregroundStyle(message.role == .system ? .secondary : .primary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var displayedText: String {
        guard isTruncated, !isExpanded else { return message.text }
        return String(message.text.prefix(Self.collapsedLength)) + "…"
    }

    private var isTruncated: Bool {
        message.text.count > Self.collapseThreshold
    }

    /// Tool output is machine text — alignment carries meaning in it that a
    /// proportional font destroys.
    private var isMonospaced: Bool {
        message.role == .tool
    }

    private var edgeColor: Color {
        switch message.role {
        case .user:      accent
        case .assistant: Color.secondary.opacity(0.45)
        case .tool:      Color.secondary.opacity(0.25)
        case .system:    Color.secondary.opacity(0.18)
        case .other:     Color.secondary.opacity(0.18)
        }
    }

    private var surfaceFill: Color {
        if isHighlighted { return accent.opacity(isHovering ? 0.18 : 0.14) }
        if isSearchHit { return accent.opacity(isHovering ? 0.1 : 0.06) }
        return Color.primary.opacity(isHovering ? 0.07 : 0.032)
    }

    private var borderColor: Color {
        if isHighlighted || isSearchHit { return accent.opacity(isHovering ? 0.52 : 0.36) }
        return Color.primary.opacity(isHovering ? 0.18 : 0.075)
    }

    private var roleLabel: String {
        switch message.role {
        case .user:      L10n.Workbench.Sessions.Role.user
        case .assistant: L10n.Workbench.Sessions.Role.assistant
        case .tool:      L10n.Workbench.Sessions.Role.tool
        case .system:    L10n.Workbench.Sessions.Role.system
        case .other:     L10n.Workbench.Sessions.Role.other
        }
    }

    // Built per language rather than once per process: a formatter
    // parked in a `static let` keeps the language it was created in.
    private static var time: DateFormatter {
        AppLocale.dateFormatter(dateStyle: .none, timeStyle: .medium)
    }
}

/// The prompts in a session, as a jump list.
struct TranscriptToCView: View {
    struct Entry: Identifiable, Hashable {
        let seq: Int
        let preview: String

        var id: Int { seq }
    }

    let density: Theme.Density
    let entries: [Entry]
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.Workbench.Sessions.Outline.heading)
                .font(.system(size: max(8, density.subtitleFontSize - 2), weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.4)
            if entries.isEmpty {
                Text(L10n.Workbench.Sessions.Outline.empty)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { entry in
                            BorderlessRowButton(action: { onSelect(entry.seq) }) {
                                HStack(alignment: .top, spacing: 7) {
                                    Text(AppLocale.number(entry.seq))
                                        .font(.system(size: max(8, density.resetCountdownFontSize - 1),
                                                      design: .rounded).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 26, alignment: .trailing)
                                    Text(entry.preview)
                                        .font(.system(size: density.subtitleFontSize))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 4)
                                .padding(.horizontal, 6)
                            }
                            .accessibilityLabel(entry.preview)
                        }
                    }
                }
                .frame(maxHeight: 340)
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

/// Display-side text shaping for the transcript pane.
enum TranscriptFormatting {
    static func singleLine(_ text: String) -> String {
        text
            .split(whereSeparator: { $0.isNewline || $0 == "\t" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func clip(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Tint every occurrence of the find query. Bounded on purpose: a
    /// one-character query against a 40 KB tool result would otherwise build
    /// tens of thousands of attribute runs to draw one screen.
    static let maxHighlights = 200

    /// Matched by the index's rule (`SessionSearchHighlight`: whole query,
    /// case-insensitive, no diacritic folding), so the tint agrees with the
    /// find counter and with what the session search found.
    static func highlighted(_ text: String, query: String, accent: Color) -> AttributedString {
        var attributed = AttributedString(text)
        let ranges = SessionSearchHighlight.ranges(in: text, query: query, limit: maxHighlights)
        for range in ranges {
            guard let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed),
                  lower < upper
            else { continue }
            attributed[lower..<upper].backgroundColor = accent.opacity(SessionSearchTint.opacity)
        }
        return attributed
    }
}

/// Highlighted message bodies, built once per (session, message, term,
/// fold state) and reused across renders: a card's `body` runs on every
/// hover and scroll, and rebuilding an attributed string per pass for a
/// long tool result was work repeated for nothing. Small and main-actor:
/// only cards on screen ask. Each entry is validated against the exact text
/// it was built from (`SessionHighlightMemo`), because a seq can hold a
/// different message after the session is re-read, and the whole cache is
/// dropped when the transcript on screen is replaced.
@MainActor
final class TranscriptHighlightCache {
    static let shared = TranscriptHighlightCache()

    typealias Key = SessionHighlightMemo<AttributedString>.Key

    private let memo = SessionHighlightMemo<AttributedString>(capacity: 64)

    func highlighted(_ text: String, key: Key, accent: Color) -> AttributedString {
        memo.value(for: key, text: text) {
            TranscriptFormatting.highlighted($0, query: key.query, accent: accent)
        }
    }

    func removeAll() {
        memo.removeAll()
    }
}
