import Foundation

enum CursorCostFetchOutcome: Sendable {
    case unavailable
    case success(CostSnapshot)
    case failed
}

/// Fetches Cursor token/cost events from Cursor's account dashboard.
///
/// Cursor's local agent transcripts do not carry token counters. The dashboard
/// event rows do, including authoritative `tokenUsage.totalCents`; Grok Bot's
/// cloud-only weekly allowance is a separate endpoint and is intentionally not
/// synthesized into these events.
struct CursorCostUsageFetcher: Sendable {
    struct PreparedSnapshot: Sendable {
        let snapshot: CostSnapshot
        let eventBatch: UsageEventFileBatch?
        let account: String?
        let eventDigest: String?
    }

    private let session: URLSession
    private let baseURL: URL
    private let pageSize: Int
    private let maxPages: Int
    private let diagnosticPageByteLimit: Int

    init(
        session: URLSession = .shared,
        baseURL: URL = URL(string: "https://cursor.com")!,
        pageSize: Int = 1_000,
        maxPages: Int = 200,
        diagnosticPageByteLimit: Int = 4 * 1024 * 1024
    ) {
        self.session = session
        self.baseURL = baseURL
        self.pageSize = pageSize
        self.maxPages = maxPages
        self.diagnosticPageByteLimit = diagnosticPageByteLimit
    }

