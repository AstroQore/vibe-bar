import Foundation

public actor ServiceStatusClient {
    private let session: URLSession

    /// Every provider publishes its day buckets in UTC, so all of the day
    /// math here shares one calendar rather than each parser building its own.
    private nonisolated static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetch(
        tool: ToolType,
        dayCount: Int = 90,
        now: Date = Date()
    ) async throws -> ServiceStatusSnapshot {
        switch tool {
        case .codex:  return try await fetchOpenAI(dayCount: dayCount, now: now)
        case .claude:
            async let current = fetchClassicStatuspage(tool: .claude, dayCount: dayCount, now: now)
            let metrics = try? await fetchJSON(ClaudeAvailability.self,
                from: URL(string: "https://assets.claude.ai/statuspage/availability.json")!)
            let base = try await current
            return metrics?.project(base, days: dayCount) ?? base
        case .gemini, .antigravity:
            // Both Gemini and Antigravity live under the same Google
            // Apps Status product (id `npdyhgECDJ6tB66MxXyo` =
            // "Gemini"), so they share one feed.
            return try await fetchGoogleAppsStatus(tool: tool, dayCount: dayCount, now: now)
        case .grok:
            return try await fetchXAIStatus(dayCount: dayCount, now: now)
        case .cursor:
            return try await fetchClassicStatuspage(tool: .cursor, dayCount: dayCount, now: now)
        case .muse:
            return try await fetchMetaModelAPIStatus(now: now)
        case .devin:
            return try await fetchClassicStatuspage(tool: .devin, dayCount: dayCount, now: now)
        case .mistralVibe:
            return try await fetchRootlyStatus(tool: .mistralVibe, dayCount: dayCount, now: now)
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            // Misc providers don't expose known machine-readable status APIs.
            // `tool.supportsStatusPage` is `false` for all of them, and
            // upstream callers should already be filtering to primary
            // tools via `tool.supportsStatusPage` before reaching here.
            // We return an empty `none`-indicator snapshot rather than
            // throwing so any straggler call site fails closed instead
            // of crashing.
            return ServiceStatusSnapshot(
                tool: tool,
                indicator: .none,
                // A diagnostic marker, not rendered copy: `supportsStatusPage`
                // is false for every tool in this list, so no surface reaches
                // this snapshot. Left in English deliberately — translating a
                // string only a developer can ever see buys nothing.
                description: "Status page polling is not supported for this provider.",
                updatedAt: now,
                groups: [],
                components: [],
                recentIncidents: []
            )
        }
    }

    // MARK: - xAI Status (HTML status.x.ai)

    /// The lazy showcase endpoint's own batch limit, from the loader script.
    private static let statuspageShowcaseBatchLimit = 60
    /// Wall clock for the whole history read. `timeoutInterval` only measures
    /// silence, so a slow trickle would otherwise hold the current status and
    /// the incident feed — both already fetched — behind an optional extra.
    private static let statuspageShowcaseDeadline: Duration = .seconds(12)

    private func fetchXAIStatus(dayCount: Int, now: Date) async throws -> ServiceStatusSnapshot {
        let xml = try await fetchHTML(url: URL(string: "https://status.x.ai/feed.xml")!)
        return try Self.parseUnifiedXAI(xml, dayCount: dayCount, now: now)
    }

    nonisolated static func parseUnifiedXAI(_ xml: String, dayCount: Int, now: Date) throws -> ServiceStatusSnapshot {
        let feed = XAIStatusFeed()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = feed
        guard parser.parse(), !feed.items.isEmpty else { throw ServiceStatusError.badResponse }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        var incidents: [String: IncidentSummary] = [:]
        var byService: [String: [IncidentSummary]] = [:]
        for item in feed.items {
            guard let title = item["title"], title.hasPrefix("["), let end = title.firstIndex(of: "]"),
                  let id = item["guid"], !id.isEmpty, let raw = item["pubDate"], let start = clock.date(from: raw),
                  let details = item["description"], let link = item["link"].flatMap(URL.init(string:)),
                  link.scheme == "https", link.host == "status.x.ai" else { continue }
            var service = String(title[title.index(after: title.startIndex)..<end])
            guard !service.isEmpty else { continue }
            if service == "Grok Build: Review Agents (Bugbot)" { service = "Grok Build: Review Agents" }
            if service == "Grok (Build)" { service = "Grok Build" }
            let resolved = details.range(of: "Resolved: ").flatMap {
                clock.date(from: String(details[$0.upperBound...].prefix(while: { $0 != "<" })))
            }
            let finished = details.contains("Status: RESOLVED")
            let impact: IncidentImpact = details.contains("Severity: outage") ? .major : .minor
            let incident = IncidentSummary(id: id, name: String(title[title.index(after: end)...]).trimmingCharacters(in: .whitespaces),
                impact: impact, createdAt: start, resolvedAt: finished ? (resolved ?? start) : nil, url: link)
            byService[service, default: []].append(incident)
            incidents[id] = incident
        }
        guard !byService.isEmpty else { throw ServiceStatusError.badResponse }
        let groups = ["Grok Build", "Grok Bot", "Grok", "Grok API", "Origin", "Accounts and Billing",
                      "Websites", "Third-party Model Providers"]
        var sections: [ServiceComponentGroup] = []
        var components: [ServiceComponentSummary] = []
        for group in groups {
            let key = "xai/" + group
            let names = byService.keys.filter { $0 == group || $0.hasPrefix(group + ": ") }.sorted()
            guard !names.isEmpty else { continue }
            sections.append(.init(id: key, name: group))
            for name in names {
                let reports = byService[name] ?? []
                let active = reports.filter { !$0.isResolved }
                let status: ComponentStatusLevel = active.isEmpty ? .operational :
                    (active.contains { $0.impact == .major } ? .majorOutage : .degradedPerformance)
                let impacts = reports.map { (start: $0.createdAt, end: $0.resolvedAt ?? now, impact: $0.impact) }
                // An incident feed establishes days with reports, not a measured uptime percentage.
                components.append(.init(id: "xai/" + name, name: name == group ? group : String(name.dropFirst(group.count + 2)),
                    status: status, groupId: key, uptimePercent: nil,
                    recentDays: buildDayBuckets(from: impacts, dayCount: min(90, max(0, dayCount)), now: now)))
            }
        }
        guard let worst = components.map(\.status).max(by: { $0.severity < $1.severity })
        else { throw ServiceStatusError.badResponse }
        return ServiceStatusSnapshot(tool: .grok, indicator: xAIIndicator(for: worst), description: "",
            updatedAt: now, groups: sections, components: components,
            recentIncidents: Array(incidents.values.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }.prefix(4)))
    }

    nonisolated static func parseXAIStatusPages(
        tool: ToolType,
        overviewHTML: String,
        componentPages: [(id: String, name: String, url: URL, html: String)],
        dayCount: Int,
        now: Date
    ) -> ServiceStatusSnapshot {
        let parsedComponents = componentPages.map { page in
            parseXAIComponentPage(
                id: page.id,
                name: page.name,
                url: page.url,
                html: page.html,
                dayCount: dayCount,
                now: now
            )
        }
        let detailedComponents = parsedComponents.map(\.component)
        let detailedNames = Set(detailedComponents.map { xAISlug($0.name) })
        // Every component page is an independent request. Keep the richer
        // history for pages that succeeded, then backfill any failed request
        // from the all-components overview so its outage status is not lost.
        let overviewFallbacks = parseXAIOverviewComponents(
            overviewHTML,
            dayCount: dayCount,
            now: now
        ).filter { !detailedNames.contains(xAISlug($0.name)) }
        let components = detailedComponents + overviewFallbacks

        let recentIncidents = parsedComponents
            .flatMap(\.incidents)
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(4)
            .map { $0 }

        let worstStatus = components.map(\.status).max { $0.severity < $1.severity } ?? .operational
        let indicator = xAIIndicator(for: worstStatus)

        // Every incident this parser emits comes from a "Resolved · Duration:"
        // row, so `resolvedAt` is never nil and an empty result means there
        // were no incidents at all.
        let updatedAt = recentIncidents.compactMap(\.resolvedAt).max() ?? now

        return ServiceStatusSnapshot(
            tool: tool,
            indicator: indicator,
            // status.x.ai publishes component tiles and nothing that reads
            // like a sentence, so there is no provider wording to carry.
            // Empty, not our own summary: `description` is persisted, and a
            // translated string cached here would outlive a language change.
            // `effectiveDescription` derives our words on read.
            description: "",
            updatedAt: updatedAt,
            groups: [],
            components: components,
            recentIncidents: Array(recentIncidents)
        )
    }

    private nonisolated static func parseXAIComponentPage(
        id: String,
        name: String,
        url: URL,
        html: String,
        dayCount: Int,
        now: Date
    ) -> (component: ServiceComponentSummary, incidents: [IncidentSummary]) {
        let lines = visibleTextLines(fromHTML: html)
        let status = xAIComponentStatus(from: lines)
        let incidents = parseXAIIncidents(
            text: lines.joined(separator: " "),
            componentId: id,
            url: url
        )
        let dayBuckets = buildDayBuckets(
            from: incidents.map { incident in
                (start: incident.createdAt, end: incident.resolvedAt ?? now, impact: incident.impact)
            },
            dayCount: dayCount,
            now: now
        )
        let component = ServiceComponentSummary(
            id: id,
            name: name,
            status: status,
            groupId: nil,
            uptimePercent: computeUptime(dayBuckets),
            recentDays: dayBuckets
        )
        return (component, incidents)
    }

    private nonisolated static func parseXAIOverviewComponents(
        _ html: String,
        dayCount: Int,
        now: Date
    ) -> [ServiceComponentSummary] {
        let lines = visibleTextLines(fromHTML: html)
        // The overview lists one row per service as "<name> <word>", so the
        // trailing vocabulary word is the status and everything before it is
        // the name.
        let services = lines.compactMap { line -> (name: String, status: ComponentStatusLevel)? in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            guard let token = xAIStatusVocabulary.first(where: {
                $0.endsAnOverviewRow && lowered.hasSuffix(" \($0.token)")
            }) else { return nil }
            let name = String(trimmed.dropLast(token.token.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return (name, token.level)
        }
        return services.map { service in
            ServiceComponentSummary(
                id: xAISlug(service.name),
                name: service.name,
                status: service.status,
                groupId: nil,
                uptimePercent: nil,
                recentDays: []
            )
        }
    }

    private nonisolated static func parseXAIIncidents(
        text: String,
        componentId: String,
        url: URL
    ) -> [IncidentSummary] {
        let normalized = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let pattern = #"([A-Z][a-z]{2} \d{1,2}, \d{4}, \d{2}:\d{2} [AP]M UTC)\s+(.+?)\s+Resolved\s+·\s+Duration:\s+(.+?)\s+·\s+(info|disruption|outage)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        var incidents: [IncidentSummary] = []
        regex.enumerateMatches(in: normalized, options: [], range: range) { match, _, _ in
            guard let match,
                  let dateRange = Range(match.range(at: 1), in: normalized),
                  let nameRange = Range(match.range(at: 2), in: normalized),
                  let durationRange = Range(match.range(at: 3), in: normalized),
                  let impactRange = Range(match.range(at: 4), in: normalized),
                  let createdAt = parseXAIStatusDate(String(normalized[dateRange]))
            else { return }
            let name = String(normalized[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let impact = xAIIncidentImpact(String(normalized[impactRange]))
            let duration = parseXAIDuration(String(normalized[durationRange]))
            incidents.append(
                IncidentSummary(
                    id: "\(componentId)-\(Int(createdAt.timeIntervalSince1970))-\(xAISlug(name))",
                    name: name,
                    impact: impact,
                    createdAt: createdAt,
                    resolvedAt: createdAt.addingTimeInterval(duration),
                    url: url
                )
            )
        }
        return incidents
    }

    nonisolated static func parseXAIStatusDate(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "MMM d, yyyy, hh:mm a 'UTC'"
        return formatter.date(from: raw)
    }

    /// Sum of every "<number> <unit>" the duration text spells out. An
    /// unparseable duration is 0 — the caller only ever adds it to the
    /// incident's start, so an unresolvable text and a zero-length incident
    /// are the same answer.
    nonisolated static func parseXAIDuration(_ raw: String) -> TimeInterval {
        let pattern = #"(\d+(?:\.\d+)?)\s*(days?|hours?|minutes?|seconds?)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return 0
        }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        var total: TimeInterval = 0
        regex.enumerateMatches(in: raw, options: [], range: range) { match, _, _ in
            guard let match,
                  let valueRange = Range(match.range(at: 1), in: raw),
                  let unitRange = Range(match.range(at: 2), in: raw),
                  let value = Double(raw[valueRange]),
                  value.isFinite,
                  value >= 0
            else { return }
            let unit = raw[unitRange].lowercased()
            let multiplier: TimeInterval
            if unit.hasPrefix("day") {
                multiplier = 86_400
            } else if unit.hasPrefix("hour") {
                multiplier = 3_600
            } else if unit.hasPrefix("minute") {
                multiplier = 60
            } else {
                multiplier = 1
            }
            total += value * multiplier
        }
        return total
    }

    private struct XAIStatusToken {
        let token: String
        let level: ComponentStatusLevel
        /// Most tokens are phrases matched anywhere in a component page's
        /// prose. The two halves of the available/unavailable pair are not:
        /// "available" is a suffix of "unavailable", so they only count as a
        /// line's final word.
        let matchesAnywhere: Bool
        /// Also part of the vocabulary that terminates an all-components
        /// overview row.
        let endsAnOverviewRow: Bool

        init(
            _ token: String,
            _ level: ComponentStatusLevel,
            matchesAnywhere: Bool = true,
            endsAnOverviewRow: Bool = false
        ) {
            self.token = token
            self.level = level
            self.matchesAnywhere = matchesAnywhere
            self.endsAnOverviewRow = endsAnOverviewRow
        }

        func matches(_ line: String) -> Bool {
            matchesAnywhere
                ? line.contains(token)
                : (line == token || line.hasSuffix(" \(token)"))
        }
    }

    /// status.x.ai writes health as prose rather than a machine-readable
    /// status, and the same vocabulary appears on the per-component pages and
    /// on the all-components overview. **Order is load-bearing** — the first
    /// hit wins, so the specific phrasings must precede the bare words they
    /// contain ("service unavailable" before "unavailable") and "maintenance"
    /// / "degraded" must precede "available", or "Under maintenance —
    /// service available shortly" would read as fully operational.
    private nonisolated static let xAIStatusVocabulary: [XAIStatusToken] = [
        XAIStatusToken("service fully operational", .operational),
        XAIStatusToken("not aware of any issues", .operational),
        XAIStatusToken("major outage", .majorOutage),
        XAIStatusToken("service unavailable", .majorOutage),
        XAIStatusToken("unavailable", .majorOutage, matchesAnywhere: false, endsAnOverviewRow: true),
        XAIStatusToken("partial outage", .partialOutage),
        XAIStatusToken("maintenance", .underMaintenance, endsAnOverviewRow: true),
        XAIStatusToken("degraded", .degradedPerformance, endsAnOverviewRow: true),
        XAIStatusToken("disruption", .degradedPerformance),
        XAIStatusToken("available", .operational, matchesAnywhere: false, endsAnOverviewRow: true)
    ]

    private nonisolated static func xAIComponentStatus(from lines: [String]) -> ComponentStatusLevel {
        // Status appears before Past Issues. Parse each visible line in order
        // so a historical incident cannot override the current status.
        for rawLine in lines.prefix(12) {
            let line = rawLine.lowercased()
            if let hit = xAIStatusVocabulary.first(where: { $0.matches(line) }) {
                return hit.level
            }
        }
        return .operational
    }

    private nonisolated static func xAIIncidentImpact(_ raw: String) -> IncidentImpact {
        switch raw.lowercased() {
        case "outage": return .critical
        case "disruption": return .minor
        case "info": return .minor
        default: return .minor
        }
    }

    private nonisolated static func xAIIndicator(for status: ComponentStatusLevel) -> StatusIndicator {
        switch status {
        case .operational: return .none
        case .underMaintenance: return .maintenance
        case .degradedPerformance: return .minor
        case .partialOutage: return .major
        case .majorOutage: return .critical
        }
    }

    /// One fragment's text, with tags and the entities these pages use removed.
    nonisolated static func strippingTags(_ fragment: String) -> String {
        fragment
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func visibleTextLines(fromHTML html: String) -> [String] {
        var text = html
            .replacingOccurrences(of: "(?is)<script.*?</script>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?is)<style.*?</style>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&middot;", with: "·")
            .replacingOccurrences(of: "&#183;", with: "·")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        text = text.replacingOccurrences(of: "\\s*\\n\\s*", with: "\n", options: .regularExpression)
        return text
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private nonisolated static func xAISlug(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return raw.lowercased().unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        .reduce(into: "") { result, ch in
            if ch == "-", result.last == "-" { return }
            result.append(ch)
        }
        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    // MARK: - Google Apps Status (incidents.json + products.json)

    /// Product id for Gemini on Google's Workspace Status dashboard.
    /// Confirmed against `https://www.google.com/appsstatus/dashboard/products.json`
    /// on 2026-05-22. Gemini Web and AntiGravity currently share this
    /// Google status product entry — Google hasn't split them out.
    private static let googleGeminiProductId = "npdyhgECDJ6tB66MxXyo"
    private static let googleIncidentsURL = URL(string: "https://www.google.com/appsstatus/dashboard/incidents.json")!

    private func fetchGoogleAppsStatus(
        tool: ToolType,
        dayCount: Int,
        now: Date
    ) async throws -> ServiceStatusSnapshot {
        let raw = try await fetchJSON([GoogleAppsIncident].self, from: Self.googleIncidentsURL)
        let geminiIncidents = raw.filter { incident in
            if incident.service_key == Self.googleGeminiProductId { return true }
            return incident.affected_products?.contains(where: { $0.id == Self.googleGeminiProductId }) ?? false
        }

        let impacts: [(start: Date, end: Date, impact: IncidentImpact)] = geminiIncidents.compactMap { incident in
            guard let start = ServiceStatusClient.flexibleDate(from: incident.begin) else { return nil }
            let end = incident.end.flatMap(ServiceStatusClient.flexibleDate(from:)) ?? now
            return (start: start, end: end, impact: ServiceStatusClient.googleStatusImpact(incident))
        }

        let perDay = Self.buildDayBuckets(from: impacts, dayCount: dayCount, now: now)
        let uptime = Self.computeUptime(perDay)

        // The component summary for the dedicated card. Google's feed
        // doesn't expose per-subsystem health, so the single "Gemini"
        // component reflects the worst recent impact.
        let currentImpact = perDay.last?.worstImpact ?? .none
        let component = ServiceComponentSummary(
            id: Self.googleGeminiProductId,
            name: tool == .antigravity ? "Antigravity (shared Gemini status)" : "Gemini",
            status: currentImpact.componentStatus,
            groupId: nil,
            uptimePercent: uptime,
            recentDays: perDay
        )

        let recent: [IncidentSummary] = geminiIncidents
            .compactMap { incident -> (Date, IncidentSummary)? in
                guard let createdAt = ServiceStatusClient.flexibleDate(from: incident.created ?? incident.begin) else {
                    return nil
                }
                let resolvedAt = incident.end.flatMap(ServiceStatusClient.flexibleDate(from:))
                let summary = IncidentSummary(
                    id: incident.id,
                    name: incident.external_desc ?? incident.service_name ?? "Gemini incident",
                    impact: ServiceStatusClient.googleStatusImpact(incident),
                    createdAt: createdAt,
                    resolvedAt: resolvedAt,
                    url: incident.uri.flatMap { URL(string: "https://www.google.com/appsstatus/dashboard/\($0)") }
                )
                return (createdAt, summary)
            }
            .sorted { $0.0 > $1.0 }
            .prefix(4)
            .map { $0.1 }

        let topIndicator = currentImpact.indicator

        let mostRecentUpdate = geminiIncidents
            .compactMap { incident -> Date? in
                if let when = incident.most_recent_update?.when {
                    return ServiceStatusClient.flexibleDate(from: when)
                }
                return ServiceStatusClient.flexibleDate(from: incident.modified ?? incident.created ?? incident.begin)
            }
            .max() ?? now

        return ServiceStatusSnapshot(
            tool: tool,
            indicator: topIndicator,
            // The Google Apps Status feed carries incidents, not a
            // page-level blurb. Same reasoning as the xAI branch above:
            // leave it empty and let `effectiveDescription` say it.
            description: "",
            updatedAt: mostRecentUpdate,
            groups: [],
            components: [component],
            recentIncidents: Array(recent)
        )
    }

    private nonisolated static func googleStatusImpact(_ incident: GoogleAppsIncident) -> IncidentImpact {
        // Google publishes a free-text `status_impact` plus a
        // `severity` enum (low / medium / high / critical). Use
        // severity primarily; fall back to status_impact heuristics.
        switch incident.severity?.lowercased() {
        case "critical": return .critical
        case "high":     return .major
        case "medium":   return .minor
        case "low":      return .minor
        default: break
        }
        let impact = incident.status_impact?.uppercased() ?? ""
        if impact.contains("DISRUPT") || impact.contains("OUTAGE") { return .critical }
        if impact.contains("DEGRADED") || impact.contains("DELAY")  { return .minor }
        if impact.contains("MAINTENANCE") { return .maintenance }
        return .minor
    }

    // MARK: - Rootly status pages (Mistral AI)

    /// Mistral AI moved from Checkly to Rootly in 2026-09. Rootly publishes
    /// the page state as JSON — the same `{indicator, description}` shape
    /// Statuspage uses — but leaves the services, their 90-day bars and their
    /// uptime percentages in the page's own HTML, so both are read. The HTML
    /// is best-effort, as every history scrape here is.
    private func fetchRootlyStatus(tool: ToolType, dayCount: Int, now: Date) async throws -> ServiceStatusSnapshot {
        let statusData = try? await fetchData(url: Self.rootlyStatusURL(for: tool))
        let html = try? await fetchHTML(url: tool.statusPageURL)
        try Task.checkCancellation()
        let status = statusData.flatMap {
            try? Self.rootlyDecoder.decode(RootlyStatusPageParser.StatusDTO.self, from: $0)
        }
        guard html != nil || status != nil else { throw ServiceStatusError.badResponse }
        return try RootlyStatusPageParser.snapshot(
            tool: tool,
            html: html ?? "",
            status: status,
            dayCount: dayCount,
            now: now
        )
    }

    static func rootlyStatusURL(for tool: ToolType) -> URL {
        URL(string: tool.statusPageURL.absoluteString + "api/v1/status.json")!
    }

    private static let rootlyDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = ServiceStatusClient.flexibleDate(from: raw) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unrecognized date")
        }
        return decoder
    }()



    private func fetchData(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Vibe Bar/1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await HTTPResponseLimit.boundedData(from: session, for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ServiceStatusError.badResponse
        }
        return data
    }

    // MARK: - Meta Model API status (api.meta.ai/v1/status)

    /// Meta's own, unauthenticated status endpoint for the Model API that
    /// Muse Code talks to (`https://api.meta.ai/v1`). A trailing slash turns
    /// it into a 401, so the URL is spelled exactly.
    static let metaModelAPIStatusURL = URL(string: "https://api.meta.ai/v1/status")!

    private func fetchMetaModelAPIStatus(now: Date) async throws -> ServiceStatusSnapshot {
        var request = URLRequest(url: Self.metaModelAPIStatusURL)
        request.timeoutInterval = 8
        request.setValue("Vibe Bar/1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await HTTPResponseLimit.boundedData(from: session, for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ServiceStatusError.badResponse
        }
        return try Self.parseMetaModelAPIStatus(data: data, now: now)
    }

    /// The whole page in one object: a service-wide `service_status`, an
    /// optional per-model list and an incident history. Every field is read
    /// as optional and every date as a string first — today the endpoint
    /// sends `"updated_at": ""`, which a date decoder would reject outright.
    ///
    /// No uptime and no day strip: an incident carries a date and nothing
    /// else, so there is no duration to subtract and a 90-day all-green
    /// strip would claim history the feed never published.
    nonisolated static func parseMetaModelAPIStatus(data: Data, now: Date) throws -> ServiceStatusSnapshot {
        let page: MetaModelAPIStatus
        do {
            page = try JSONDecoder().decode(MetaModelAPIStatus.self, from: data)
        } catch {
            throw ServiceStatusError.badResponse
        }
        // Every field is optional, so a 2xx error body decodes too. Without
        // any health signal there is nothing to show, and a green row would
        // replace the last real status.
        let hasModelStatus = (page.model_statuses ?? []).contains { nonEmpty($0.id) != nil && nonEmpty($0.status) != nil }
        guard page.is_alive != nil || nonEmpty(page.service_status) != nil || hasModelStatus else {
            throw ServiceStatusError.badResponse
        }
        var serviceLevel = metaComponentStatus(page.service_status)
        if page.is_alive == false {
            serviceLevel = .majorOutage
        }
        var components = [
            ServiceComponentSummary(id: "model-api", name: "Model API", status: serviceLevel)
        ]
        for model in page.model_statuses ?? [] {
            guard let id = nonEmpty(model.id) else { continue }
            components.append(ServiceComponentSummary(
                id: "model:\(id)", name: id, status: metaComponentStatus(model.status)
            ))
        }
        let worst = components.max { $0.status.severity < $1.status.severity }?.status ?? .operational

        let incidents: [IncidentSummary] = (page.incident_history ?? [])
            .compactMap { incident -> IncidentSummary? in
                guard let raw = nonEmpty(incident.date), let day = metaIncidentDate(raw),
                      let name = nonEmpty(incident.title) ?? nonEmpty(incident.message)
                else { return nil }
                let status = incident.status?.lowercased() ?? ""
                let resolved = status.contains("resolv") || status.contains("complet")
                return IncidentSummary(
                    id: "meta:\(raw):\(name)",
                    name: name,
                    // `status` is the incident's lifecycle ("resolved"), so
                    // the severity has to come from what it says happened.
                    impact: metaIncidentImpact(
                        [incident.title, incident.message, incident.status]
                            .compactMap { $0?.lowercased() }
                            .joined(separator: " ")
                    ),
                    createdAt: day,
                    resolvedAt: resolved ? day : nil,
                    url: ToolType.muse.statusPageURL
                )
            }
            .sorted { $0.createdAt > $1.createdAt }

        return ServiceStatusSnapshot(
            tool: .muse,
            indicator: xAIIndicator(for: worst),
            // Meta's own words, verbatim; empty when all is well.
            description: nonEmpty(page.service_message) ?? "",
            updatedAt: nonEmpty(page.updated_at).flatMap(flexibleDate(from:)) ?? now,
            groups: [],
            components: components,
            recentIncidents: Array(incidents.prefix(4))
        )
    }

    private struct MetaModelAPIStatus: Decodable {
        let is_alive: Bool?
        let service_status: String?
        let service_message: String?
        let updated_at: String?
        let model_statuses: [Model]?
        let incident_history: [Incident]?

        struct Model: Decodable {
            let id: String?
            let status: String?
        }

        struct Incident: Decodable {
            let date: String?
            let title: String?
            let status: String?
            let message: String?
        }
    }

    /// Documented values are `operational`, `degraded` and `outage`; anything
    /// else is matched by keyword so a new spelling degrades to the nearest
    /// level instead of reading as healthy.
    private nonisolated static func metaComponentStatus(_ raw: String?) -> ComponentStatusLevel {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if value.isEmpty || value == "operational" || value == "ok" { return .operational }
        if value.contains("maint") { return .underMaintenance }
        if value.contains("partial") { return .partialOutage }
        if value.contains("outage") || value.contains("down") { return .majorOutage }
        return .degradedPerformance
    }

    private nonisolated static func metaIncidentImpact(_ text: String) -> IncidentImpact {
        if text.contains("maint") { return .maintenance }
        if text.contains("outage") || text.contains("down") { return .major }
        return .minor
    }

    /// Incident dates are calendar days (`2026-09-01`); a full timestamp is
    /// accepted too.
    private nonisolated static func metaIncidentDate(_ raw: String) -> Date? {
        if let date = flexibleDate(from: raw) { return date }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: raw)
    }

    private nonisolated static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    // MARK: - Classic Statuspage (summary/incidents + embedded uptimeData)

    /// Classic Statuspage-hosted providers (status.claude.com,
    /// status.cursor.com, www.devinstatus.com) all publish the same shapes:
    /// `summary.json` for current component health and page indicator,
    /// `incidents.json` for the incident feed, and the 90-day per-component
    /// outage history — which the v2 JSON APIs never expose — in the status
    /// page itself. A page that skips the history renders empty gray strips
    /// with no uptime percentage.
    ///
    /// The history used to be one `window.uptimeData` blob inlined in the
    /// HTML. Statuspage's lazy showcase (its own comment calls it STATUS-801)
    /// now ships the page without that blob: each component renders a
    /// `data-uptime-lazy="<code>"` placeholder, and the bars come from
    /// `GET /uptime_showcase?components=<codes>`, which answers with the same
    /// `{code: {component, days}}` timelines. Read the inline blob when a page
    /// still has one, then ask the endpoint for whatever it did not cover.
    private func fetchClassicStatuspage(
        tool: ToolType,
        dayCount: Int,
        now: Date
    ) async throws -> ServiceStatusSnapshot {
        let summary = try await fetchJSON(SummaryDTO.self, from: tool.statusSummaryAPI)
        let incidentsDTO = try await fetchJSON(IncidentsDTO.self, from: tool.statusIncidentsAPI)
        // The history blob is a scrape of a page we don't control, so treat it
        // as best-effort: a redesign or a blocked HTML request must still
        // leave the current status and the incident feed usable.
        let html = try? await fetchHTML(url: tool.statusPageURL)
        // `try?` must not swallow a cancelled refresh into a history-less
        // "success"; only ordinary scrape failures are best-effort.
        try Task.checkCancellation()
        var uptimeMap = html.map { Self.parseStatuspageUptimeData(html: $0) } ?? [:]
        if let html {
            let lazyCodes = Self.parseStatuspageLazyCodes(html: html).filter { uptimeMap[$0] == nil }
            if !lazyCodes.isEmpty {
                let fetched = await fetchStatuspageShowcase(tool: tool, codes: lazyCodes)
                try Task.checkCancellation()
                uptimeMap.merge(fetched) { existing, _ in existing }
            }
        }

        // Grouped pages (a `group: true` row owns the `group_id` children);
        // claude.com and cursor.com are both flat today, so this yields [].
        let groups = summary.components.compactMap { raw -> ServiceComponentGroup? in
            guard raw.group == true else { return nil }
            return ServiceComponentGroup(id: raw.id, name: raw.name)
        }

        var components: [ServiceComponentSummary] = []
        for raw in summary.components where raw.group != true {
            // A missing history entry means the scrape didn't cover this
            // component. Leave uptime nil instead of synthesizing a 90-day
            // all-green wall that the official page would contradict.
            let rawDays = uptimeMap[raw.id]?.days
            components.append(
                ServiceComponentSummary(
                    id: raw.id,
                    name: raw.name,
                    status: raw.status,
                    groupId: raw.group_id,
                    uptimePercent: rawDays.map { Self.computeStatuspageUptime($0, dayCount: dayCount) },
                    recentDays: rawDays.map {
                        Self.buildStatuspageDays(from: $0, dayCount: dayCount, now: now)
                    } ?? []
                )
            )
        }

        let recent = incidentsDTO.incidents
            .sorted { $0.created_at > $1.created_at }
            .prefix(4)
            .map {
                IncidentSummary(
                    id: $0.id,
                    name: $0.name,
                    impact: $0.impact,
                    createdAt: $0.created_at,
                    resolvedAt: $0.resolved_at,
                    url: $0.shortlink
                )
            }

        return ServiceStatusSnapshot(
            tool: tool,
            indicator: summary.status.indicator,
            description: summary.status.description,
            updatedAt: summary.page.updated_at,
            groups: groups,
            components: components,
            recentIncidents: Array(recent)
        )
    }

    // MARK: - OpenAI (incident.io with embedded streaming chunks)

    private func fetchOpenAI(dayCount: Int, now: Date) async throws -> ServiceStatusSnapshot {
        let html = (try? await fetchHTML(url: ToolType.codex.statusPageURL)) ?? ""
        try Task.checkCancellation()
        let summary = try await fetchJSON(SummaryDTO.self, from: ToolType.codex.statusSummaryAPI)
        let componentsDTO = try await fetchJSON(ComponentsDTO.self, from: ToolType.codex.statusComponentsAPI)
        let incidentsDTO = try await fetchJSON(IncidentsDTO.self, from: ToolType.codex.statusIncidentsAPI)

        let history = Self.openAIHistory(html: html, now: now)
        let groups = history.groups
        var components: [ServiceComponentSummary] = []
        for raw in componentsDTO.components {
            let groupId = history.members[raw.id] ?? raw.group_id
            let uptime = history.rates[raw.id]
            let impacts = history.impacts[raw.id] ?? []
            // Missing history is unknown. A sub-100 rate without any
            // matching intervals is also insufficient to paint a green strip.
            let perDay = impacts.isEmpty && uptime != 100 ? [] :
                Self.buildDayBuckets(from: impacts, dayCount: dayCount, now: now)
            components.append(
                ServiceComponentSummary(
                    id: raw.id,
                    name: raw.name,
                    status: raw.status,
                    groupId: groupId,
                    uptimePercent: uptime,
                    recentDays: perDay
                )
            )
        }

        let recent = incidentsDTO.incidents
            .sorted { $0.created_at > $1.created_at }
            .prefix(4)
            .map {
                IncidentSummary(
                    id: $0.id,
                    name: $0.name,
                    impact: $0.impact,
                    createdAt: $0.created_at,
                    resolvedAt: $0.resolved_at,
                    url: $0.shortlink
                )
            }

        return ServiceStatusSnapshot(
            tool: .codex,
            indicator: summary.status.indicator,
            description: summary.status.description,
            updatedAt: summary.page.updated_at,
            groups: groups,
            components: components,
            recentIncidents: Array(recent)
        )
    }

    // MARK: - HTML / JSON fetch primitives

    private func fetchHTML(url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await HTTPResponseLimit.boundedData(from: session, for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            throw ServiceStatusError.badResponse
        }
        return text
    }

    private func fetchJSON<T: Decodable>(_ type: T.Type, from url: URL) async throws -> T {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Vibe Bar/1", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await HTTPResponseLimit.boundedData(from: session, for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ServiceStatusError.badResponse
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = ServiceStatusClient.flexibleDate(from: raw) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unrecognized date string \(raw)"
            )
        }
        return try decoder.decode(T.self, from: data)
    }

    // MARK: - Day bucket helpers

    private nonisolated static func buildDayBuckets(
        from impacts: [(start: Date, end: Date, impact: IncidentImpact)],
        dayCount: Int,
        now: Date
    ) -> [DayUptime] {
        let today = calendar.startOfDay(for: now)
        var bucket: [Date: IncidentImpact] = [:]
        guard dayCount > 0 else { return [] }
        let first = calendar.date(byAdding: .day, value: 1 - dayCount, to: today) ?? today
        for entry in impacts where entry.end >= first && entry.start <= now {
            let start = max(first, calendar.startOfDay(for: entry.start))
            let end = calendar.startOfDay(for: entry.end)
            var d = start
            while d <= end {
                if let existing = bucket[d] {
                    if entry.impact.severity > existing.severity {
                        bucket[d] = entry.impact
                    }
                } else {
                    bucket[d] = entry.impact
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: d) else { break }
                d = next
                if d > today { break }
            }
        }
        var result: [DayUptime] = []
        for offset in stride(from: dayCount - 1, through: 0, by: -1) {
            guard let d = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            result.append(DayUptime(date: d, worstImpact: bucket[d]))
        }
        return result
    }

    private nonisolated static func buildStatuspageDays(
        from days: [StatuspageDay],
        dayCount: Int,
        now: Date
    ) -> [DayUptime] {
        let today = calendar.startOfDay(for: now)
        var byDate: [Date: IncidentImpact?] = [:]
        for day in days {
            guard let parsed = parseDate(day.date) else { continue }
            let key = calendar.startOfDay(for: parsed)
            byDate[key] = statuspageOutageImpact(day.outages)
        }
        var result: [DayUptime] = []
        for offset in stride(from: dayCount - 1, through: 0, by: -1) {
            guard let d = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let value = byDate[d] ?? nil
            result.append(DayUptime(date: d, worstImpact: value))
        }
        return result
    }

    private nonisolated static func statuspageOutageImpact(_ outages: [String: Int]) -> IncidentImpact? {
        if outages.isEmpty { return nil }
        // Statuspage codes: m = minor (degraded), p = partial outage, M/c = major/critical, n = none
        if outages["c"] != nil || outages["M"] != nil { return .critical }
        if outages["p"] != nil { return .major }
        if outages["m"] != nil { return .minor }
        if outages["n"] != nil { return nil }
        return .minor  // unknown code, conservative
    }

    private nonisolated static func parseDate(_ raw: String) -> Date? {
        flexibleDate(from: raw) ?? dayFormatter.date(from: raw)
    }

    /// Made once: a status page has a date for every day of every component,
    /// and making formatters for each kept a core busy for seconds. They are
    /// only read after creation, which all three support from any thread.
    nonisolated(unsafe) private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
    nonisolated(unsafe) private static let fractionalDateTime: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) private static let internetDateTime: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private nonisolated static func computeUptime(_ days: [DayUptime]) -> Double {
        guard !days.isEmpty else { return 0 }
        let clean = days.filter { $0.worstImpact == nil }.count
        return Double(clean) / Double(days.count) * 100
    }

    private nonisolated static func computeStatuspageUptime(_ days: [StatuspageDay], dayCount: Int) -> Double {
        // Statuspage uptime: 100 - (total_outage_seconds / total_window_seconds) * 100
        // Outage values in `days[].outages` dict are in seconds.
        let windowSeconds = Double(dayCount) * 86400.0
        guard windowSeconds > 0 else { return 0 }
        var totalOutage: Double = 0
        for day in days {
            for (_, secs) in day.outages {
                totalOutage += Double(secs)
            }
        }
        let pct = max(0, min(100, (1.0 - totalOutage / windowSeconds) * 100))
        return pct
    }

    // MARK: - Date helpers

    nonisolated static func flexibleDate(from raw: String) -> Date? {
        fractionalDateTime.date(from: raw) ?? internetDateTime.date(from: raw)
    }

    // MARK: - Classic Statuspage HTML scraping

    /// status.claude.com used to inline `var uptimeData = {…}`; it now ships
    /// `window.uptimeData = {…}` with `var uptimeData = window.uptimeData;`
    /// as an alias, which made the old single-anchor scrape silently return
    /// empty — every component rendered 100% all-green while the official
    /// page showed a month of degraded days. Try both anchors and accept the
    /// first occurrence that decodes to a non-empty map.
    ///
    /// status.cursor.com ships the byte-identical shape, keyed by the same
    /// component ids its `summary.json` uses, so both providers share this
    /// parser.
    /// The component codes a lazily-rendered Statuspage leaves behind in
    /// place of its bars, in page order and without duplicates. The attribute
    /// also appears inside the loader's own script (`'[data-uptime-lazy="' +
    /// code + '"]'`), so only Statuspage's own code shape is accepted.
    nonisolated static func parseStatuspageLazyCodes(html: String) -> [String] {
        let marker = "data-uptime-lazy=\""
        var codes: [String] = []
        var seen: Set<String> = []
        var search = html.startIndex..<html.endIndex
        while let range = html.range(of: marker, range: search) {
            search = range.upperBound..<html.endIndex
            guard let end = html.range(of: "\"", range: search) else { break }
            let code = String(html[range.upperBound..<end.lowerBound])
            search = end.upperBound..<html.endIndex
            guard !code.isEmpty, code.count <= 64,
                  code.allSatisfy({ $0.isLowercase && $0.isLetter || $0.isNumber }),
                  seen.insert(code).inserted
            else { continue }
            codes.append(code)
        }
        return codes
    }

    /// Ask the lazy showcase for the timelines those placeholders stand for.
    ///
    /// Best-effort, like the scrape it replaces: a batch that fails leaves
    /// those components without bars rather than failing the whole snapshot.
    /// Batches stay at the endpoint's own limit of 60 codes.
    private func fetchStatuspageShowcase(
        tool: ToolType,
        codes: [String]
    ) async -> [String: StatuspageUptimeEntry] {
        await withTaskGroup(of: [String: StatuspageUptimeEntry].self) { group in
            group.addTask { await self.showcaseBatches(tool: tool, codes: codes) }
            group.addTask {
                try? await Task.sleep(for: Self.statuspageShowcaseDeadline)
                return [:]
            }
            let first = await group.next() ?? [:]
            group.cancelAll()
            return first
        }
    }

    private func showcaseBatches(
        tool: ToolType,
        codes: [String]
    ) async -> [String: StatuspageUptimeEntry] {
        var merged: [String: StatuspageUptimeEntry] = [:]
        for batch in stride(from: 0, to: codes.count, by: Self.statuspageShowcaseBatchLimit) {
            if Task.isCancelled { return merged }
            let slice = codes[batch..<min(batch + Self.statuspageShowcaseBatchLimit, codes.count)]
            // Every code passed `parseStatuspageLazyCodes`, so the joined
            // value is already URL-safe.
            let joined = slice.joined(separator: ",")
            guard let url = URL(string: "uptime_showcase?components=\(joined)", relativeTo: tool.statusPageURL)?
                      .absoluteURL,
                  let data = try? await fetchData(url: url),
                  let decoded = try? JSONDecoder().decode(StatuspageShowcaseDTO.self, from: data)
            else { continue }
            merged.merge(decoded.timelines ?? [:]) { existing, _ in existing }
        }
        return merged
    }

    nonisolated static func parseStatuspageUptimeData(html: String) -> [String: StatuspageUptimeEntry] {
        for anchor in ["window.uptimeData = ", "var uptimeData = "] {
            var search = html.startIndex..<html.endIndex
            while let range = html.range(of: anchor, range: search) {
                let after = html[range.upperBound...]
                if let json = ServiceStatusClient.extractJSONObject(in: after),
                   let data = json.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode([String: StatuspageUptimeEntry].self, from: data),
                   !decoded.isEmpty {
                    return decoded
                }
                search = range.upperBound..<html.endIndex
            }
        }
        return [:]
    }

    private nonisolated static func extractJSONObject(in input: Substring) -> String? {
        var depth = 0
        var inString = false
        var escape = false
        var seenStart = false
        var startIdx: String.Index?
        var endIdx: String.Index?
        for idx in input.indices {
            let ch = input[idx]
            if escape { escape = false; continue }
            if ch == "\\" { escape = true; continue }
            if ch == "\"" { inString.toggle(); continue }
            if inString { continue }
            if ch == "{" {
                if !seenStart { startIdx = idx; seenStart = true }
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    endIdx = input.index(after: idx)
                    break
                }
            }
        }
        guard let s = startIdx, let e = endIdx else { return nil }
        return String(input[s..<e])
    }

    // MARK: - OpenAI HTML scraping

    struct OpenAIHistory {
        var groups: [ServiceComponentGroup] = []
        var members: [String: String] = [:]
        var rates: [String: Double] = [:]
        var impacts: [String: [(start: Date, end: Date, impact: IncidentImpact)]] = [:]
    }

    // Linear scan of Next Flight string frames. ICU's nested regex over
    // escaped strings exceeded its stack on the production 400 KB frame.
    nonisolated static func openAIHistory(html: String, now: Date) -> OpenAIHistory {
        var result = OpenAIHistory()
        var chunks = ""
        var cursor = html.startIndex
        while let tag = html.range(of: "self.__next_f.push(", range: cursor..<html.endIndex) {
            guard let end = html.range(of: "</script>", range: tag.upperBound..<html.endIndex) else { break }
            let script = html[tag.upperBound..<end.lowerBound]
            cursor = end.upperBound
            guard let closing = script.lastIndex(of: "]"),
                  let frame = try? JSONSerialization.jsonObject(with: Data(script[...closing].utf8)) as? [Any],
                  frame.count == 2, frame.first as? Int == 1, let text = frame.last as? String else { continue }
            chunks += text
        }
        var groups: [(String, String)] = []
        var groupIDs = Set<String>()
        var groupRates: [String: Double] = [:]
        var visited = Set<String>()
        func visit(_ value: Any, depth: Int) {
            guard depth < 80 else { return }
            if let children = value as? [Any] {
                for child in children { visit(child, depth: depth + 1) }
                return
            }
            guard let obj = value as? [String: Any] else { return }
            if obj["display_aggregated_uptime"] != nil, obj["hidden"] as? Bool != true,
               let id = obj["id"] as? String, id != "$undefined", let name = obj["name"] as? String,
               let children = obj["components"] as? [[String: Any]] {
                if groupIDs.insert(id).inserted { groups.append((id, name)) }
                for child in children {
                    if let cid = child["component_id"] as? String { result.members[cid] = id }
                }
            }
            if let rate = (obj["uptime"] as? String).flatMap(Double.init) ?? obj["uptime"] as? Double,
               (0...100).contains(rate) {
                if let id = obj["component_id"] as? String, id != "$undefined" { result.rates[id] = rate }
                else if let gid = obj["status_page_component_group_id"] as? String { groupRates[gid] = rate }
            }
            if let id = obj["component_id"] as? String, id != "$undefined",
               let raw = obj["start_at"] as? String, let start = flexibleDate(from: raw), start <= now,
               let status = obj["status"] as? String, status != "operational",
               visited.insert(id + "/" + raw + "/" + status).inserted {
                let end = (obj["end_at"] as? String).flatMap { flexibleDate(from: $0) } ?? now
                if end >= start, end.timeIntervalSince(start) < 366 * 86400 {
                    result.impacts[id, default: []].append((start, min(end, now), openAIStatusImpact(status)))
                }
            }
            for child in obj.values { visit(child, depth: depth + 1) }
        }
        for line in chunks.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"),
                  let tree = try? JSONSerialization.jsonObject(with: Data(line[line.index(after: colon)...].utf8))
            else { continue }
            visit(tree, depth: 0)
        }
        result.groups = groups.map { .init(id: $0.0, name: $0.1, publishedUptime: groupRates[$0.0]) }
        return result
    }

    struct ClaudeAvailability: Decodable {
        struct Group: Decodable {
            let id: String
            let name: String
            let components: [Metric]
        }
        struct Metric: Decodable {
            struct Day: Decodable { let date: String; let band: String? }
            let id: String
            let name: String
            let uptime_30d: Double?
            let daily: [Day]
        }
        let groups: [Group]
        let data_until: String

        func project(_ base: ServiceStatusSnapshot, days: Int) -> ServiceStatusSnapshot? {
            guard let stamp = ServiceStatusClient.flexibleDate(from: data_until) else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = ServiceStatusClient.calendar
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            var sections: [ServiceComponentGroup] = []
            var rows: [ServiceComponentSummary] = []
            var ids = Set<String>()
            for group in groups where ["inference", "claude-ai", "claude-code"].contains(group.id) {
                let gid = "availability/" + group.id
                guard ids.insert(gid).inserted else { continue }
                let current = base.components.first { $0.name == group.name }?.status ?? .operational
                sections.append(.init(id: gid, name: group.name + " · 30d"))
                for metric in group.components {
                    let id = gid + "/" + metric.id
                    guard ids.insert(id).inserted else { continue }
                    let history = metric.daily.suffix(max(0, min(30, days))).compactMap { day -> DayUptime? in
                        guard let date = formatter.date(from: day.date), date <= stamp else { return nil }
                        let impact: IncidentImpact?
                        switch day.band {
                        case "operational": impact = nil
                        case "degraded": impact = .minor
                        case "partial_outage": impact = .major
                        case "major_outage": impact = .critical
                        default: return nil
                        }
                        return .init(date: date, worstImpact: impact)
                    }
                    let rate = metric.uptime_30d.flatMap { (0...100).contains($0) ? $0 : nil }
                    rows.append(.init(id: id, name: metric.name, status: current, groupId: gid,
                                      uptimePercent: rate, recentDays: history))
                }
            }
            guard !rows.isEmpty else { return nil }
            // Keep the current status for products outside the new metric set.
            let covered = Set(groups.filter { ids.contains("availability/" + $0.id) }.map(\.name))
            let other = base.components.filter { !covered.contains($0.name) }
            sections += base.groups
            rows += other
            return .init(tool: .claude, indicator: base.indicator, description: base.description,
                         updatedAt: max(stamp, base.updatedAt), groups: sections, components: rows,
                         recentIncidents: base.recentIncidents)
        }
    }

    private nonisolated static func openAIStatusImpact(_ status: String) -> IncidentImpact {
        switch status {
        case "operational":         return .none
        case "under_maintenance":   return .maintenance
        case "degraded_performance": return .minor
        case "partial_outage":      return .major
        case "major_outage", "full_outage": return .critical
        default:                    return .minor
        }
    }
}

