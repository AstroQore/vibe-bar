import Foundation

// MARK: - Vocabulary

public enum MCPUsageGrouping: String, Sendable, CaseIterable {
    case harness
    case provider
    case model
}

/// The three windows `cost.history` offers, mapped onto `CostTimeframe`.
/// Deliberately narrower than `CostTimeframe`: "today" and "yesterday" are
/// one- and two-point series that `cost.snapshot` already answers better.
public enum MCPCostHistoryTimeframe: String, Sendable, CaseIterable {
    case sevenDays = "7d"
    case thirtyDays = "30d"
    case all

    public var timeframe: CostTimeframe {
        switch self {
        case .sevenDays:  return .week
        case .thirtyDays: return .month
        case .all:        return .all
        }
    }
}

// MARK: - Data source

/// What `sessions.search` came back with.
///
/// The notice exists because the host-side filters (`to`, `from`, `models`)
/// run *after* the index's ranking cut. When a page comes back short and the
/// cut is the reason, saying so is the difference between "nothing matches"
/// and "the matches are below the cut" — an agent cannot tell those apart
/// from an empty array.
public struct MCPSessionSearchOutcome: Sendable {
    /// Listed rows only: a hit inside an Auto Review is reported on the
    /// session it reviewed (`SessionVisibleRows.fold`).
    public var hits: [SessionSearchHit]
    public var notice: String?
    public var synchronizedRows: [String: DeviceSyncSessionRow]
    /// The review a hit actually matched in, keyed by the hit's row `id`.
    /// For those hits `matchedSeq` counts that review's messages.
    public var matchedReviews: [String: SessionSummary]
    /// Whether message text is in the index (Settings → Index message text).
    /// `nil` when the host cannot tell. Only consulted to explain an empty
    /// result: with it off, only titles and project paths were searched.
    public var bodyIndexed: Bool?

    public init(
        hits: [SessionSearchHit],
        notice: String? = nil,
        matchedReviews: [String: SessionSummary] = [:],
        bodyIndexed: Bool? = nil,
        synchronizedRows: [String: DeviceSyncSessionRow] = [:]
    ) {
        self.hits = hits
        self.notice = notice
        self.synchronizedRows = synchronizedRows
        self.matchedReviews = matchedReviews
        self.bodyIndexed = bodyIndexed
    }
}

/// What `sessions.list` came back with.
///
/// A plain page when the index answered the whole filter; otherwise the rows
/// that survived a host-side pass, with `totalCount` withheld rather than
/// reported as a number that describes a wider set. `AGENTS.md` § 5.1 and
/// `SessionQueryFilter.isAnsweredEntirelyByTheIndex` say which is which.
public struct MCPSessionListing: Sendable {
    public var summaries: [SessionSummary]
    public var totalCount: Int?
    public var offset: Int
    public var limit: Int
    public var hasMore: Bool
    /// Set when a host-side filter stopped at its scan cap.
    public var notice: String?
    public var synchronizedRows: [String: DeviceSyncSessionRow]

    public init(
        summaries: [SessionSummary],
        totalCount: Int?,
        offset: Int,
        limit: Int,
        hasMore: Bool,
        notice: String? = nil,
        synchronizedRows: [String: DeviceSyncSessionRow] = [:]
    ) {
        self.summaries = summaries
        self.totalCount = totalCount
        self.offset = offset
        self.limit = limit
        self.hasMore = hasMore
        self.notice = notice
        self.synchronizedRows = synchronizedRows
    }
}

/// Everything the MCP surface needs from the running app.
///
/// Core owns the protocol shape and every projection; the App supplies one
/// implementation over `AppEnvironment`. That split is what lets the whole
/// tool surface be tested against a fixture without a menu bar, a home
/// directory, or a network.
public protocol MCPDataSource: AnyObject, Sendable {
    func serverInfo() async -> MCPServerInfo

    func quotaAccounts(tools: [ToolType]?, includeForecast: Bool) async throws -> [MCPQuotaAccountDTO]
    func refreshQuota(tools: [ToolType]?, force: Bool) async throws -> MCPRefreshResultDTO

    func usageSummary(_ filter: UsageQueryFilter) async throws -> UsageSummaryMetrics
    func usageGroupRows(_ filter: UsageQueryFilter, groupBy: MCPUsageGrouping) async throws -> [MCPUsageGroupRowDTO]
    func usageTrend(_ filter: UsageQueryFilter, bucket: UsageTrendBucket?) async throws -> UsageTrendSeries
    func usageRequests(
        _ filter: UsageQueryFilter,
        after cursor: UsageRequestCursor?,
        pageSize: Int
    ) async throws -> UsageRequestPage

    func labelsUsageDetails() async -> Bool
    func usageBasis(_ selection: UsageDeviceSelection) async throws -> String?
    func usageDeviceIDs(_ selection: UsageDeviceSelection) async -> [String]?
    func costSnapshots(tools: [ToolType]?) async throws -> MCPCostSnapshotsDTO
    func costHistory(tool: ToolType, timeframe: MCPCostHistoryTimeframe) async throws -> CostHistory
    func costSnapshots(tools: [ToolType]?, devices: UsageDeviceSelection) async throws -> MCPCostSnapshotsDTO
    func costHistory(tool: ToolType, timeframe: MCPCostHistoryTimeframe, devices: UsageDeviceSelection) async throws -> CostHistory