    static func fetch(
        homeDirectory: String = RealHomeDirectory.path,
        now: Date = Date(),
        retentionDays: Int,
        session: URLSession = .shared,
        resolutionPlan override: CursorSessionResolutionPlan? = nil,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CursorCostFetchOutcome {
        let plan = override ?? CursorSessionResolver.plan(
            homeDirectory: homeDirectory,
            now: now
        )
        guard !plan.isEmpty else { return .unavailable }

        let normalizedRetention = CostDataSettings.normalizedRetentionDays(retentionDays)
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let since = normalizedRetention > 0
            ? calendar.date(byAdding: .day, value: -(normalizedRetention - 1), to: today)
            : nil
        let fetcher = CursorCostUsageFetcher(session: session)
        let includeEventBatch = eventSink != nil

        // Cursor.app's session and the cookie slots may be entirely different
        // Cursor accounts, and `CostHistoryStore.replaceAndAugment` treats a
        // success as an authoritative replacement of everything retained. So
        // every planned slot goes through the same accumulator and the same
        // all-or-nothing gate: publishing the preferred slot alone would erase
        // the cookie slot's account from history.
        var preparedSnapshots: [PreparedSnapshot] = []
        var allSlotsSucceeded = true

        if let preferred = plan.preferred {
            do {
                preparedSnapshots.append(try await fetcher.prepareSnapshot(
                    cookieHeader: preferred.header,
                    since: since,
                    until: now,
                    now: now,
                    sourceID: sourceIdentifier(for: preferred),
                    includeEventBatch: includeEventBatch
                ))
            } catch let error as QuotaError where error.isCredentialState && !plan.fallbacks.isEmpty {
                // A revoked Cursor.app session is not a partial result — the
                // cookie slots are the whole answer on this machine.
                SafeLog.net("Cursor cost refresh failed: \(SafeLog.sanitize(error.localizedDescription))")
            } catch {
                SafeLog.net("Cursor cost refresh failed: \(SafeLog.sanitize(error.localizedDescription))")
                return .failed
            }
        }

        for resolution in plan.fallbacks {
            do {
                preparedSnapshots.append(try await fetcher.prepareSnapshot(
                    cookieHeader: resolution.header,
                    since: since,
                    until: now,
                    now: now,
                    sourceID: sourceIdentifier(for: resolution),
                    includeEventBatch: includeEventBatch
                ))
            } catch {
                allSlotsSucceeded = false
                SafeLog.net("Cursor cost refresh failed: \(SafeLog.sanitize(error.localizedDescription))")
            }
        }
        guard allSlotsSucceeded, !preparedSnapshots.isEmpty else { return .failed }
        // Desktop and browser slots may represent one account. For opaque
        // slots compare complete streams including timestamps and prices.
        var unique: [PreparedSnapshot] = []
        for candidate in preparedSnapshots {
            if let index = unique.firstIndex(where: { existing in
                if let a = existing.account, let b = candidate.account { return a == b }
                return candidate.eventDigest != nil && existing.eventDigest == candidate.eventDigest
            }) {
                let old = unique[index]
                if candidate.snapshot.jsonlFilesFound > old.snapshot.jsonlFilesFound ||
                    (old.account == nil && candidate.account != nil && candidate.eventDigest == old.eventDigest) {
                    unique[index] = candidate
                }
            } else {
                unique.append(candidate)
            }
        }
        preparedSnapshots = unique
        if let eventSink {
            for prepared in preparedSnapshots {
                if let batch = prepared.eventBatch { await eventSink.consume(batch) }
            }
        }
        var snapshot = CostSnapshotAggregator.combinedSnapshot(
            tool: .cursor, snapshots: preparedSnapshots.map(\.snapshot), now: now)
        if preparedSnapshots.allSatisfy({ $0.account != nil }) {
            let accounts = Dictionary(grouping: preparedSnapshots, by: { $0.account! })
            snapshot.cursorAccountDays = accounts.mapValues {
                CostSnapshotAggregator.combinedDailyHistory($0.map(\.snapshot), calendar: calendar)
            }
        }
        return .success(snapshot)
    }

    /// Whether a Cursor ledger event is Grok Bot's: by the client type the
    /// bot reports, or by the model it is named for.
    static func isGrokBot(clientType: String?, model: String) -> Bool {
        if clientType?.lowercased() == "grok-bot" { return true }
        return model.lowercased().hasPrefix("grok-bot")
    }

    func prepareSnapshot(
        cookieHeader: String,
        since: Date?,
        until: Date?,
        now: Date,
        sourceID: String,
        includeEventBatch: Bool
    ) async throws -> PreparedSnapshot {
        var unusedResponse: CursorDiagnosticBody?
        var pagesRemaining = maxPages
        let events = try await fetchAllEvents(
            cookieHeader: cookieHeader, since: since, until: until,
            diagnostic: false, responseBody: &unusedResponse, pagesRemaining: &pagesRemaining
        )
        var accumulator = CostUsageScanner.CostAggregator(tool: .cursor, now: now)
        var includedEvents = 0
        var pricedEvents: [PricedUsageEvent] = []
        pricedEvents.reserveCapacity(includeEventBatch ? events.count : 0)
        var eventOccurrences: [String: Int] = [:]
        var latestEventDate: Date?
        for event in events {
            guard let date = event.date,
                  let usage = event.tokenUsage,
                  usage.totalTokens > 0
            else { continue }
            let model = event.model.flatMap { $0.isEmpty ? nil : $0 } ?? "cursor-unknown"
            // Cursor's account ledger carries Grok Bot's requests too: the
            // bot reports as its own client type, and its models are named
            // after it. Those are Grok Bot's usage, not the editor's — the
            // same split the quota side makes with the Grok Bot bucket.
            let harness: Harness = Self.isGrokBot(clientType: event.clientType, model: model)
                ? .grokBot
                : .cursor
            let costUSD = usage.totalCents.map { max(0, $0 / 100) }
            accumulator.add(
                at: date,
                model: model,
                input: usage.inputTokens + usage.cacheWriteTokens,
                output: usage.outputTokens,
                cache: usage.cacheReadTokens,
                costUSD: costUSD ?? 0
            )
            if includeEventBatch {
                let seed = event.stableIdentitySeed(model: model)
                let occurrence = (eventOccurrences[seed] ?? 0) + 1
                eventOccurrences[seed] = occurrence
                let sourceKey = PrivacyPreservingHash.fileComponent(
                    prefix: "cursor-event-v1",
                    rawValue: "\(sourceID)|\(seed)|\(occurrence)"
                )
                pricedEvents.append(PricedUsageEvent(
                    event: CostUsageScanCache.ParsedEvent(
                        date: date,
                        model: model,
                        input: usage.inputTokens,
                        output: usage.outputTokens,
                        cache: usage.cacheWriteTokens + usage.cacheReadTokens,
                        cacheCreation: usage.cacheWriteTokens,
                        sourceKey: sourceKey,
                        harness: harness
                    ),
                    costUSD: costUSD
                ))
            }
            if latestEventDate.map({ date > $0 }) ?? true { latestEventDate = date }
            includedEvents += 1
        }
        let eventBatch: UsageEventFileBatch? = if includeEventBatch {
            UsageEventFileBatch(
                // Preserve Cursor as an L2 SubProvider in the request ledger.
                // Provider Mix folds it into SpaceXSI, while the outer cost
                // card independently combines Grok + Cursor snapshots.
                tool: .cursor,
                filePath: "cursor-dashboard://\(sourceID)",
                mtime: latestEventDate ?? now,
                // Synthetic source: use a content-derived fingerprint rather
                // than `(event count, latest timestamp)`. Cursor can correct
                // an existing row in place; the Workbench must then re-ingest
                // the same event identity with its revised tokens/cents.
                size: Self.batchFingerprint(pricedEvents),
                events: pricedEvents
            )
        } else {
            nil
        }
        let signatures = events.compactMap { event -> String? in
            guard let usage = event.tokenUsage, usage.totalTokens > 0, event.date != nil else { return nil }
            let parts = [event.stableIdentitySeed(model: event.model ?? ""), String(usage.inputTokens),
                         String(usage.outputTokens), String(usage.cacheReadTokens), String(usage.cacheWriteTokens),
                         usage.totalCents.map { String($0) } ?? "nil"]
            return parts.joined(separator: "|")
        }
        return PreparedSnapshot(
            snapshot: accumulator.snapshot(jsonlFilesFound: includedEvents),
            eventBatch: eventBatch,
            account: Self.accountFingerprint(cookieHeader),
            eventDigest: signatures.isEmpty ? nil : PrivacyPreservingHash.fileComponent(
                prefix: "cursor-events-v1", rawValue: signatures.sorted().joined(separator: "\n"))
        )
    }

    private static func sessionCookie(in header: String) -> String? {
        let name = "WorkosCursorSessionToken="
        let cookie = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix(name) }
        return cookie.map { String($0.dropFirst(name.count)) }
    }