private final class XAIStatusFeed: NSObject, XMLParserDelegate {
    var items: [[String: String]] = []
    private var fields: [String: String]?
    private var text = ""
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "item" { fields = [:] }
        text = ""
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "item", let fields {
            items.append(fields)
            self.fields = nil
        } else if ["title", "pubDate", "guid", "link", "description"].contains(elementName) {
            fields?[elementName] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

public enum ServiceStatusError: Error, Sendable {
    case badResponse
}

// MARK: - Statuspage v2 DTOs (still used for current status + recent incidents)

private struct SummaryDTO: Decodable {
    struct Page: Decodable { let id: String; let name: String; let updated_at: Date }
    struct Status: Decodable { let indicator: StatusIndicator; let description: String }
    struct Component: Decodable {
        let id: String
        let name: String
        let status: ComponentStatusLevel
        let group_id: String?
        let group: Bool?
    }
    let page: Page
    let status: Status
    let components: [Component]
}

private struct ComponentsDTO: Decodable {
    struct Component: Decodable {
        let id: String
        let name: String
        let status: ComponentStatusLevel
        let group_id: String?
        let group: Bool?
    }
    let components: [Component]
}

private struct IncidentsDTO: Decodable {
    struct Incident: Decodable {
        let id: String
        let name: String
        let impact: IncidentImpact
        let created_at: Date
        let resolved_at: Date?
        let shortlink: URL?
    }
    let incidents: [Incident]
}

// MARK: - Classic Statuspage scraped uptime DTOs

/// `GET <status page>/uptime_showcase?components=a,b,c`. The `components`
/// (rendered markup) and `values` (30/60/90-day percentages) keys are for the
/// page's own DOM; the timelines are the same shape the inline blob had.
struct StatuspageShowcaseDTO: Decodable {
    let timelines: [String: StatuspageUptimeEntry]?
}

struct StatuspageUptimeEntry: Decodable {
    let component: StatuspageComponentMeta
    let days: [StatuspageDay]
}

struct StatuspageComponentMeta: Decodable {
    let code: String
    let name: String
}

struct StatuspageDay: Decodable {
    let date: String
    let outages: [String: Int]
}

// MARK: - Google Apps Status DTOs

/// One element of `https://www.google.com/appsstatus/dashboard/incidents.json`.
/// All fields are optional because Google adds new keys over time —
/// dropping a key shouldn't break the whole decode.
private struct GoogleAppsIncident: Decodable {
    let id: String
    let number: String?
    let begin: String
    let end: String?
    let created: String?
    let modified: String?
    let external_desc: String?
    let service_key: String?
    let service_name: String?
    let severity: String?
    let status_impact: String?
    let uri: String?
    let affected_products: [GoogleAppsProduct]?
    let most_recent_update: GoogleAppsUpdate?
}

private struct GoogleAppsProduct: Decodable {
    let title: String?
    let id: String
}

private struct GoogleAppsUpdate: Decodable {
    let status: String?
    let when: String?
}