    func searchSessions(
        query: String,
        filter: SessionQueryFilter,
        limit: Int
    ) async throws -> MCPSessionSearchOutcome
    func listSessions(
        filter: SessionQueryFilter,
        offset: Int,
        limit: Int
    ) async throws -> MCPSessionListing
    /// One bounded window of one session's messages. Implementations resolve
    /// `locator` through the session index — never through a path the caller
    /// supplied — and read off the main actor.
    func sessionTranscript(
        locator: SessionLocator,
        window: TranscriptWindowRequest
    ) async throws -> SessionTranscriptResult

    func serviceStatus(tools: [ToolType]?) async throws -> MCPServiceStatusDTO
    func effectivePricing() async throws -> [EffectiveModelPricingRow]
    func cursorAccountEventsDiagnostic(retry: Bool) async -> CursorAccountEventsDiagnostic?

    func cursorHistoryBackfill(retry: Bool) async -> CursorAccountEventsDiagnostic?

    /// Implementations gate skill installation on
    /// `AppSettings.mcpServer.allowSkillInstall` and route it through
    /// `SkillsService`, so the write allowlist in `AGENTS.md` § 7 holds for
    /// agents exactly as it does for the Workbench.
    func installSkill(
        source: SkillInstallSource,
        apps: [SkillAppTarget],
        method: SkillSyncMethod
    ) async throws -> MCPSkillInstallDTO
}

public extension MCPDataSource {
    func labelsUsageDetails() async -> Bool { false }
    func usageBasis(_ selection: UsageDeviceSelection) async throws -> String? { nil }
    func cursorHistoryBackfill(retry: Bool) async -> CursorAccountEventsDiagnostic? { nil }

    func cursorAccountEventsDiagnostic(retry: Bool) async -> CursorAccountEventsDiagnostic? { nil }

    func usageDeviceIDs(_ selection: UsageDeviceSelection) async -> [String]? { nil }

    func costSnapshots(tools: [ToolType]?, devices: UsageDeviceSelection) async throws -> MCPCostSnapshotsDTO {
        try await costSnapshots(tools: tools)
    }

    func costHistory(tool: ToolType, timeframe: MCPCostHistoryTimeframe, devices: UsageDeviceSelection) async throws -> CostHistory {
        try await costHistory(tool: tool, timeframe: timeframe)
    }
}

// MARK: - Server

/// Dispatches one JSON-RPC message at a time against an `MCPDataSource`.
///
/// Stateless apart from the forced-refresh throttle, so a second client
/// connecting does not need a second server — `MCPSocketServer` hands every
/// connection to the same instance.
public final class MCPServer: @unchecked Sendable {
    /// The MCP revision this server implements. Clients that ask for a
    /// different one still get this; the spec's rule is that the server
    /// answers with what it actually speaks and the client decides.
    public static let protocolVersion = "2025-06-18"

    /// Floor between two *forced* refreshes. Stale-only refreshes are already
    /// self-limiting — they no-op when nothing is stale — but `force: true`
    /// hits every provider's API, and an agent in a retry loop would otherwise
    /// turn the user's own tooling into a rate-limit problem.
    public static let forcedRefreshMinimumInterval: TimeInterval = 20

    private let dataSource: any MCPDataSource
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var lastForcedRefreshAt: Date?
    /// The `memory.*` tools, when the app provides them. See `MemoryMCPSurface`.
    public var memory: MemoryMCPSurface?
    private var memoryClients = MemoryMCPClientNames()

    public init(dataSource: any MCPDataSource, now: @escaping @Sendable () -> Date = { Date() }) {
        self.dataSource = dataSource
        self.now = now
    }

    // MARK: Entry points

    /// Handle one framed line. Returns the framed reply, or `nil` for a
    /// notification (which must produce no output at all).
    public func handle(line: Data) async -> Data? {
        let request: MCPRequest
        do {
            request = try MCPRequest.decode(line: line)
        } catch let error as MCPRPCError {
            return MCPResponse(id: .null, error: error).framed()
        } catch {
            return MCPResponse(id: .null, error: .parseError()).framed()
        }
        return await respond(to: request)?.framed()
    }

    public func respond(to request: MCPRequest) async -> MCPResponse? {
        guard let id = request.id else {
            // Notifications are fire-and-forget. `notifications/initialized`
            // is the only one that matters today; unknown ones are ignored
            // rather than answered, because answering a notification is
            // itself a protocol violation.
            return nil
        }
        let style = MCPToolNaming.style(params: request.params)
        do {
            return MCPResponse(id: id, result: try await result(for: request, style: style))
        } catch let error as MCPRPCError {
            return MCPResponse(id: id, error: MCPToolNaming.respelling(error, style: style))
        } catch {
            return MCPResponse(id: id, error: .internalError(SafeLog.sanitize(error.localizedDescription)))
        }
    }