    private static func accountFingerprint(_ header: String) -> String? {
        guard let decoded = sessionCookie(in: header)?.removingPercentEncoding,
              let jwt = decoded.components(separatedBy: "::").last,
              let identity = try? CursorAppAuthIdentity(jwt: jwt) else { return nil }
        return PrivacyPreservingHash.fileComponent(prefix: "cursor-account-v1", rawValue: identity.userID)
    }

    private static func sourceIdentifier(for resolution: MiscCookieResolver.Resolution) -> String {
        let raw = resolution.slotID?.uuidString ?? resolution.sourceLabel
        return PrivacyPreservingHash.fileComponent(prefix: "cursor-source-v1", rawValue: raw)
    }

    private static func batchFingerprint(_ events: [PricedUsageEvent]) -> Int64 {
        let content = events.map { priced in
            let event = priced.event
            return [
                event.sourceKey ?? "",
                String(event.date.timeIntervalSince1970),
                event.model,
                String(event.input),
                String(event.output),
                String(event.cache),
                event.cacheCreation.map(String.init) ?? "",
                priced.costMicros.map(String.init) ?? "nil"
            ].joined(separator: "|")
        }.joined(separator: "\n")
        let digest = PrivacyPreservingHash.fileComponent(
            prefix: "cursor-batch-v1",
            rawValue: content
        )
        let tail = String(digest.suffix(16))
        let value = Int64(bitPattern: UInt64(tail, radix: 16) ?? 0)
        return value == UsageEventFileBatch.staleFallbackSize ? -2 : value
    }

    func diagnose(cookieHeader: String, since: Date, until: Date) async -> CursorAccountEventsDiagnostic {
        var pagesRemaining = maxPages
        var legacy = await diagnoseLegacy(cookieHeader: cookieHeader, since: since, until: until,
                                          pagesRemaining: &pagesRemaining)
        if legacy.state == .legacyEndpointEmpty || legacy.state == .empty || legacy.state == .decodeError {
            legacy.billingItems = await diagnoseBillingItems(
                cookieHeader: cookieHeader, since: since, until: until, pagesRemaining: pagesRemaining
            )
        }
        return legacy
    }

