import Foundation

/// What one maintenance pass did.
public struct MemoryMaintenanceReport: Sendable, Equatable {
    public var archivedCandidates: [String] = []
    public var briefWritten = false
    public var hubsUpdated: [String] = []
    /// `<domain>/_BRIEF.md` files rewritten.
    public var domainBriefs: [String] = []
    /// Why the brief / hubs were skipped, when they were.
    public var skipped: String?
    /// Vault paths whose generated write failed; the next pass retries them.
    public var failed: [String] = []
}

/// A compact view of the vault for the Workbench, computed off the main
/// actor and published as one value.
public struct MemoryOverview: Sendable, Equatable {
    public struct Row: Hashable, Sendable, Identifiable {
        public let id: String
        public let title: String
        public let path: String
        public let kind: String?
        public let scope: String
        public let status: String
        public let trust: String
        public let updated: String?
        public let link: String
        public let pinned: Bool
    }

    public var noteCount: Int
    public var recent: [Row]
    public var pinned: [Row]
    public var review: [MemoryReviewEntry]
    public var reviewCounts: [String: Int]
    public var lastFullScan: Date?
    public var lastBrief: Date?
    public var isGenerator: Bool
    public var generatorDevice: String?
}

extension MemoryEngine {
    // MARK: memory.review

    /// `scope` narrows by domain (`company`, `-company`) or front-matter scope.
    public func review(limit: Int = 50, scope: String? = nil) -> MemoryReviewResult {
        let usageCounts = usageCounts()
        let now = configuration.now()
        let filter = MemoryScopeFilter.parse(scope, domains: vaultConfig.restricted)
        let visible = records().filter { $0.folderClass != .system && filter.admits($0) }
        var entries: [MemoryReviewEntry] = []
        func add(_ category: MemoryReviewEntry.Category, _ record: MemoryNoteRecord, _ reason: String) {
            entries.append(MemoryReviewEntry(
                category: category, id: record.handle,
                title: record.domain.map { "[\($0)] " + record.title } ?? record.title,
                path: record.path, reason: reason, link: link(record.path)
            ))
        }
        // Every comparison stays inside one domain (`nil`: outside them all):
        // a finding about one note never reveals a note of another domain.
        struct DomainKey: Hashable { let domain: String?; let key: String }
        let byHandle = Dictionary(
            visible.map { (DomainKey(domain: $0.domain, key: $0.handle), $0) }, uniquingKeysWith: { first, _ in first }
        )
        var basenames: [DomainKey: [MemoryNoteRecord]] = [:]
        for record in visible { basenames[DomainKey(domain: record.domain, key: record.basename.lowercased()), default: []].append(record) }

        for record in visible where record.statusValue != .archived {
            if record.statusValue == .candidate {
                let age = clock.parse(record.updated ?? record.created).map { Int(now.timeIntervalSince($0) / 86_400) }
                add(.candidate, record, age.map { "candidate for \($0) day(s); archived after 30 untouched" } ?? "candidate")
            }
            if !record.contradicts.isEmpty {
                let others = record.contradicts.map { byHandle[DomainKey(domain: record.domain, key: $0)]?.title ?? $0 }
                add(.conflict, record, "contradicts " + others.joined(separator: ", "))
            }
            if record.issues.contains(where: { $0.code == .syncConflictCopy }) {
                add(.conflict, record, "sync conflict copy; reconcile it with the original in Obsidian")
            }
            if MemoryFormatting.trust(for: record, clock: clock).stale {
                add(.stale, record, "volatile and not verified in the last 30 days")
            }
            if record.characterCount > MemoryNoteSize.warnAbove {
                add(.oversized, record, "\(record.characterCount) characters; consider splitting it")
            }
            let problems = record.issues.filter { ![.oversized, .syncConflictCopy].contains($0.code) }
            if !problems.isEmpty {
                add(.nonconforming, record, problems.map(\.text).joined(separator: "; "))
            }
            if (basenames[DomainKey(domain: record.domain, key: record.basename.lowercased())]?.count ?? 0) > 1 {
                add(.duplicate, record, "another note shares the basename \(record.basename); [[links]] are ambiguous")
            }
            if record.kind == MemoryNoteKind.runbook.rawValue,
               usageCounts[record.handle, default: 0] >= MemoryLifecyclePolicy.runbookSkillProposalHits {
                add(.proposal, record, "runbook retrieved \(usageCounts[record.handle] ?? 0) times; consider making it a skill")
            }
        }
        // A fact repeated across several project scopes: propose `global`.
        var byStatement: [DomainKey: [MemoryNoteRecord]] = [:]
        for record in visible where record.statusValue == .active && record.scopeValue.prefix == .project && !record.isHub {
            byStatement[DomainKey(domain: record.domain, key: MemoryRuleJudge.normalise(record.title)), default: []].append(record)
        }
        for group in byStatement.values where Set(group.map(\.scope)).count >= 2 {
            if let first = group.first {
                add(.proposal, first, "the same title appears in \(Set(group.map(\.scope)).count) project scopes; consider scope global")
            }
        }
        // An interrupted write is listed only to a call that may see its
        // folder's domain.
        func pathDomain(_ path: String) -> String? {
            let top = path.split(separator: "/").first.map(String.init)
            return vaultConfig.restricted.first { $0 == top }
        }
        for path in state.pendingWrites
            where filter.onlyDomain.map({ $0 == pathDomain(path) }) ?? true
                && !(pathDomain(path).map { filter.excludedDomains.contains($0) } ?? false) {
            entries.append(MemoryReviewEntry(
                category: .pending, id: MemoryVaultPaths.basename(of: path), title: MemoryVaultPaths.basename(of: path),
                path: path, reason: "a write was interrupted; check the note in Obsidian", link: link(path)
            ))
        }
        var counts: [String: Int] = [:]
        for entry in entries { counts[entry.category.rawValue, default: 0] += 1 }
        let order = MemoryReviewEntry.Category.allCases
        let sorted = entries.sorted {
            (order.firstIndex(of: $0.category) ?? 0, $0.path) < (order.firstIndex(of: $1.category) ?? 0, $1.path)
        }
        let kept = Array(sorted.prefix(max(1, limit)))
        return MemoryReviewResult(entries: kept, counts: counts, omitted: sorted.count - kept.count)
    }