    /// `style` is the spelling this request asked for (`MCPToolNaming`):
    /// it changes how tool names are *shown*, never which tool runs.
    private func result(for request: MCPRequest, style: MCPToolNameStyle) async throws -> MCPJSON {
        switch request.method {
        case "initialize":
            recordClient(request.params)
            return await initializeResult(style: style)
        case "ping":
            return .object([:])
        case "tools/list":
            let tools = MCPToolCatalog.all + (memory == nil ? [] : MemoryMCPSurface.tools)
            let listed = tools.map { tool in
                let definition = MCPToolNaming.listed(tool, style: style).json
                guard MemoryMCPSurface.upfrontToolNames.contains(tool.name), var fields = definition.objectValue
                else { return definition }
                fields["_meta"] = .object(["anthropic/alwaysLoad": .bool(true)])
                return MCPJSON.object(fields)
            }
            return .object(["tools": .array(listed)])
        case "resources/list":
            return .object(["resources": .array(MCPResourceCatalog.all.map(\.json))])
        case "resources/templates/list":
            return .object(["resourceTemplates": .array([])])
        case "prompts/list":
            return .object(["prompts": .array([])])
        case "resources/read":
            return try readResource(request.params, style: style)
        case "tools/call":
            return MCPToolNaming.respellingErrorResult(try await callTool(request.params), style: style)
        default:
            throw MCPRPCError.methodNotFound(request.method)
        }
    }

    private func initializeResult(style: MCPToolNameStyle) async -> MCPJSON {
        let info = await dataSource.serverInfo()
        let memoryInstructions = await memory?.instructions().map { $0 + "\n\n" } ?? ""
        return .object([
            "protocolVersion": .string(Self.protocolVersion),
            "capabilities": .object([
                "tools": .object(["listChanged": .bool(false)]),
                "resources": .object(["listChanged": .bool(false), "subscribe": .bool(false)])
            ]),
            "serverInfo": .object([
                "name": .string(info.name),
                "version": .string(info.version)
            ]),
            "instructions": .string(MCPToolNaming.respell(
                memoryInstructions + "Vibe Bar reports this Mac's AI subscription quota, token usage, spend and local "
                    + "agent sessions. Read the vibebar://naming-spec resource before comparing "
                    + "providers: quota answers use company / SubProvider names, usage answers use "
                    + "harness names, and the two must never be mixed in one list. To read another "
                    + "agent's session: sessions.search, then sessions.transcript with 'find'; "
                    + "format \"text\" is the cheapest way to read either. vibebar://tools has the details.",
                style: style
            ))
        ])
    }

    // MARK: Resources

    private func readResource(_ params: MCPJSON?, style: MCPToolNameStyle) throws -> MCPJSON {
        guard let uri = params?["uri"]?.stringValue, !uri.isEmpty else {
            throw MCPRPCError.invalidParams("resources/read needs a string 'uri'.")
        }
        guard let contents = MCPResourceCatalog.contents(of: uri) else {
            throw MCPRPCError.invalidParams("Unknown resource '\(uri)'.")
        }
        return .object([
            "contents": .array([
                .object([
                    "uri": .string(uri),
                    "mimeType": .string(contents.mimeType),
                    "text": .string(MCPToolNaming.respell(contents.text, style: style))
                ])
            ])
        ])
    }

    // MARK: Tools

    private func callTool(_ params: MCPJSON?) async throws -> MCPJSON {
        guard let requested = params?["name"]?.stringValue, !requested.isEmpty else {
            throw MCPRPCError.invalidParams("tools/call needs a string 'name'.")
        }
        // Either spelling reaches the same tool; everything below speaks the
        // dotted name, and the caller's spelling is restored on the way out.
        let name = MCPToolNaming.canonicalName(for: requested) ?? requested
        if let memory, MemoryMCPSurface.handles(name) {
            // The bridge stamps its own client on the call; a direct socket
            // client without it falls back to the one-client-only guess.
            let meta = params?["_meta"]
            let stamped = meta?[MCPToolNameTagger.clientMetaKey]?.stringValue
            return try await memory.call(
                name: name, rawArguments: params?["arguments"], clientName: stamped ?? memoryClientName(), metadata: meta
            )
        }
        guard let tool = MCPToolCatalog.tool(named: name) else {
            throw MCPRPCError.invalidParams("Unknown tool '\(name)'.")
        }
        let arguments = try MCPArguments(tool: tool, raw: params?["arguments"])
        do {
            if let result = try await invokeAsText(tool: name, arguments: arguments) {
                return result
            }
            if name.hasPrefix("usage.") || name.hasPrefix("cost.") {
                let selection = try arguments.deviceSelection()
                let details = name == "usage.requests"
                let basis = details ? (await dataSource.labelsUsageDetails() ? "detail" : nil)
                    : try await dataSource.usageBasis(selection)
                let payload = try await invoke(tool: name, arguments: arguments)
                if !details, try await dataSource.usageBasis(selection) != basis { throw UsageAuthoritySnapshotError.changing }
                if let basis, case .object(var fields) = try MCPJSON.encoding(AnyEncodableBox(payload)) {
                    fields["basis"] = .string(basis)
                    return try Self.successResult(MCPJSON.object(fields))
                }
                return try Self.successResult(payload)
            }
            return try Self.successResult(try await invoke(tool: name, arguments: arguments))
        } catch UsageAuthoritySnapshotError.changing {
            return Self.errorResult("Usage totals are switching between local and shared data. Please retry.")
        } catch let failure as MCPToolFailure {
            return Self.errorResult(failure.message)
        } catch let error as MCPRPCError {
            // Argument problems stay JSON-RPC errors: the client, not the
            // model, is the one that can fix a malformed call.
            throw error
        } catch {
            return Self.errorResult(SafeLog.sanitize(error.localizedDescription))
        }
    }