    private func diagnoseLegacy(
        cookieHeader: String, since: Date, until: Date, pagesRemaining: inout Int
    ) async -> CursorAccountEventsDiagnostic {
        var responseBody: CursorDiagnosticBody?
        do {
            let events = try await fetchAllEvents(
                cookieHeader: cookieHeader, since: since, until: until,
                diagnostic: true, responseBody: &responseBody, pagesRemaining: &pagesRemaining
            )
            typealias Coverage = CursorAccountEventsDiagnostic.SourceCoverage
            var bySource: [Coverage.Source: Coverage] = [:]
            for event in events {
                let source = event.diagnosticSource
                var row = bySource[source, default: Coverage(source: source)]
                row.eventCount += 1
                for field in event.diagnosticFields ?? [] {
                    row.fields[field, default: 0] += 1
                }
                bySource[source] = row
            }
            let coverage = Coverage.Source.allCases.compactMap { bySource[$0] }
            if events.isEmpty {
                return responseBody?.diagnostic(.empty, coverage: coverage) ?? .init(.empty, coverage: coverage)
            }
            return .init(.events, coverage: coverage)
        } catch let error as CursorDiagnosticHTTPError {
            return .init(.httpError, httpStatus: error.status)
        } catch let error as CursorAccountEventsDiagnostic.State {
            if let responseBody, error == .truncated || error == .legacyEndpointEmpty {
                return responseBody.diagnostic(error)
            }
            return .init(error)
        } catch let error as DecodingError {
            return responseBody?.diagnostic(.decodeError, decodingError: error) ?? .init(.decodeError)
        } catch let error as URLError where error.code == .timedOut {
            return .init(.timedOut)
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            return .init(.truncated)
        } catch {
            return .init(.transportError)
        }
    }

    private func fetchAllEvents(
        cookieHeader: String,
        since: Date?,
        until: Date?,
        diagnostic: Bool,
        responseBody: inout CursorDiagnosticBody?,
        pagesRemaining: inout Int
    ) async throws -> [CursorUsageEvent] {
        func incomplete(_ message: String) -> any Error {
            if diagnostic { return CursorAccountEventsDiagnostic.State.truncated }
            return QuotaError.parseFailure(message)
        }

        var pages: [[CursorUsageEvent]] = []
        var expectedTotal: Int?
        var completed = false

        for page in 1...maxPages {
            pagesRemaining -= 1
            let response = try await fetchPage(
                cookieHeader: cookieHeader,
                page: page,
                since: since,
                until: until,
                diagnostic: diagnostic,
                responseBody: &responseBody
            )
            if let total = response.totalUsageEventsCount {
                guard total >= 0 else { throw QuotaError.parseFailure("Cursor event count is negative") }
                if let expectedTotal, expectedTotal != total {
                    throw incomplete("Cursor event count changed during pagination")
                }
                expectedTotal = total
            }
            let pageEvents = response.usageEventsDisplay
            if pageEvents.isEmpty {
                completed = true
                break
            }
            pages.append(pageEvents)
            if pageEvents.count < pageSize {
                completed = true
                break
            }
        }

        let rawEvents = pages.flatMap(\.self)
        guard completed else {
            throw incomplete("Cursor usage pagination reached its safety cap")
        }
        guard let expectedTotal else { return rawEvents }
        guard rawEvents.count >= expectedTotal else {
            throw incomplete("Cursor usage pagination returned a partial result")
        }
        guard rawEvents.count > expectedTotal else { return rawEvents }

        // The endpoint has no stable event id and can repeat exact rows at page
        // boundaries. Remove only the overlap proven by its authoritative count.
        var removalsRemaining = rawEvents.count - expectedTotal
        var reconciled = pages.first ?? []
        for index in pages.indices.dropFirst() {
            let page = pages[index]
            let overlap = Self.boundaryOverlap(
                previousPage: pages[index - 1],
                currentPage: page
            )
            let removalCount = min(overlap, removalsRemaining)
            reconciled.append(contentsOf: page.dropFirst(removalCount))
            removalsRemaining -= removalCount
        }
        guard removalsRemaining == 0, reconciled.count == expectedTotal else {
            throw incomplete("Cursor usage pagination could not reconcile duplicate rows")
        }
        return reconciled
    }