    // MARK: Lifecycle

    /// Candidate ageing (§ 10), then — on the generator Mac, once a day, when
    /// enabled — `BRIEF.md` and hub blocks (§ 12, § 13).
    public func runMaintenance(briefEnabled: Bool, force: Bool = false) async -> MemoryMaintenanceReport {
        await serializedWrite { await self.performMaintenance(briefEnabled: briefEnabled, force: force) }
    }

    private func performMaintenance(briefEnabled: Bool, force: Bool) -> MemoryMaintenanceReport {
        var report = MemoryMaintenanceReport()
        guard reloadVaultConfig() else {
            report.skipped = "vault unavailable"
            return report
        }
        let now = configuration.now()
        for record in records() where record.statusValue == .candidate && record.folderClass != .cold && record.folderClass != .system {
            let touched = clock.parse(record.updated) ?? clock.parse(record.created)
                ?? Date(timeIntervalSince1970: Double(record.mtimeNs) / 1_000_000_000)
            guard now.timeIntervalSince(touched) > MemoryLifecyclePolicy.candidateMaxAge else { continue }
            // Only the status changes.
            if (try? updateFrontMatter(record, [("status", .string(MemoryNoteStatus.archived.rawValue))])) != nil {
                report.archivedCandidates.append(record.handle)
            }
        }
        updateState { $0.lastMaintenance = now }

        guard briefEnabled else {
            report.skipped = "daily brief is off"
            return report
        }
        guard isGenerator else {
            report.skipped = "another Mac generates the brief and hub blocks"
            return report
        }
        let today = clock.day(now)
        guard force || state.lastBriefDay != today else {
            report.skipped = "already generated today"
            return report
        }
        let brief = briefText()
        let current = try? files.read(MemoryVaultPaths.briefPath)
        if current != brief {
            do {
                try files.write(Data(brief.utf8), to: MemoryVaultPaths.briefPath, target: .brief, config: vaultConfig, exclusive: false)
                report.briefWritten = true
            } catch {
                report.failed.append(MemoryVaultPaths.briefPath)
                SafeLog.warn("Memory: brief not written: \(SafeLog.sanitize(error.localizedDescription))")
            }
        }
        let hubs = updateHubBlocks()
        report.hubsUpdated = hubs.updated
        report.failed += hubs.failed
        let domainBriefs = writeDomainBriefs()
        report.domainBriefs = domainBriefs.written
        report.failed += domainBriefs.failed
        // The day counts as done only when every write landed; otherwise the
        // next pass retries. Each step compares before writing, so a retry
        // rewrites only what is still out of date.
        guard report.failed.isEmpty else { return report }
        updateState {
            $0.lastBrief = now
            $0.lastBriefDay = today
        }
        return report
    }