    private func invoke(tool: String, arguments: MCPArguments) async throws -> any Encodable {
        switch tool {
        case "quota.get":         return try await quotaGet(arguments)
        case "quota.refresh":     return try await quotaRefresh(arguments)
        case "usage.summary":     return try await usageSummary(arguments)
        case "usage.trend":       return try await usageTrend(arguments)
        case "usage.requests":    return try await usageRequests(arguments)
        case "cost.snapshot":     return try await costSnapshot(arguments)
        case "cost.history":      return try await costHistory(arguments)
        case "sessions.search":   return try await sessionsSearch(arguments)
        case "sessions.list":     return try await sessionsList(arguments)
        case "sessions.transcript": return try await sessionsTranscript(arguments)
        case "status.get":        return try await statusGet(arguments)
        case "pricing.effective": return try await pricingEffective(arguments)
        case "skills.install":    return try await skillsInstall(arguments)
        default:                  throw MCPRPCError.invalidParams("Unknown tool '\(tool)'.")
        }
    }

    /// The session tools' `format: "text"`: the same call, the same DTO, then
    /// rendered by `MCPSessionText` instead of encoded. `nil` for every other
    /// call, which takes the JSON path unchanged.
    private func invokeAsText(tool: String, arguments: MCPArguments) async throws -> MCPJSON? {
        guard Self.sessionTextTools.contains(tool),
              try arguments.optionalEnum("format", MCPResponseFormat.self) == .text
        else { return nil }
        switch tool {
        case "sessions.search":
            let query = try arguments.requiredString("query")
            return Self.textResult(MCPSessionText.sessions(try await sessionsSearch(arguments), search: query))
        case "sessions.list":
            return Self.textResult(MCPSessionText.sessions(try await sessionsList(arguments), search: nil))
        default:
            let (dto, seen, full) = try await transcript(arguments)
            if dto.remoteStatus?.code != nil && dto.remoteStatus?.code != .available {
                return try Self.successResult(dto)
            }
            return Self.textResult(MCPSessionText.transcript(dto, messagesSeen: seen, full: full))
        }
    }

    static let sessionTextTools: Set<String> = ["sessions.search", "sessions.list", "sessions.transcript"]

    // MARK: Tool implementations

    private func quotaGet(_ arguments: MCPArguments) async throws -> MCPQuotaSnapshotDTO {
        let tools = try arguments.optionalEnumList("tools", ToolType.self)
        let includeForecast = try arguments.optionalBool("includeForecast") ?? false
        let accounts = try await dataSource.quotaAccounts(tools: tools, includeForecast: includeForecast)
        let retired = Set(RetiredQuotaProviders.tools.map(\.rawValue))
        return MCPQuotaSnapshotDTO(generatedAt: now(), accounts: accounts.filter { !retired.contains($0.tool) })
    }

    private func quotaRefresh(_ arguments: MCPArguments) async throws -> MCPRefreshResultDTO {
        let tools = try arguments.optionalEnumList("tools", ToolType.self)?
            .filter { !RetiredQuotaProviders.contains($0) }
        let force = try arguments.optionalBool("force") ?? false
        if tools?.isEmpty == true {
            return MCPRefreshResultDTO(
                triggered: false, mode: force ? "forced" : "stale-only",
                message: "'tools' was empty, so nothing was selected to refresh."
            )
        }

        var reservation: ForcedRefreshReservation?
        if force {
            switch admitForcedRefresh() {
            case let .throttled(wait):
                return MCPRefreshResultDTO(
                    triggered: false,
                    mode: "forced",
                    message: "A forced refresh ran less than "
                        + "\(Int(Self.forcedRefreshMinimumInterval))s ago. Try again in \(wait)s, "
                        + "or call quota.get — the cached numbers are almost certainly current."
                )
            case let .admitted(slot):
                reservation = slot
            }
        }

        do {
            let result = try await dataSource.refreshQuota(tools: tools, force: force)
            // The app declined (the toggle is off, or it is shutting down):
            // give the window back rather than charging the caller for a
            // refresh that never happened.
            if let reservation, !result.triggered { release(reservation) }
            return result
        } catch {
            if let reservation { release(reservation) }
            throw error
        }
    }