    private func fetchPage(
        cookieHeader: String,
        page: Int,
        since: Date?,
        until: Date?,
        diagnostic: Bool,
        responseBody: inout CursorDiagnosticBody?
    ) async throws -> CursorUsageEventsPage {
        var request = URLRequest(
            url: baseURL.appendingPathComponent("/api/dashboard/get-filtered-usage-events")
        )
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("\(baseURL.scheme ?? "https")://\(baseURL.host ?? "cursor.com")", forHTTPHeaderField: "Origin")
        request.httpBody = try JSONEncoder().encode(CursorFilteredUsageRequest(
            page: page,
            pageSize: pageSize,
            startDate: Self.millisString(since),
            endDate: Self.millisString(until)
        ))

        let data: Data
        let response: URLResponse
        if diagnostic {
            responseBody = nil
            (data, response) = try await boundedDiagnosticPage(request, responseBody: &responseBody)
            if page == 1, responseBody?.isOmittedLegacyPage == true {
                throw CursorAccountEventsDiagnostic.State.legacyEndpointEmpty
            }
        } else {
            (data, response) = try await session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else {
            throw QuotaError.network("Cursor usage returned an invalid response")
        }
        if http.statusCode == 401 || http.statusCode == 403 { throw QuotaError.needsLogin }
        guard http.statusCode == 200 else {
            throw QuotaError.network("Cursor usage returned HTTP \(http.statusCode)")
        }
        do {
            let decoder = JSONDecoder()
            if diagnostic { decoder.userInfo[.cursorFieldCoverage] = true }
            return try decoder.decode(CursorUsageEventsPage.self, from: data)
        } catch {
            if diagnostic { throw error }
            throw QuotaError.parseFailure("Cursor usage events are not parseable: \(error.localizedDescription)")
        }
    }

    private func boundedDiagnosticPage(
        _ request: URLRequest,
        responseBody: inout CursorDiagnosticBody?,
        includeHTTPErrorBody: Bool = false
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else {
            throw CursorAccountEventsDiagnostic.State.transportError
        }
        guard includeHTTPErrorBody || http.statusCode == 200 || http.statusCode == 206 else {
            throw CursorDiagnosticHTTPError(status: http.statusCode)
        }
        var data = Data()
        guard http.expectedContentLength <= Int64(diagnosticPageByteLimit) else {
            responseBody = .init(http: http, data: data, complete: false)
            throw CursorAccountEventsDiagnostic.State.truncated
        }
        do {
            for try await byte in bytes {
                guard data.count < diagnosticPageByteLimit else {
                    responseBody = .init(http: http, data: data, complete: false, observedBytes: data.count + 1)
                    throw CursorAccountEventsDiagnostic.State.truncated
                }
                data.append(byte)
            }
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum
                || (error.code == .networkConnectionLost && !data.isEmpty) {
            responseBody = .init(http: http, data: data, complete: false)
            throw CursorAccountEventsDiagnostic.State.truncated
        }
        let length = http.expectedContentLength
        let complete = http.value(forHTTPHeaderField: "Content-Encoding") != nil || length < 0 || data.count >= length
        responseBody = .init(http: http, data: data, complete: complete)
        if !complete || http.statusCode == 206 { throw CursorAccountEventsDiagnostic.State.truncated }
        guard http.statusCode == 200 else { throw CursorDiagnosticHTTPError(status: http.statusCode) }
        return (data, response)
    }

    private func diagnoseBillingItems(
        cookieHeader: String, since: Date, until: Date, pagesRemaining: Int
    ) async -> CursorAccountEventsDiagnostic.BillingItems {
        typealias Coverage = CursorAccountEventsDiagnostic.SourceCoverage
        // Keep only the current bounded page and aggregate field counts.
        var latest: CursorDiagnosticBody?
        var cursor: String?
        var seenCursors = Set<String>()
        var populatedShape: CursorResponseShape?
        var bySource: [Coverage.Source: Coverage] = [:]
        var statistics = CursorBillingStatisticsAccumulator()
        do {
            for _ in 0..<pagesRemaining {
                try Task.checkCancellation()
                let request = try billingItemsRequest(cookieHeader: cookieHeader, since: since, until: until, cursor: cursor)
                latest = nil
                let (data, _) = try await boundedDiagnosticPage(
                    request, responseBody: &latest, includeHTTPErrorBody: true
                )
                let page = try JSONDecoder().decode(CursorBillingItemsPage.self, from: data)
                if populatedShape == nil, !page.data.isEmpty {
                    populatedShape = latest?.diagnostic(.events, billingItems: true).responseShape
                }
                for item in page.data {
                    let source = item.source
                    statistics.add(item, source: source)
                    var counts = bySource[source, default: Coverage(source: source)]
                    counts.eventCount += 1
                    for name in item.coveredFields { counts.fields[name, default: 0] += 1 }
                    bySource[source] = counts
                }
                guard page.pagination?.hasMore == true else {
                    let coverage = Coverage.Source.allCases.compactMap { bySource[$0] }
                    let state: CursorAccountEventsDiagnostic.State = coverage.isEmpty ? .empty : .events
                    let diagnostic = CursorAccountEventsDiagnostic(
                        state, httpStatus: latest?.http.statusCode, coverage: coverage,
                        responseShape: populatedShape ?? latest?.diagnostic(.empty, billingItems: true).responseShape
                    )
                    return .init(diagnostic, statistics: statistics.snapshot())
                }
                guard let next = page.pagination?.nextCursor, Self.isSafePageCursor(next, cookieHeader: cookieHeader),
                      seenCursors.insert(next).inserted else {
                    throw DecodingError.dataCorrupted(.init(
                        codingPath: [BillingPaginationKey.pagination, BillingPaginationKey.nextCursor],
                        debugDescription: "Invalid Cursor billing continuation"
                    ))
                }
                cursor = next
            }
            return .init(latest?.diagnostic(.truncated, billingItems: true) ?? .init(.truncated))
        } catch let error as DecodingError {
            return .init(latest?.diagnostic(.decodeError, decodingError: error, billingItems: true) ?? .init(.decodeError))
        } catch let error as CursorDiagnosticHTTPError {
            return .init(latest?.diagnostic(.httpError, billingItems: true) ?? .init(.httpError, httpStatus: error.status))
        } catch let error as CursorAccountEventsDiagnostic.State {
            return .init(latest?.diagnostic(error, billingItems: true) ?? .init(error))
        } catch let error as URLError where error.code == .timedOut {
            return .init(latest?.diagnostic(.timedOut, billingItems: true) ?? .init(.timedOut))
        } catch {
            return .init(latest?.diagnostic(.transportError, billingItems: true) ?? .init(.transportError))
        }
    }

    private enum BillingPaginationKey: String, CodingKey {
        case pagination, nextCursor
    }

    private func billingItemsRequest(
        cookieHeader: String, since: Date, until: Date, cursor: String?
    ) throws -> URLRequest {
        let endpoint = baseURL.appendingPathComponent("/api/dashboard/v2/query-billing-items")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw CursorAccountEventsDiagnostic.State.transportError
        }
        let dates = ISO8601DateFormatter()
        components.queryItems = [
            URLQueryItem(name: "scope", value: "user"),
            URLQueryItem(name: "startTime", value: dates.string(from: since)),
            URLQueryItem(name: "endTime", value: dates.string(from: until)),
            URLQueryItem(name: "pageSize", value: String(min(pageSize, 500)))
        ]
        if let cursor { components.queryItems?.append(URLQueryItem(name: "cursor", value: cursor)) }
        // RFC 3986 permits literal plus in queries, but form decoders turn it into space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw CursorAccountEventsDiagnostic.State.transportError }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        return request
    }

    private static func isSafePageCursor(_ cursor: String, cookieHeader: String) -> Bool {
        // Opaque continuation: 1–4096 ASCII bytes from the Base64 and Base64URL alphabets.
        let bytes = cursor.utf8
        guard !bytes.isEmpty, bytes.count <= 4096, bytes.allSatisfy({ byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || byte == 45 || byte == 95 || byte == 43 || byte == 47 || byte == 61
        }), let cookie = sessionCookie(in: cookieHeader),
            let decoded = cookie.removingPercentEncoding,
            let token = decoded.components(separatedBy: "::").last, !token.isEmpty else { return false }

        // A reflected credential must never become part of the request URL.
        for secret in Set([cookie, decoded, token]) {
            let base64 = Data(secret.utf8).base64EncodedString()
            let unpadded = base64.replacingOccurrences(of: "=", with: "")
            let base64URL = unpadded.replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
            if cursor.contains(secret) || cursor.contains(unpadded) || cursor.contains(base64URL) {
                return false
            }
        }
        return true
    }

    private static func millisString(_ date: Date?) -> String? {
        date.map { String(Int64(($0.timeIntervalSince1970 * 1_000).rounded())) }
    }

    private static func boundaryOverlap(
        previousPage: [CursorUsageEvent],
        currentPage: [CursorUsageEvent]
    ) -> Int {
        let limit = min(previousPage.count, currentPage.count)
        guard limit > 0 else { return 0 }
        for count in stride(from: limit, through: 1, by: -1)
            where previousPage.suffix(count).elementsEqual(currentPage.prefix(count)) {
            return count
        }
        return 0
    }
}

struct CursorDiagnosticHTTPError: Error {
    let status: Int
}

private extension CodingUserInfoKey {
    static let cursorFieldCoverage = CodingUserInfoKey(rawValue: "cursorFieldCoverage")!
}

private struct CursorFilteredUsageRequest: Encodable {
    let page: Int
    let pageSize: Int
    let startDate: String?
    let endDate: String?
}

private struct CursorUsageEventsPage: Decodable {
    let totalUsageEventsCount: Int?
    let usageEventsDisplay: [CursorUsageEvent]