    // MARK: BRIEF.md

    /// The brief without a generation model (§ 13, § 14): pinned notes
    /// verbatim, then each active project hub's title and open items, within
    /// `brief.maxChars`. `_system/BRIEF.md` (domain `nil`) is built from
    /// notes outside every segregated domain — every agent reads it; a
    /// domain's own brief from that domain only.
    public func briefText(domain: String? = nil) -> String {
        let all = records().filter {
            $0.statusValue == .active
                && (domain == nil ? $0.folderClass == .normal : $0.domain == domain)
        }
        let maxChars = vaultConfig.briefMaxChars
        let header = """
            <!-- Generated by Vibe Bar's memory engine on \(clock.timestamp()). Rewritten daily; edit the notes, not this file. -->
            # Memory brief\(domain.map { " · " + $0 } ?? "")

            """
        var out = header
        var omitted = 0
        func append(_ block: String) {
            let reserve = 80
            if out.count + block.count + reserve <= maxChars {
                out += block
            } else {
                omitted += 1
            }
        }

        // Hubs come in under Projects, except the user hub (§ 3): pinned, it
        // carries standing preferences, so it enters here like a note.
        let pinned = all.filter { $0.pinned && (!$0.isHub || $0.isUserHub) }.sorted { ($0.updated ?? "") > ($1.updated ?? "") }
        if !pinned.isEmpty {
            append("\n## Pinned\n")
            for record in pinned {
                let trust = MemoryFormatting.trust(for: record, clock: clock).tag
                let heading = "\n### \(record.title) \(trust)\n\n"
                let paragraphs = pinnedParagraphs(record)
                let whole = heading + paragraphs.joined(separator: "\n\n") + "\n"
                if out.count + whole.count + 80 <= maxChars {
                    out += whole
                    continue
                }
                // Over the budget: whole paragraphs while they fit, then a
                // pointer to the note. Never a cut inside a paragraph.
                let pointer = "\n\n_Continues in [[\(record.basename)]] (\(record.handle))._\n"
                var kept: [String] = []
                for paragraph in paragraphs {
                    let candidate = heading + (kept + [paragraph]).joined(separator: "\n\n") + pointer
                    guard out.count + candidate.count + 80 <= maxChars else { break }
                    kept.append(paragraph)
                }
                if kept.isEmpty {
                    omitted += 1
                } else {
                    out += heading + kept.joined(separator: "\n\n") + pointer
                }
            }
        }

        let projects = projectHubs(in: all)
        if !projects.isEmpty {
            append("\n## Projects\n")
            for hub in projects {
                let slug = hub.basename.lowercased()
                let workstreams = all.filter {
                    $0.kind == MemoryNoteKind.workstream.rawValue && ($0.entityKeys.contains(slug) || $0.scopeValue.slug == slug)
                }
                var block = "\n### \(hub.title) ([[\(hub.basename)]])\n"
                let items = hub.openTasks.map { "- [ ] \($0)" } + workstreams.map { "- \($0.title) (\($0.handle))" }
                block += items.isEmpty ? "\nNo open items.\n" : "\n" + items.joined(separator: "\n") + "\n"
                append(block)
            }
        }
        if omitted > 0 {
            out += "\n_\(omitted) more section(s) did not fit the brief's \(maxChars)-character budget._\n"
        }
        return out
    }