    private func usageSummary(_ arguments: MCPArguments) async throws -> MCPUsageSummaryDTO {
        let filter = try arguments.usageFilter(now: now())
        let grouping = try arguments.optionalEnum("groupBy", MCPUsageGrouping.self)
        let metrics = try await dataSource.usageSummary(filter)
        let rows = grouping == nil
            ? nil
            : try await dataSource.usageGroupRows(filter, groupBy: grouping!)
        return MCPUsageSummaryDTO(
            generatedAt: now(),
            range: MCPRangeDTO(from: filter.range.start, to: filter.range.end),
            filters: filter.mcpFilters,
            metrics: metrics,
            groupBy: grouping?.rawValue,
            rows: rows,
            devices: await dataSource.usageDeviceIDs(filter.devices)
        )
    }

    private func usageTrend(_ arguments: MCPArguments) async throws -> MCPUsageTrendDTO {
        let filter = try arguments.usageFilter(now: now())
        let bucket = try arguments.optionalEnum("bucket", UsageTrendBucket.self)
        let series = try await dataSource.usageTrend(filter, bucket: bucket)
        return MCPUsageTrendDTO(
            generatedAt: now(),
            range: MCPRangeDTO(from: filter.range.start, to: filter.range.end),
            filters: filter.mcpFilters,
            series: series,
            devices: await dataSource.usageDeviceIDs(filter.devices)
        )
    }

    private func usageRequests(_ arguments: MCPArguments) async throws -> MCPUsageRequestsDTO {
        let filter = try arguments.usageFilter(now: now())
        let pageSize = try arguments.optionalInt("pageSize", minimum: 1, maximum: 200) ?? 50
        var cursor: UsageRequestCursor?
        if let raw = try arguments.optionalString("cursor") {
            guard let decoded = MCPCursorCoding.decode(raw) else {
                throw MCPRPCError.invalidParams(
                    "'cursor' is not a cursor this server issued. Pass back a 'nextCursor' verbatim, or omit it."
                )
            }
            cursor = decoded
        }
        let page = try await dataSource.usageRequests(filter, after: cursor, pageSize: pageSize)
        return MCPUsageRequestsDTO(
            generatedAt: now(),
            range: MCPRangeDTO(from: filter.range.start, to: filter.range.end),
            filters: filter.mcpFilters,
            page: page,
            devices: await dataSource.usageDeviceIDs(filter.devices)
        )
    }

    private func costSnapshot(_ arguments: MCPArguments) async throws -> MCPCostSnapshotsDTO {
        let tools = try arguments.optionalEnumList("tools", ToolType.self)
        try Task.checkCancellation()
        let snapshots = try await dataSource.costSnapshots(tools: tools, devices: arguments.deviceSelection())
        try Task.checkCancellation()
        return snapshots
    }

    private func costHistory(_ arguments: MCPArguments) async throws -> MCPCostHistoryDTO {
        let tool = try arguments.requiredEnum("tool", ToolType.self)
        let timeframe = try arguments.optionalEnum("timeframe", MCPCostHistoryTimeframe.self) ?? .thirtyDays
        let devices = try arguments.deviceSelection()
        try Task.checkCancellation()
        let history = try await dataSource.costHistory(tool: tool, timeframe: timeframe, devices: devices)
        try Task.checkCancellation()
        let ids = await dataSource.usageDeviceIDs(devices)
        try Task.checkCancellation()
        return MCPCostHistoryDTO(timeframe: timeframe.rawValue, history: history, devices: ids)
    }

    /// The narrowing both session tools share. `since` is `sessions.list`'s
    /// original spelling and still works; `from` is the one that matches
    /// `usage.*`, and wins when a caller passes both.
    private func sessionFilter(_ arguments: MCPArguments) throws -> SessionQueryFilter {
        let from = try arguments.optionalDate("from") ?? arguments.optionalDate("since")
        let to = try arguments.optionalDate("to")
        if let from, let to, to <= from {
            throw MCPRPCError.invalidParams("'to' must be after 'from'.")
        }
        return SessionQueryFilter(
            providers: try arguments.optionalEnumList("providers", SessionProvider.self),
            harnesses: try arguments.optionalEnumList("harnesses", Harness.self),
            projectDir: try arguments.optionalString("projectDir"),
            from: from,
            to: to,
            models: try arguments.optionalStringList("models"),
            devices: try arguments.sessionDevices()
        )
    }