    private enum CodingKeys: String, CodingKey {
        case totalUsageEventsCount
        case usageEventsDisplay
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if decoder.userInfo[.cursorFieldCoverage] as? Bool == true {
            let count = container.contains(.totalUsageEventsCount)
                ? try container.decode(CursorFlexibleNumber.self, forKey: .totalUsageEventsCount)
                : nil
            totalUsageEventsCount = count?.validNonnegativeInt
            if count != nil, totalUsageEventsCount == nil {
                throw DecodingError.dataCorruptedError(forKey: .totalUsageEventsCount, in: container,
                                                       debugDescription: "Invalid Cursor event count")
            }
        } else {
            totalUsageEventsCount = (try? container.decode(CursorFlexibleNumber.self, forKey: .totalUsageEventsCount))?
                .nonnegativeInt
        }
        self.usageEventsDisplay = try container.decode(
            [CursorUsageEvent].self,
            forKey: .usageEventsDisplay
        )
    }
}

private struct CursorUsageEvent: Decodable, Hashable {
    let timestamp: CursorFlexibleNumber?
    let model: String?
    let tokenUsage: CursorEventTokenUsage?
    let kind: String?
    let isHeadless: Bool?
    let clientType: String?
    let diagnosticFields: Set<String>?

    private enum CodingKeys: String, CodingKey {
        case timestamp, model, tokenUsage, kind, isHeadless, clientType
        case id, eventId, usageEventId, requestId, deviceId, machineId, clientId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try container.decodeIfPresent(CursorFlexibleNumber.self, forKey: .timestamp)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        tokenUsage = try container.decodeIfPresent(CursorEventTokenUsage.self, forKey: .tokenUsage)
        kind = try container.decodeIfPresent(String.self, forKey: .kind)
        isHeadless = try container.decodeIfPresent(Bool.self, forKey: .isHeadless)
        clientType = try container.decodeIfPresent(String.self, forKey: .clientType)