    /// A note's whole body as `pinnedParagraphs` gives it, within
    /// `maxChars`: whole paragraphs while they fit, then `continuation`.
    /// `nil` when not even the first paragraph fits.
    func wholeBody(_ record: MemoryNoteRecord, maxChars: Int) -> String? {
        let paragraphs = pinnedParagraphs(record)
        let whole = paragraphs.joined(separator: "\n\n")
        if whole.count <= maxChars { return whole }
        let pointer = continuation(record)
        var kept: [String] = []
        for paragraph in paragraphs {
            guard (kept + [paragraph]).joined(separator: "\n\n").count + pointer.count <= maxChars else { break }
            kept.append(paragraph)
        }
        return kept.isEmpty ? nil : kept.joined(separator: "\n\n") + pointer
    }

    /// The pointer after a body cut short.
    func continuation(_ record: MemoryNoteRecord) -> String {
        "\n\n_Continues in [[\(record.basename)]] (\(record.handle))._"
    }

    /// A pinned note's whole body for the brief, verbatim, as paragraphs:
    /// without its leading H1 (the brief gives the title), and with headings
    /// moved two levels down so they nest under the note's `###` entry.
    /// Fenced code stays one paragraph and untouched.
    func pinnedParagraphs(_ record: MemoryNoteRecord) -> [String] {
        guard let text = try? files.read(record.path) else { return [record.title] }
        var lines = MemoryNoteDocument(text: text).body.components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        if let first = lines.first, first.hasPrefix("# ") { lines.removeFirst() }
        var paragraphs: [String] = []
        var current: [String] = []
        var inFence = false
        func flush() {
            let paragraph = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !paragraph.isEmpty { paragraphs.append(paragraph) }
            current = []
        }
        for raw in lines {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                current.append(line)
                continue
            }
            if inFence { current.append(line); continue }
            if trimmed.isEmpty { flush(); continue }
            let hashes = line.prefix { $0 == "#" }.count
            if hashes > 0, hashes <= 6, line.dropFirst(hashes).first == " " {
                flush()
                paragraphs.append(String(repeating: "#", count: min(6, hashes + 2)) + line.dropFirst(hashes))
                continue
            }
            current.append(line)
        }
        flush()
        return paragraphs.isEmpty ? [record.title] : paragraphs
    }

    /// Hubs of projects: a hub whose own scope is a project, or whose
    /// basename some note uses as its `project:` scope.
    func projectHubs(in records: [MemoryNoteRecord]) -> [MemoryNoteRecord] {
        let projectSlugs = Set(records.compactMap { $0.scopeValue.prefix == .project ? $0.scopeValue.slug : nil })
        return records.filter { hub in
            hub.isHub && (hub.scopeValue.prefix == .project || projectSlugs.contains(hub.basename.lowercased()))
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    // MARK: Hub blocks

    /// The block without a generation model: the titles (with ids) of the
    /// notes that link the hub, workstreams first. A hub lists only notes of
    /// its own domain: outside every domain, or inside the same one (§ 7). Only hubs that already carry the
    /// markers are rewritten — the engine never inserts into the user's text.
    func updateHubBlocks() -> (updated: [String], failed: [String]) {
        var updated: [String] = []
        var failed: [String] = []
        let all = records()
        for hub in all where hub.isHub && (hub.folderClass == .normal || hub.folderClass == .segregated) && hub.statusValue == .active {
            let key = hub.basename.lowercased()
            let linked = all.filter { record in
                guard record.path != hub.path, !record.isHub,
                      record.statusValue == .active || record.statusValue == .candidate,
                      record.folderClass == .normal || record.folderClass == .segregated,
                      record.domain == hub.domain
                else { return false }
                return record.entityKeys.contains(key) || record.scopeValue.slug == key
            }
            .sorted {
                let a = $0.kind == MemoryNoteKind.workstream.rawValue ? 0 : 1
                let b = $1.kind == MemoryNoteKind.workstream.rawValue ? 0 : 1
                return (a, $1.updated ?? "") < (b, $0.updated ?? "")
            }
            .prefix(40)
            let lines = linked.map { "- \($0.title) · \($0.kind ?? "note") · id \($0.handle)" }
            let content = "_Notes linked to this hub, listed by Vibe Bar on \(clock.day())._\n\n"
                + (lines.isEmpty ? "_None yet._" : lines.joined(separator: "\n"))
            guard let text = try? files.read(hub.path) else {
                failed.append(hub.path)
                continue
            }
            let document = MemoryNoteDocument(text: text)
            // Compare without the date line so an unchanged list is not rewritten daily.
            if let currentBlock = MemoryMarkdown.managedBlock(in: document.body),
               currentBlock.components(separatedBy: "\n").dropFirst(2).joined(separator: "\n")
                == content.components(separatedBy: "\n").dropFirst(2).joined(separator: "\n") {
                continue
            }
            guard let newBody = MemoryMarkdown.replacingManagedBlock(in: document.body, with: content) else { continue }
            let prefixLength = text.count - document.body.count
            let newText = String(text.prefix(prefixLength)) + newBody
            guard newText != text else { continue }
            do {
                try files.write(Data(newText.utf8), to: hub.path, target: .hubBlock, config: vaultConfig, exclusive: false)
                reindex(path: hub.path)
                updated.append(hub.handle)
            } catch {
                failed.append(hub.path)
                SafeLog.warn("Memory: hub block not written: \(SafeLog.sanitize(error.localizedDescription))")
            }
        }
        return (updated, failed)
    }

    /// `<domain>/_BRIEF.md` for each segregated domain that has active notes.
    func writeDomainBriefs() -> (written: [String], failed: [String]) {
        var written: [String] = []
        var failed: [String] = []
        let present = Set(records().compactMap(\.domain))
        for domain in vaultConfig.restricted where present.contains(domain) {
            let path = domain + "/" + MemoryVaultPaths.domainBriefName
            let text = briefText(domain: domain)
            guard (try? files.read(path)) != text else { continue }
            do {
                try files.write(Data(text.utf8), to: path, target: .domainBrief, config: vaultConfig, exclusive: false)
                written.append(path)
            } catch {
                failed.append(path)
                SafeLog.warn("Memory: domain brief not written: \(SafeLog.sanitize(error.localizedDescription))")
            }
        }
        return (written, failed)
    }

    // MARK: Generator

    /// Claims generation for this Mac (§ 12). Called at bind when no Mac has
    /// it, or after the user confirms a takeover. Rewrites only `generator`.
    public func claimGenerator() throws {
        guard reloadVaultConfig() else { throw MemoryVaultWriteError("The vault is not available.") }
        var config = vaultConfig
        guard config.generator != configuration.deviceID else { return }
        config.generator = configuration.deviceID
        try files.write(config.encoded(), to: MemoryVaultPaths.configPath, target: .config, config: vaultConfig, exclusive: false)
        reloadVaultConfig()
    }

    // MARK: Workbench

    public func overview(recentLimit: Int = 30) -> MemoryOverview {
        let visible = records().filter { $0.folderClass != .system }
        func row(_ record: MemoryNoteRecord) -> MemoryOverview.Row {
            MemoryOverview.Row(
                id: record.handle, title: record.title, path: record.path, kind: record.kind,
                scope: record.scope, status: record.status,
                trust: MemoryFormatting.trust(for: record, clock: clock).tag,
                updated: record.updated, link: link(record.path), pinned: record.pinned
            )
        }
        let live = visible.filter { $0.statusValue != .archived }
        let recent = live.sorted {
            (clock.parse($0.updated) ?? .distantPast, $0.path) > (clock.parse($1.updated) ?? .distantPast, $1.path)
        }
        let review = review(limit: 200)
        return MemoryOverview(
            noteCount: visible.count,
            recent: recent.prefix(recentLimit).map(row),
            pinned: live.filter(\.pinned).map(row),
            review: review.entries,
            reviewCounts: review.counts,
            lastFullScan: state.lastFullScan,
            lastBrief: state.lastBrief,
            isGenerator: isGenerator,
            generatorDevice: vaultConfig.generator
        )
    }
}

extension MemoryNoteRecord {
    /// The user hub (`user/preferences.md`, § 3): a hub that holds standing
    /// preferences rather than a project's state.
    var isUserHub: Bool { isHub && path.hasPrefix("user/") }
}