    private func sessionsSearch(_ arguments: MCPArguments) async throws -> MCPSessionListDTO {
        let query = try arguments.requiredString("query")
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPRPCError.invalidParams("'query' must not be blank.")
        }
        let limit = try arguments.optionalInt("limit", minimum: 1, maximum: 50) ?? 20
        let outcome = try await dataSource.searchSessions(
            query: query,
            filter: try sessionFilter(arguments),
            limit: limit
        )
        var hints: [String] = []
        if !outcome.matchedReviews.isEmpty {
            hints.append(
                "A row with 'matchedReview' matched inside one of that session's Codex Auto Reviews: "
                    + "read it with sessions.transcript on matchedReview.id, around matchedReview.matchedSeq."
            )
        }
        if outcome.hits.isEmpty {
            if outcome.bodyIndexed == false {
                hints.append(
                    "Message text is not indexed (Vibe Bar → Settings, session body indexing is off), "
                        + "so only titles and project paths were searched."
                )
            }
            hints.append(
                "The index is as fresh as Vibe Bar's last sweep: a session written in the last few "
                    + "minutes may not be searchable yet."
            )
        }
        return MCPSessionListDTO(
            generatedAt: now(),
            sessions: outcome.hits.map { hit in
                // A match inside an Auto Review lands on the session it
                // reviewed, and its seq counts the review's messages — so it
                // travels with the review's id instead of as the row's own
                // `matchedSeq`, which an agent would otherwise read the
                // parent at.
                if let review = outcome.matchedReviews[hit.summary.id] {
                    return MCPSessionSummaryDTO(
                        summary: hit.summary,
                        snippet: hit.snippet,
                        matchedSeq: nil,
                        matchedReview: MCPSessionReviewMatchDTO(review: review, matchedSeq: hit.matchedSeq),
                        syncedRow: outcome.synchronizedRows[hit.summary.id]
                    )
                }
                return MCPSessionSummaryDTO(summary: hit.summary, snippet: hit.snippet, matchedSeq: hit.matchedSeq,
                    syncedRow: outcome.synchronizedRows[hit.summary.id])
            },
            totalCount: nil,
            offset: nil,
            limit: limit,
            hasMore: nil,
            notice: outcome.notice,
            hint: hints.isEmpty ? nil : hints.joined(separator: " ")
        )
    }

    private func sessionsList(_ arguments: MCPArguments) async throws -> MCPSessionListDTO {
        let offset = try arguments.optionalInt("offset", minimum: 0, maximum: 1_000_000) ?? 0
        let limit = try arguments.optionalInt("limit", minimum: 1, maximum: 100) ?? 50
        let listing = try await dataSource.listSessions(
            filter: try sessionFilter(arguments),
            offset: offset,
            limit: limit
        )
        return MCPSessionListDTO(
            generatedAt: now(),
            sessions: listing.summaries.map { MCPSessionSummaryDTO(summary: $0, syncedRow: listing.synchronizedRows[$0.id]) },
            totalCount: listing.totalCount,
            offset: listing.offset,
            limit: listing.limit,
            hasMore: listing.hasMore,
            notice: listing.notice,
            hint: listing.totalCount == nil
                ? "'totalCount' is absent because 'to' and 'models' are applied after the index "
                    + "query, so the index's count would describe a wider set. Page with 'hasMore'."
                : nil
        )
    }

    private func sessionsTranscript(_ arguments: MCPArguments) async throws -> MCPTranscriptDTO {
        try await transcript(arguments).dto
    }

    /// One read for both formats: the text rendering is built from exactly
    /// this DTO, so the two can never cover different messages.
    private func transcript(
        _ arguments: MCPArguments
    ) async throws -> (dto: MCPTranscriptDTO, messagesSeen: Int, full: Bool) {
        let locator = try Self.locator(arguments)
        let around = try arguments.optionalInt("around", minimum: 0, maximum: 10_000_000)
        let find = try arguments.optionalString("find")
        if let find, find.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw MCPRPCError.invalidParams("'find' must not be blank.")
        }
        let findAfter = try arguments.optionalInt("findAfter", minimum: 0, maximum: 10_000_000)
        if findAfter != nil, find == nil {
            throw MCPRPCError.invalidParams("'findAfter' needs 'find' alongside it.")
        }
        let full = try arguments.optionalBool("full") ?? false
        let request = TranscriptWindowRequest(
            around: around,
            radius: try arguments.optionalInt(
                "radius", minimum: 0, maximum: TranscriptWindowRequest.maximumMessages
            ) ?? TranscriptWindowRequest.defaultRadius,
            from: try arguments.optionalInt("from", minimum: 0, maximum: 10_000_000) ?? 0,
            limit: try arguments.optionalInt(
                "limit", minimum: 1, maximum: TranscriptWindowRequest.maximumMessages
            ) ?? TranscriptWindowRequest.defaultLimit,
            roles: try arguments.optionalEnumList("roles", SessionRole.self).map { Set($0) },
            find: find,
            findAfter: findAfter,
            full: full
        )
        let result = try await dataSource.sessionTranscript(locator: locator, window: request)
        return (MCPTranscriptDTO(generatedAt: now(), result: result), result.window.messagesSeen, full)
    }

    /// `id`, or `sessionId` + `provider`. Named separately from the tool so
    /// the "which arguments identify a session" rule is one function.
    static func locator(_ arguments: MCPArguments) throws -> SessionLocator {
        if let composite = try arguments.optionalString("id") {
            guard let locator = SessionLocator.parse(compositeID: composite) else {
                throw MCPRPCError.invalidParams(
                    "'id' is not a session id. Pass one exactly as sessions.search or "
                        + "sessions.list returned it, or use 'sessionId' with 'provider'."
                )
            }
            return locator
        }
        guard let sessionID = try arguments.optionalString("sessionId") else {
            throw MCPRPCError.invalidParams(
                "Name a session: pass 'id', or 'sessionId' with 'provider'."
            )
        }
        guard let provider = try arguments.optionalEnum("provider", SessionProvider.self) else {
            throw MCPRPCError.invalidParams("'sessionId' needs 'provider' alongside it.")
        }
        let device: String?
        if let raw = try arguments.optionalString("device") {
            guard let uuid = UUID(uuidString: raw) else { throw MCPRPCError.invalidParams("'device' must be a workspace device UUID.") }
            device = uuid.uuidString.lowercased()
        } else { device = nil }
        return SessionLocator(provider: provider, sessionID: sessionID, deviceID: device)
    }

    private func statusGet(_ arguments: MCPArguments) async throws -> MCPServiceStatusDTO {
        let tools = try arguments.optionalEnumList("tools", ToolType.self)?
            .filter { !RetiredQuotaProviders.contains($0) }
        let probe = try arguments.optionalBool("cursorAccountEvents") ?? false
        let retry = try arguments.optionalBool("cursorAccountEventsRetry") ?? false
        let status = try await dataSource.serviceStatus(tools: tools)
        let retired = Set(RetiredQuotaProviders.tools.map(\.rawValue))
        var result = MCPServiceStatusDTO(generatedAt: status.generatedAt, lastFetched: status.lastFetched,
                                         companies: status.companies.filter { !retired.contains($0.tool) })
        result.cursorAccountEvents = status.cursorAccountEvents
        if try arguments.optionalBool("cursorHistoryBackfill") == true {
            result.cursorAccountEvents = await dataSource.cursorHistoryBackfill(retry: retry)
        } else if probe || retry {
            result.cursorAccountEvents = await dataSource.cursorAccountEventsDiagnostic(retry: retry)
        }
        return result
    }

    private func pricingEffective(_ arguments: MCPArguments) async throws -> MCPPricingDTO {
        let family = try arguments.optionalEnum("provider", PricingProviderFamily.self)
        let needle = try arguments.optionalString("model")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let rows = try await dataSource.effectivePricing()
            .filter { row in family == nil || row.provider == family }
            .filter { row in
                guard let needle else { return true }
                return row.model.lowercased().contains(needle)
            }
        return MCPPricingDTO(generatedAt: now(), rows: rows.map(MCPPricingRowDTO.init(row:)))
    }

    /// The source string is parsed here, before the app is involved: a typo or
    /// an off-allowlist host is the caller's to fix, and saying so as
    /// `invalidParams` keeps it out of the Skills manager entirely.
    private func skillsInstall(_ arguments: MCPArguments) async throws -> MCPSkillInstallDTO {
        let raw = try arguments.requiredString("source")
        let source: SkillInstallSource
        do {
            source = try SkillInstallSource(raw)
        } catch {
            throw MCPRPCError.invalidParams("skills.install: \(error.localizedDescription)")
        }
        let apps = try arguments.optionalEnumList("apps", SkillAppTarget.self) ?? []
        let managed = Set(SkillAppTarget.managedHarnesses)
        let unsupported = apps.filter { !managed.contains($0) }
        guard unsupported.isEmpty else {
            throw MCPRPCError.invalidParams(
                "skills.install: unsupported app(s): "
                    + unsupported.map(\.rawValue).joined(separator: ", ")
                    + ". Managed apps: "
                    + SkillAppTarget.managedHarnesses.map(\.rawValue).joined(separator: ", ")
                    + "."
            )
        }
        var method = SkillSyncMethod.auto
        if let requested = try arguments.optionalEnum("method", SkillSyncMethod.self) {
            guard requested != .auto else {
                throw MCPRPCError.invalidParams(
                    "skills.install: 'method' must be 'symlink' or 'copy'; omit it for the default."
                )
            }
            method = requested
        }
        return try await dataSource.installSkill(source: source, apps: apps, method: method)
    }

    // MARK: Memory author

    private func recordClient(_ params: MCPJSON?) {
        guard let name = params?["clientInfo"]?["name"]?.stringValue else { return }
        lock.lock()
        memoryClients.record(name)
        lock.unlock()
    }

    private func memoryClientName() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return memoryClients.unambiguousName
    }

    // MARK: Forced-refresh throttle

    /// A claimed forced-refresh window, and what to put back if it is released.
    private struct ForcedRefreshReservation {
        let claimedAt: Date
        let previous: Date?
    }

    private enum ForcedRefreshAdmission {
        case admitted(ForcedRefreshReservation)
        case throttled(seconds: Int)
    }

    /// Claim the forced-refresh window, or report the seconds still to wait.
    ///
    /// Checking and stamping have to happen under one lock hold. Two clients
    /// calling `quota.refresh {force:true}` at the same instant would otherwise
    /// both read an expired timestamp, both pass, and both suspend on the data
    /// source before either of them marked anything — which is exactly the
    /// double API hit the throttle exists to prevent.
    private func admitForcedRefresh() -> ForcedRefreshAdmission {
        lock.lock()
        defer { lock.unlock() }
        let current = now()
        if let last = lastForcedRefreshAt {
            let elapsed = current.timeIntervalSince(last)
            if elapsed < Self.forcedRefreshMinimumInterval {
                return .throttled(seconds: max(1, Int((Self.forcedRefreshMinimumInterval - elapsed).rounded(.up))))
            }
        }
        let reservation = ForcedRefreshReservation(claimedAt: current, previous: lastForcedRefreshAt)
        lastForcedRefreshAt = current
        return .admitted(reservation)
    }

    /// Roll a reservation back, so a refusal does not burn the window.
    ///
    /// Only the reservation still on record is rolled back: while it stands,
    /// every other forced call is throttled, so a mismatch can only mean the
    /// window already moved on and is not ours to undo.
    private func release(_ reservation: ForcedRefreshReservation) {
        lock.lock()
        if lastForcedRefreshAt == reservation.claimedAt {
            lastForcedRefreshAt = reservation.previous
        }
        lock.unlock()
    }

    // MARK: Result shaping

    /// Every tool answers the same way: pretty JSON in `content` for the model
    /// to read, and the identical object in `structuredContent` for a client
    /// that parses. One encode feeds both, so they cannot drift.
    static func successResult(_ payload: any Encodable) throws -> MCPJSON {
        let text = try MCPJSON.prettyText(AnyEncodableBox(payload))
        let structured = try MCPJSON.encoding(AnyEncodableBox(payload))
        return .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "structuredContent": structured,
            "isError": .bool(false)
        ])
    }

    /// `format: "text"`: the rendering is the whole answer. No
    /// `structuredContent` — a client that wants structure asks for JSON, and
    /// carrying both would spend the tokens the text form exists to save.
    static func textResult(_ text: String) -> MCPJSON {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(false)
        ])
    }

    static func errorResult(_ message: String) -> MCPJSON {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(message)])]),
            "isError": .bool(true)
        ])
    }
}