        guard decoder.userInfo[.cursorFieldCoverage] as? Bool == true else {
            diagnosticFields = nil
            return
        }

        let identifiers: [CodingKeys] = [.id, .eventId, .usageEventId, .requestId, .deviceId, .machineId, .clientId]
        var fields = Set<String>()
        for key in identifiers {
            if let value = try? container.decode(String.self, forKey: key),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fields.insert(key.stringValue)
            } else if (try? container.decode(Int.self, forKey: key)) != nil {
                fields.insert(key.stringValue)
            }
        }
        if model?.isEmpty == false { fields.insert("model") }
        if clientType?.isEmpty == false { fields.insert("clientType") }
        if let milliseconds = timestamp?.doubleValue, milliseconds.isFinite, milliseconds > 0 {
            fields.insert("timestamp")
        }
        if let tokenUsage {
            if tokenUsage.inputTokensRaw?.validNonnegativeInt != nil { fields.insert("tokenUsage.inputTokens") }
            if tokenUsage.outputTokensRaw?.validNonnegativeInt != nil { fields.insert("tokenUsage.outputTokens") }
            if tokenUsage.cacheReadTokensRaw?.validNonnegativeInt != nil { fields.insert("tokenUsage.cacheReadTokens") }
            if tokenUsage.cacheWriteTokensRaw?.validNonnegativeInt != nil { fields.insert("tokenUsage.cacheWriteTokens") }
        }
        diagnosticFields = fields
    }

    var diagnosticSource: CursorAccountEventsDiagnostic.SourceCoverage.Source {
        if CursorCostUsageFetcher.isGrokBot(clientType: clientType, model: model ?? "") { return .botOrCloud }
        switch clientType?.lowercased() {
        case "cli", "cursor-cli", "grok-cli": return .cli
        case "desktop", "cursor", "cursor-desktop", "grok-desktop", "editor": return .desktop
        case "cloud", "cloud-agent", "background-agent", "bot": return .botOrCloud
        default: return .unknown
        }
    }

    var date: Date? {
        guard let milliseconds = timestamp?.doubleValue,
              milliseconds.isFinite,
              milliseconds > 0
        else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1_000)
    }

    func stableIdentitySeed(model resolvedModel: String) -> String {
        [
            timestamp?.stableValue ?? "",
            resolvedModel,
            kind ?? "",
            isHeadless.map(String.init) ?? "",
            clientType ?? ""
        ].joined(separator: "|")
    }
}