/// Existential `Encodable` cannot be handed to `JSONEncoder` directly.
private struct AnyEncodableBox: Encodable {
    let wrapped: any Encodable

    init(_ wrapped: any Encodable) { self.wrapped = wrapped }

    func encode(to encoder: Encoder) throws {
        try wrapped.encode(to: encoder)
    }
}

/// `format` on the session tools. JSON is the default and the contract;
/// text is a compact rendering of the same answer (`MCPSessionText`).
enum MCPResponseFormat: String, CaseIterable {
    case json
    case text
}

// MARK: - Argument parsing

/// Vibe Bar's own `tools/call` argument accessor.
///
/// `MCPArguments` itself — the unknown-key rejection and the typed scalar
/// readers — is `AgentSessionKit`'s. What is Vibe Bar's is the shape below:
/// the ledger window and the three list filters every usage tool takes.
extension MCPArguments {
    /// `from` / `to` / `days` collapsed into the half-open interval every
    /// ledger query takes, plus the three list filters.
    func deviceSelection() throws -> UsageDeviceSelection {
        guard let list = try optionalStringList("devices") else { return .all }
        guard list.count <= 256 else { throw MCPRPCError.invalidParams("'devices' accepts up to 256 IDs.") }
        return try .devices(Set(list.map { value in
            if value == UsageDeviceSelection.localIdentifier { return value }
            guard value.utf8.count == 36, let uuid = UUID(uuidString: value) else {
                throw MCPRPCError.invalidParams("'devices' takes workspace device UUIDs or 'local'.")
            }
            return uuid.uuidString.lowercased()
        }))
    }