private struct CursorEventTokenUsage: Decodable, Hashable {
    let inputTokensRaw: CursorFlexibleNumber?
    let outputTokensRaw: CursorFlexibleNumber?
    let cacheWriteTokensRaw: CursorFlexibleNumber?
    let cacheReadTokensRaw: CursorFlexibleNumber?
    let totalCentsRaw: CursorFlexibleNumber?

    private enum CodingKeys: String, CodingKey {
        case inputTokensRaw = "inputTokens"
        case outputTokensRaw = "outputTokens"
        case cacheWriteTokensRaw = "cacheWriteTokens"
        case cacheReadTokensRaw = "cacheReadTokens"
        case totalCentsRaw = "totalCents"
    }

    var inputTokens: Int { inputTokensRaw?.nonnegativeInt ?? 0 }
    var outputTokens: Int { outputTokensRaw?.nonnegativeInt ?? 0 }
    var cacheWriteTokens: Int { cacheWriteTokensRaw?.nonnegativeInt ?? 0 }
    var cacheReadTokens: Int { cacheReadTokensRaw?.nonnegativeInt ?? 0 }
    var totalCents: Double? { totalCentsRaw?.doubleValue }

    var totalTokens: Int {
        var total = 0
        for value in [inputTokens, outputTokens, cacheWriteTokens, cacheReadTokens] {
            let (sum, overflow) = total.addingReportingOverflow(value)
            guard !overflow else { return 0 }
            total = sum
        }
        return total
    }
}

private enum CursorFlexibleNumber: Decodable, Hashable {
    case integer(Int64)
    case decimal(Double)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int64.self) {
            self = .integer(value)
            return
        }
        if let value = try? container.decode(Double.self), value.isFinite {
            self = .decimal(value)
            return
        }
        if let raw = try? container.decode(String.self),
           let value = Double(raw), value.isFinite {
            self = .decimal(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid Cursor number")
    }

    var doubleValue: Double {
        switch self {
        case .integer(let value): return Double(value)
        case .decimal(let value): return value
        }
    }

    var nonnegativeInt: Int { validNonnegativeInt ?? 0 }

    var validNonnegativeInt: Int? {
        switch self {
        case .integer(let value):
            guard value >= 0 else { return nil }
            return Int(exactly: value)
        case .decimal(let value):
            guard value >= 0 else { return nil }
            return Int(exactly: value)
        }
    }

    var stableValue: String {
        switch self {
        case .integer(let value): return String(value)
        case .decimal(let value): return String(value)
        }
    }
}

extension CursorCostUsageFetcher {
    func cloudEvents(header: String, window: CursorCloudWindow,
                     allowed: @Sendable () async -> Bool) async throws -> [CursorCloudEvent] {
        typealias State = CursorAccountEventsDiagnostic.State
        var remaining = min(20, maxPages)
        var events: [String: CursorCloudEvent] = [:]
        let clock = CursorBillingStatisticsAccumulator()
        for range in window.ranges {
            var seen = Set<String>()
            var cursor: String?
            repeat {
                try Task.checkCancellation()
                guard remaining > 0 else { throw State.truncated }
                remaining -= 1
                guard await allowed() else { throw State.disabled }
                guard await ExitRegionGuard.shared.evaluate(.tool(.cursor)).allowsRequest else {
                    throw State.transportError
                }
                let request = try billingItemsRequest(cookieHeader: header, since: range.lowerBound,
                                                      until: range.upperBound, cursor: cursor)
                var body: CursorDiagnosticBody?
                let (data, _) = try await boundedDiagnosticPage(request, responseBody: &body)
                let page = try JSONDecoder().decode(CursorBillingItemsPage.self, from: data)
                for item in page.data {
                    guard let event = CursorCloudEvent(item, account: window.account, range: range, clock: clock)
                    else { continue }
                    if let old = events.updateValue(event, forKey: event.key), old != event { throw State.decodeError }
                }
                guard page.pagination?.hasMore == true else { break }
                guard let next = page.pagination?.nextCursor, Self.isSafePageCursor(next, cookieHeader: header),
                      seen.insert(next).inserted else { throw State.decodeError }
                cursor = next
            } while true
        }
        return Array(events.values)
    }
}