    func sessionDevices() throws -> UsageDeviceSelection {
        guard let value = present("devices")?.stringValue else { return try deviceSelection() }
        if value == "all" { return .all }
        if value == "local" { return .local }
        guard value.utf8.count == 36, let id = UUID(uuidString: value) else {
            throw MCPRPCError.invalidParams("'devices' takes 'all', 'local', a workspace device UUID or an array of IDs.")
        }
        return .devices([id.uuidString.lowercased()])
    }

    func usageFilter(now: Date) throws -> UsageQueryFilter {
        let end = try optionalDate("to") ?? now
        let start: Date
        if let from = try optionalDate("from") {
            start = from
        } else {
            let days = try optionalInt("days", minimum: 1, maximum: 3_650) ?? 30
            start = end.addingTimeInterval(-Double(days) * 86_400)
        }
        guard start < end else {
            throw MCPRPCError.invalidParams(
                "\(toolName): the window is empty — 'from' must be earlier than 'to'."
            )
        }
        return UsageQueryFilter(
            range: DateInterval(start: start, end: end),
            tools: try optionalEnumList("tools", ToolType.self),
            harnesses: try optionalEnumList("harnesses", Harness.self),
            models: try optionalStringList("models"),
            statuses: try optionalEnumList("statuses", UsageRequestStatusFilter.self),
            devices: try deviceSelection()
        )
    }
}

extension UsageQueryFilter {
    var mcpFilters: MCPUsageFiltersDTO {
        MCPUsageFiltersDTO(
            tools: tools?.map(\.rawValue),
            harnesses: harnesses?.map(\.rawValue),
            models: models,
            statuses: statuses?.map(\.rawValue)
        )
    }
}
