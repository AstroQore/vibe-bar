import XCTest
@testable import VibeBarCore

/// The Usage page's filtering, export, range, metric and speed-label logic,
/// from hand-built values. UTC throughout so nothing depends on the machine.
final class UsagePageInsightsTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    private func ts(_ iso: String) -> Int64 { Int64(date(iso).timeIntervalSince1970) }

    private func row(
        _ id: Int64,
        at iso: String,
        harness: Harness = .claudeCode,
        model: String = "claude-sonnet-4-5",
        output: Int64 = 100,
        session: String? = nil,
        durationMs: Int64? = nil,
        firstTokenMs: Int64? = nil,
        cost: Int64? = 1_000
    ) -> UsageRequestRow {
        UsageRequestRow(
            id: id, date: date(iso), tool: .claude, harness: harness, model: model,
            freshInput: 10, output: output, cacheRead: 5, cacheCreation: 1,
            costMicros: cost, serviceTier: nil, sessionId: session, sourceKey: nil,
            durationMs: durationMs, firstTokenMs: firstTokenMs
        )
    }

    // MARK: Ranges

    func testLast24HoursIsHourAligned() {
        let now = date("2026-05-07T12:34:56Z")
        let interval = UsageDashboardRange.last24Hours.interval(now: now, earliest: nil, calendar: utc)
        XCTAssertEqual(interval.start, date("2026-05-06T13:00:00Z"))
        XCTAssertEqual(interval.end, now)
        // The start only moves on the hour.
        let later = UsageDashboardRange.last24Hours.interval(now: date("2026-05-07T12:59:00Z"), earliest: nil, calendar: utc)
        XCTAssertEqual(later.start, interval.start)
    }

    func testCustomRangeCoversWholeDaysAndClampsToNow() {
        let now = date("2026-05-07T12:00:00Z")
        let past = UsageCustomRange(start: date("2026-05-03T15:00:00Z"), end: date("2026-05-01T09:00:00Z"))
        XCTAssertEqual(past.start, date("2026-05-01T09:00:00Z"), "reversed ends are swapped")
        let interval = past.interval(now: now, calendar: utc)
        XCTAssertEqual(interval.start, date("2026-05-01T00:00:00Z"))
        XCTAssertEqual(interval.end, date("2026-05-04T00:00:00Z"))
        XCTAssertEqual(past.dayCount(calendar: utc), 3)

        let throughToday = UsageCustomRange(start: date("2026-05-06T00:00:00Z"), end: date("2026-05-20T00:00:00Z"))
        let clamped = throughToday.interval(now: now, calendar: utc)
        XCTAssertEqual(clamped.start, date("2026-05-06T00:00:00Z"))
        XCTAssertEqual(clamped.end, now, "a future end stops at now")

        let custom = UsageDashboardRange.custom.interval(now: now, earliest: nil, custom: past, calendar: utc)
        XCTAssertEqual(custom, interval)
        XCTAssertFalse(UsageDashboardRange.presets.contains(.custom))
        XCTAssertTrue(UsageDashboardRange.presets.contains(.last24Hours))
    }

    func testLast24HoursTrendIsHourly() {
        let interval = DateInterval(start: date("2026-05-06T13:00:00Z"), end: date("2026-05-07T12:30:00Z"))
        var facts = UsageLedgerDashboardFacts()
        facts.slots = [
            .init(start: ts("2026-05-06T14:15:00Z"), harness: .codex, requests: 2,
                  tokens: UsageTokenSplit(input: 100, output: 20), costMicros: 300, unpriced: 0),
            .init(start: ts("2026-05-07T09:00:00Z"), harness: .claudeCode, requests: 4,
                  tokens: UsageTokenSplit(input: 50, output: 10), costMicros: 200, unpriced: 0),
        ]
        let inputs = UsageDashboardInputs(
            query: UsageDashboardQuery(range: .last24Hours, interval: interval),
            now: interval.end, calendar: utc, ledger: facts
        )
        let trend = UsageDashboardBuilder.build(inputs).trend
        XCTAssertEqual(trend.bucket, .hour)
        XCTAssertEqual(trend.points.count, 24)
        let first = trend.points.first { $0.start == date("2026-05-06T14:00:00Z") }
        XCTAssertEqual(first?.byHarness.first?.requests, 2, "the harness split carries requests")
    }

    // MARK: Rankings

    func testRankingOrdersBySelectedMetric() {
        let totals: [String: UsageDashboardBuilder.RankingTotal] = [
            "a": .init(tokens: 1_000, costMicros: 10, requests: 1),
            "b": .init(tokens: 500, costMicros: 90, requests: 3),
            "c": .init(tokens: 10, costMicros: 0, requests: 9),
        ]
        let byTokens = UsageDashboardBuilder.ranking(totals, metric: .tokens, title: { $0 })
        let byCost = UsageDashboardBuilder.ranking(totals, metric: .cost, title: { $0 })
        let byRequests = UsageDashboardBuilder.ranking(totals, metric: .requests, title: { $0 })
        XCTAssertEqual(byTokens.rows.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(byCost.rows.map(\.id), ["b", "a", "c"])
        XCTAssertEqual(byRequests.rows.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(byCost.rows.first?.share ?? 0, 0.9, accuracy: 1e-9)
        XCTAssertEqual(byRequests.totalRequests, 13)
        XCTAssertEqual(byCost.totalCostMicros, 100)
        XCTAssertEqual(byCost.metric, .cost)
    }

    func testRankingRemainderPerMetric() {
        var totals: [String: UsageDashboardBuilder.RankingTotal] = [:]
        for index in 0..<8 { totals["k\(index)"] = .init(tokens: Int64(100 - index), costMicros: Int64(index), requests: 1) }
        let ranking = UsageDashboardBuilder.ranking(totals, metric: .cost, title: { $0 })
        XCTAssertEqual(ranking.rows.count, UsageDashboardBuilder.rankingLimit)
        XCTAssertEqual(ranking.remainderCount, 2)
        XCTAssertEqual(ranking.remainderCostMicros, 0 + 1)
        XCTAssertEqual(ranking.remainderRequests, 2)
    }

    // MARK: Trend breakdown

    func testBreakdownBucketsDaysAndKeepsTheRemainder() {
        let interval = DateInterval(start: date("2026-05-01T00:00:00Z"), end: date("2026-05-03T12:00:00Z"))
        let query = UsageDashboardQuery(range: .custom, interval: interval, harnesses: [.claudeCode])
        let trend = UsageDashboardSnapshot.Trend(bucket: .day, points: [
            .init(start: date("2026-05-01T00:00:00Z"), promptTokens: 80, outputTokens: 20, requests: 5, costMicros: 50),
            .init(start: date("2026-05-02T00:00:00Z"), promptTokens: 0, outputTokens: 0, requests: 0, costMicros: 0),
            .init(start: date("2026-05-03T00:00:00Z"), promptTokens: 10, outputTokens: 0, requests: 1, costMicros: 5),
        ])
        var facts = UsageLedgerDashboardFacts()
        facts.days = [
            .init(day: "2026-05-01", harness: .claudeCode, requests: 3, tokens: UsageTokenSplit(input: 60), costMicros: 30, unpriced: 0),
            .init(day: "2026-05-01", harness: .codex, requests: 9, tokens: UsageTokenSplit(input: 999), costMicros: 999, unpriced: 0),
            .init(day: "2026-05-03", harness: .claudeCode, requests: 1, tokens: UsageTokenSplit(input: 10), costMicros: 5, unpriced: 0),
            .init(day: "2026-04-20", harness: .claudeCode, requests: 7, tokens: UsageTokenSplit(input: 7), costMicros: 7, unpriced: 0),
        ]
        let values = UsageTrendBreakdownBuilder.values(facts: facts, query: query, trend: trend, calendar: utc)
        XCTAssertEqual(values.map(\.requests), [3, 0, 1], "harness filter and range applied")
        XCTAssertEqual(values.map(\.tokens), [60, 0, 10])

        let breakdown = UsageTrendBreakdownBuilder.build(
            trend: trend, dimension: .model, metric: .tokens,
            keyed: [("opus", "Opus", values), ("empty", "Empty", Array(repeating: .zero, count: 3))]
        )
        XCTAssertEqual(breakdown.series.map(\.key), ["opus", nil], "zero series dropped, remainder last")
        XCTAssertEqual(breakdown.series.last?.values.map(\.tokens), [40, 0, 0])
        XCTAssertEqual(breakdown.series.last?.values.map(\.requests), [2, 0, 0])
    }

    func testBreakdownHourlyUsesSlots() {
        let interval = DateInterval(start: date("2026-05-07T00:00:00Z"), end: date("2026-05-07T03:00:00Z"))
        let query = UsageDashboardQuery(range: .today, interval: interval)
        let trend = UsageDashboardSnapshot.Trend(bucket: .hour, points: (0..<3).map {
            .init(start: date("2026-05-07T00:00:00Z").addingTimeInterval(Double($0) * 3_600), requests: 1)
        })
        var facts = UsageLedgerDashboardFacts()
        facts.slots = [
            .init(start: ts("2026-05-07T01:45:00Z"), harness: .codex, requests: 2, tokens: UsageTokenSplit(output: 9), costMicros: 4, unpriced: 0),
        ]
        let values = UsageTrendBreakdownBuilder.values(facts: facts, query: query, trend: trend, calendar: utc)
        XCTAssertEqual(values.map(\.requests), [0, 2, 0])
    }

    // MARK: Year heatmap

    func testYearHeatmapLeavesUncoveredDaysEmpty() throws {
        let now = date("2026-05-07T12:00:00Z") // a Thursday
        let interval = UsageYearHeatmapBuilder.interval(now: now, calendar: utc)
        XCTAssertEqual(utc.component(.weekday, from: interval.start), 2, "columns start on Monday")
        let days: [UsageLedgerDashboardFacts.DayRow] = [
            .init(day: "2026-05-05", harness: .claudeCode, requests: 4, tokens: UsageTokenSplit(input: 40), costMicros: 8, unpriced: 0),
            .init(day: "2026-05-05", harness: .codex, requests: 1, tokens: UsageTokenSplit(input: 10), costMicros: 2, unpriced: 0),
        ]
        let year = UsageYearHeatmapBuilder.build(
            days: days, includes: { $0 == .claudeCode }, now: now,
            coverageStart: date("2026-05-04T08:00:00Z"), calendar: utc
        )
        XCTAssertEqual(year.weekStarts.count, UsageYearHeatmap.weekCount)
        XCTAssertEqual(year.cells.count, UsageYearHeatmap.weekCount * 7)
        let last = UsageYearHeatmap.weekCount - 1
        XCTAssertEqual(year.weekStarts[last], date("2026-05-04T00:00:00Z"))
        XCTAssertEqual(year.cell(week: last, weekday: 0)?.requests, 0, "a covered day without usage is a real zero")
        XCTAssertEqual(year.cell(week: last, weekday: 1)?.requests, 4)
        XCTAssertEqual(year.cell(week: last, weekday: 1)?.tokens, 40)
        XCTAssertNotNil(year.cell(week: last, weekday: 3), "today")
        XCTAssertNil(year.cell(week: last, weekday: 4), "the future has no cell")
        XCTAssertNil(year.cell(week: last - 1, weekday: 6), "before coverage has no cell")
        XCTAssertEqual(year.activeDays, 1)
        XCTAssertEqual(year.maximum(.cost), 8)
        XCTAssertEqual(year.coversFrom, date("2026-05-04T00:00:00Z"))
    }

    func testYearHeatmapWithoutCoverageIsEmpty() {
        let year = UsageYearHeatmapBuilder.build(days: [], includes: { _ in true }, now: date("2026-05-07T12:00:00Z"), coverageStart: nil, calendar: utc)
        XCTAssertTrue(year.isEmpty)
        XCTAssertTrue(year.cells.allSatisfy { $0 == nil })
    }

    // MARK: Speed kind

    func testSpeedKind() {
        XCTAssertNil(UsageRequestSpeedKind.classify(output: 100, durationMs: nil, firstTokenMs: nil))
        XCTAssertNil(UsageRequestSpeedKind.classify(output: 100, durationMs: 200, firstTokenMs: nil), "too short to time")
        XCTAssertNil(UsageRequestSpeedKind.classify(output: 0, durationMs: 4_000, firstTokenMs: 1_000))
        XCTAssertEqual(UsageRequestSpeedKind.classify(output: 100, durationMs: 4_000, firstTokenMs: 1_000), .measured)
        XCTAssertEqual(UsageRequestSpeedKind.classify(output: 100, durationMs: 4_000, firstTokenMs: nil), .estimated)
        XCTAssertEqual(UsageRequestSpeedKind.classify(output: 100, durationMs: 4_000, firstTokenMs: 5_000), .estimated, "a first block past the end is unusable")
        XCTAssertEqual(UsageRequestSpeedKind.classify(output: 100, durationMs: 4_000, firstTokenMs: 3_800), .lowerBound)
        XCTAssertEqual(UsageRequestSpeedKind.estimated.prefix, "≈")
        XCTAssertEqual(UsageRequestSpeedKind.lowerBound.prefix, "≥")
        XCTAssertEqual(UsageRequestSpeedKind.measured.prefix, "")
        XCTAssertEqual(row(1, at: "2026-05-07T12:00:00Z", durationMs: 2_000, firstTokenMs: 1_900).speedKind, .lowerBound)
    }

    // MARK: Search

    func testSearchPlanResolvesModelsProjectsAndSessions() throws {
        let plan = try XCTUnwrap(UsageRequestSearchPlan(
            text: "  Alpha ",
            models: ["gpt-5", "claude-sonnet-4-5"],
            projects: [
                .init(path: "/Users/example/Code/alpha", name: "alpha", tokens: 10),
                .init(path: "/Users/example/Code/beta", name: "beta", tokens: 5),
            ],
            sessions: [
                "s1": UsageRequestSessionInfo(title: "Alpha refactor", projectPath: nil),
                "s2": UsageRequestSessionInfo(title: "Other", projectPath: "/Users/example/Code/alpha"),
                "s3": UsageRequestSessionInfo(title: "Other", projectPath: "/Users/example/Code/beta"),
            ]
        ))
        XCTAssertEqual(plan.projects, ["/Users/example/Code/alpha"])
        XCTAssertEqual(plan.sessionIDs, ["s1", "s2"])
        XCTAssertTrue(plan.models.isEmpty)
        XCTAssertTrue(plan.matches(row(1, at: "2026-05-07T12:00:00Z", session: "s1")))
        XCTAssertTrue(plan.matches(row(2, at: "2026-05-07T12:00:00Z", session: "s2")))
        XCTAssertFalse(plan.matches(row(3, at: "2026-05-07T12:00:00Z", session: "s3")))
        XCTAssertFalse(plan.matches(row(4, at: "2026-05-07T12:00:00Z", harness: .codex, model: "gpt-5")))

        let byModel = try XCTUnwrap(UsageRequestSearchPlan(text: "SONNET", models: ["claude-sonnet-4-5"], projects: [], sessions: [:]))
        XCTAssertEqual(byModel.models, ["claude-sonnet-4-5"])
        XCTAssertTrue(byModel.matches(row(5, at: "2026-05-07T12:00:00Z")))
        let byHarness = try XCTUnwrap(UsageRequestSearchPlan(text: "codex", models: [], projects: [], sessions: [:]))
        XCTAssertTrue(byHarness.matches(row(6, at: "2026-05-07T12:00:00Z", harness: .codex, model: "gpt-5")))
        XCTAssertNil(UsageRequestSearchPlan(text: "   ", models: [], projects: [], sessions: [:]))
    }

    // MARK: Merged reading

    /// A newest-first keyset stream over fixed rows, `size` per page.
    private func pages(_ rows: [UsageRequestRow], size: Int) -> @Sendable (UsageRequestCursor?) -> UsageRequestPage {
        let sorted = rows.sorted { UsageRequestMerger.isNewer(UsageRequestMerger.key($0), than: UsageRequestMerger.key($1)) }
        return { cursor in
            let remaining = cursor.map { cursor in sorted.filter { UsageRequestMerger.isNewer(cursor, than: UsageRequestMerger.key($0)) } } ?? sorted
            let page = Array(remaining.prefix(size))
            let next = page.count == size ? page.last.map(UsageRequestMerger.key) : nil
            return UsageRequestPage(rows: page, totalCount: nil, pageSize: size, cursor: cursor, nextCursor: next)
        }
    }

    func testMergerInterleavesStreamsNewestFirstWithoutDuplicates() async throws {
        let main = [
            row(1, at: "2026-05-07T10:00:00Z", model: "match"),
            row(2, at: "2026-05-07T09:00:00Z", model: "skip"),
            row(3, at: "2026-05-07T08:00:00Z", model: "match"),
            row(4, at: "2026-05-07T07:00:00Z", model: "skip"),
        ]
        let project = [
            row(2, at: "2026-05-07T09:00:00Z", model: "skip"),
            row(5, at: "2026-05-07T08:30:00Z", model: "skip"),
            row(3, at: "2026-05-07T08:00:00Z", model: "match"),
        ]
        let streams = [pages(main, size: 1), pages(project, size: 2)]
        let merger = UsageRequestMerger(
            streams: [UsageRequestMerger.Stream { $0.model == "match" }, UsageRequestMerger.Stream()],
            pageSize: 1
        ) { index, cursor in streams[index](cursor) }
        let first = try await merger.next(count: 2)
        XCTAssertEqual(first.map(\.id), [1, 2])
        let rest = try await merger.next(count: 10)
        XCTAssertEqual(rest.map(\.id), [5, 3])
        let more = await merger.hasMore
        XCTAssertFalse(more)
    }

    func testMergerStopsAtTheScanBudget() async throws {
        let rows = (0..<50).map { row(Int64($0), at: "2026-05-07T10:00:00Z", model: $0 == 5 ? "match" : "skip") }
        let stream = pages(rows, size: 10)
        let merger = UsageRequestMerger(streams: [UsageRequestMerger.Stream { $0.model == "match" }], pageSize: 10) { _, cursor in
            stream(cursor)
        }
        let first = try await merger.next(count: 5, scanBudget: 20)
        XCTAssertTrue(first.isEmpty)
        let pending = await merger.hasMore
        XCTAssertTrue(pending, "the budget paused the scan; more can be read")
        let second = try await merger.next(count: 5)
        XCTAssertEqual(second.map(\.id), [5])
        let scanned = await merger.scannedRows
        XCTAssertEqual(scanned, 50)
    }

    // MARK: CSV

    func testCSVEscapesMasksAndAbbreviates() throws {
        let rows = [
            UsageRequestExportRow(
                row: row(7, at: "2026-05-07T10:00:00Z", output: 300, session: "s-1", durationMs: 3_000, firstTokenMs: 1_000, cost: 1_234_567),
                sessionTitle: "=SUM(A1), ask person@example.com \"now\"",
                projectPath: "/Users/example/Code/alpha"
            ),
            UsageRequestExportRow(row: row(8, at: "2026-05-07T09:00:00Z", cost: nil)),
        ]
        let csv = UsageRequestCSV.document(rows, homeDirectory: "/Users/example", timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(csv.hasPrefix("\u{FEFF}timestamp,harness,model,project,session_title"))
        let lines = csv.dropFirst().components(separatedBy: "\r\n")
        XCTAssertEqual(lines.count, 4, "header, two rows, trailing break")
        XCTAssertEqual(lines[0].split(separator: ",").count, UsageRequestCSV.columns.count)
        let first = lines[1]
        XCTAssertTrue(first.hasPrefix("2026-05-07T10:00:00Z,Claude Code,claude-sonnet-4-5,~/Code/alpha,"))
        XCTAssertTrue(first.contains("\"'=SUM(A1), ask p••••@example.com \"\"now\"\"\""), first)
        XCTAssertFalse(first.contains("person@example.com"))
        XCTAssertTrue(first.contains(",1.234567,"))
        XCTAssertTrue(first.hasSuffix(",100.00,measured,"), "status is the last column, empty when unknown")
        let second = lines[2]
        XCTAssertTrue(second.contains(",,"), "unpriced cost stays empty")
        XCTAssertTrue(second.hasSuffix(",,"), "no timing, no speed kind")
    }

    func testCSVHelpers() {
        XCTAssertEqual(UsageRequestCSV.usd(5), "0.000005")
        XCTAssertEqual(UsageRequestCSV.usd(12_000_000), "12.000000")
        XCTAssertEqual(UsageRequestCSV.escape("plain"), "plain")
        XCTAssertEqual(UsageRequestCSV.escape("a\nb"), "\"a\nb\"")
        XCTAssertEqual(UsageRequestCSV.text("+1", homeDirectory: ""), "'+1")
        XCTAssertEqual(
            UsageRequestCSV.maskingEmails(in: "a bob@c.io and dee@e.org"),
            "a \(EmailMasker.mask("bob@c.io")) and \(EmailMasker.mask("dee@e.org"))"
        )
        XCTAssertEqual(UsageRequestCSV.maskingEmails(in: "no address"), "no address")
        XCTAssertEqual(
            UsageRequestCSV.suggestedFileName(now: date("2026-05-07T23:30:00Z"), calendar: utc),
            "vibe-bar-requests-2026-05-07.csv"
        )
    }

    // MARK: Quota presentation

    func testQuotaTableRowsAndMasking() {
        let bucket = QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 72.4)
        let account = UsageQuotaTable.Account(tool: .claude, accountId: "acct-1", label: "person@example.com", plan: "Max", buckets: [bucket])
        let used = UsageQuotaTable.rows([account], mode: .used, masked: false)
        XCTAssertEqual(used.first?.shownPercent ?? -1, 72.4, accuracy: 1e-9)
        XCTAssertEqual(used.first?.accountLabel, "person@example.com")
        let remaining = UsageQuotaTable.rows([account], mode: .remaining, masked: true)
        XCTAssertEqual(remaining.first?.shownPercent ?? -1, 27.6, accuracy: 1e-9)
        XCTAssertEqual(remaining.first?.accountLabel, EmailMasker.mask("person@example.com"))
        XCTAssertEqual(UsageAccountLabel.display("work-alias", masked: true), EmailMasker.mask("work-alias"))
        XCTAssertNil(UsageAccountLabel.display("  ", masked: false))
        XCTAssertEqual(UsageQuotaTable.shownPercent(used: 140, mode: .remaining), 0)
        XCTAssertEqual(UsageQuotaTable.shownPercent(used: .nan, mode: .used), 0)
    }

    func testQuotaTableKeepsAnUnmeasuredBucketACountNotAPercent() {
        // ChatGPT Chat: a counted allowance with no known limit, and one
        // whose history was only partly read. `usedPercent` is a placeholder.
        let counted = QuotaBucket(
            id: "chat", title: "Messages", shortLabel: "Messages", usedPercent: 0,
            quantity: QuotaQuantity(used: 12, remaining: 30, limit: nil, isEstimated: true)
        )
        let partial = QuotaBucket(
            id: "chat-partial", title: "Messages", shortLabel: "Messages", usedPercent: 0,
            quantity: QuotaQuantity(used: 7, remaining: nil, limit: 40, coverageComplete: false)
        )
        let bare = QuotaBucket(id: "chat-bare", title: "Messages", shortLabel: "Messages", usedPercent: 0,
                               quantity: QuotaQuantity())
        let account = UsageQuotaTable.Account(tool: .chatgptChat, accountId: "a", label: nil, plan: nil,
                                              buckets: [counted, partial, bare])
        let remaining = UsageQuotaTable.rows([account], mode: .remaining, masked: false)
        XCTAssertEqual(remaining.map(\.amount), [
            .count(30, side: .remaining, partial: false, estimated: true),
            .count(7, side: .used, partial: true, estimated: false),
            .unknown,
        ])
        XCTAssertTrue(remaining.allSatisfy { $0.shownPercent == nil }, "no unmeasured row draws a percent")
        let used = UsageQuotaTable.rows([account], mode: .used, masked: false)
        XCTAssertEqual(used.first?.amount, .count(12, side: .used, partial: false, estimated: true))
    }

    func testQuotaTableShowsANotStartedWindowWithoutACountdown() {
        let now = date("2026-05-07T10:00:00Z")
        // Codex quotes a whole window from the read for a window not begun.
        let unstarted = QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 0,
                                    resetAt: now.addingTimeInterval(5 * 3600), notStarted: true)
        let running = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 10,
                                  resetAt: now.addingTimeInterval(86_400))
        let account = UsageQuotaTable.Account(tool: .codex, accountId: "c", label: nil, plan: nil, buckets: [unstarted, running])
        let rows = UsageQuotaTable.rows([account], mode: .used, masked: false)
        XCTAssertEqual(rows.map(\.notStarted), [true, false])
        XCTAssertNil(rows[0].resetAt, "a not-started window's quoted reset is no deadline")
        XCTAssertEqual(rows[1].resetAt, now.addingTimeInterval(86_400))
    }

    func testQuotaGroupsKeepPerModelWindowsApartInCardAndTable() {
        let buckets = [
            QuotaBucket(id: "sonnet_weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 3, groupTitle: "Sonnet"),
            QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 1),
            QuotaBucket(id: "opus_weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 4, groupTitle: "Opus"),
            QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 2),
            QuotaBucket(id: "sonnet_daily", title: "Daily", shortLabel: "Daily", usedPercent: 5, groupTitle: "Sonnet"),
        ]
        let split = QuotaBucketGroups.split(buckets)
        XCTAssertEqual(split.primary.map(\.id), ["five_hour", "weekly"])
        XCTAssertEqual(split.groups.map(\.title), ["Sonnet", "Opus"])
        XCTAssertEqual(split.groups.map { $0.buckets.map(\.id) }, [["sonnet_weekly", "sonnet_daily"], ["opus_weekly"]])
        // Titles that map to the same text are one group.
        XCTAssertEqual(QuotaBucketGroups.split(buckets, title: { _ in "Models" }).groups.count, 1)

        let account = UsageQuotaTable.Account(tool: .claude, accountId: "c", label: nil, plan: nil, buckets: buckets)
        let rows = UsageQuotaTable.rows([account], mode: .used, masked: false, groupTitle: { $0.uppercased() })
        XCTAssertEqual(rows.map(\.bucketID), ["five_hour", "weekly", "sonnet_weekly", "sonnet_daily", "opus_weekly"])
        XCTAssertEqual(rows.map(\.groupTitle), [nil, nil, "SONNET", "SONNET", "OPUS"])
    }

    func testMergerReportsHowFarAPausedSearchReached() async throws {
        // One row a minute, 10:59 down to 10:30, none matching.
        let rows = (0..<30).map { index in
            row(Int64(index), at: String(format: "2026-05-07T10:%02d:00Z", 59 - index), model: "skip")
        }
        let stream = pages(rows, size: 10)
        let merger = UsageRequestMerger(streams: [UsageRequestMerger.Stream { $0.model == "match" }], pageSize: 10) { _, cursor in
            stream(cursor)
        }
        let before = await merger.searchedBackTo
        XCTAssertNil(before, "nothing read yet")
        let found = try await merger.next(count: 5, scanBudget: 10)
        XCTAssertTrue(found.isEmpty)
        let paused = await merger.hasMore
        XCTAssertTrue(paused)
        let reached = await merger.searchedBackTo
        XCTAssertEqual(reached, rows[9].date, "every row newer than the tenth has been tested")
        _ = try await merger.next(count: 5)
        let finished = await merger.searchedBackTo
        XCTAssertNil(finished, "a finished search has nothing left unread")
    }

    func testRankingTotalFollowsItsMetric() {
        var cost = UsageDashboardSnapshot.Ranking(totalTokens: 0, totalCostMicros: 2_500_000, metric: .cost)
        XCTAssertEqual(cost.metricTotal, 2_500_000, "a cost ranking with no tokens still has a total")
        cost.metric = .requests
        cost.totalRequests = 7
        XCTAssertEqual(cost.metricTotal, 7)
        XCTAssertEqual(UsageDashboardSnapshot.Ranking(totalTokens: 9, metric: .tokens).metricTotal, 9)
    }

    func testQuotaSectionNamesAccountsBySubProviderNotLocalTool() {
        let weekly = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 5)
        let codex = UsageQuotaTable.Account(tool: .codex, accountId: "x", label: nil, plan: nil, buckets: [weekly])
        let claude = UsageQuotaTable.Account(tool: .claude, accountId: "c", label: nil, plan: nil, buckets: [weekly])
        XCTAssertEqual(codex.name, "ChatGPT Agentic")
        XCTAssertEqual(claude.name, "Claude")
        let rows = UsageQuotaTable.rows([codex, claude], mode: .used, masked: false)
        XCTAssertEqual(rows.map(\.providerName), ["ChatGPT Agentic", "Claude"])
        XCTAssertFalse(rows.contains { $0.providerName == ToolType.codex.displayName || $0.providerName == ToolType.claude.displayName })
        let bot = QuotaBucket(id: "grok_bot_weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 1)
        let cursor = UsageQuotaTable.Account(tool: .cursor, accountId: "u", label: nil, plan: nil, buckets: [bot])
        XCTAssertEqual(UsageQuotaTable.rows([cursor], mode: .used, masked: false).first?.providerName, "Grok Bot")
    }

    func testSharedXSubscriptionPoolIsShownOnce() {
        let reset = date("2026-05-10T00:00:00Z")
        let grokWeekly = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 12, resetAt: reset)
        let grokQuota = AccountQuota(accountId: "g", tool: .grok, buckets: [grokWeekly], plan: "SuperGrok")
        let poolOnCursor = QuotaBucket(id: "grok_bot_weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 12.4,
                                       resetAt: reset.addingTimeInterval(0.2))
        let cursorQuota = AccountQuota(accountId: "u", tool: .cursor, buckets: [poolOnCursor])
        let pool = SharedPoolSummary.make(grok: grokQuota, cursor: cursorQuota)
        XCTAssertNotNil(pool)

        let accounts = [
            UsageQuotaTable.Account(tool: .grok, accountId: "g", label: nil, plan: nil, buckets: grokQuota.buckets),
            UsageQuotaTable.Account(tool: .cursor, accountId: "u", label: nil, plan: "Pro", buckets: cursorQuota.buckets),
        ]
        let folded = UsageQuotaTable.foldingSharedPool(accounts, pool: pool, grokAccountId: "g", cursorAccountId: "u")
        XCTAssertEqual(folded.count, 1, "one pool, one card")
        XCTAssertEqual(folded.first?.name, SharedPoolSummary.subProviderName)
        XCTAssertEqual(folded.first?.plan, "Pro")
        let rows = UsageQuotaTable.rows(folded, mode: .used, masked: false)
        XCTAssertEqual(rows.count, 1, "one pool, one table row")
        XCTAssertEqual(rows.first?.shownPercent ?? -1, 12.4, accuracy: 1e-9, "Cursor's finer reading, not Grok's rounded one")

        // Two pools that do not reset together stay two.
        let otherCursor = AccountQuota(accountId: "u", tool: .cursor, buckets: [
            QuotaBucket(id: "grok_bot_weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 3, resetAt: reset.addingTimeInterval(86_400)),
        ])
        let none = SharedPoolSummary.make(grok: grokQuota, cursor: otherCursor)
        XCTAssertEqual(UsageQuotaTable.foldingSharedPool(accounts, pool: none, grokAccountId: "g", cursorAccountId: "u"), accounts)
    }

    func testTrendSplitIsCurrentOnlyForTheSameFiltersAndLedgerRevision() {
        let starts = [date("2026-05-06T00:00:00Z"), date("2026-05-07T00:00:00Z")]
        let read = UsageTrendBreakdown.Validity(starts: starts, harnesses: [.claudeCode], model: nil, project: nil, ledgerRevision: 4)
        var breakdown = UsageTrendBreakdown(dimension: .model, metric: .tokens, starts: starts, series: [])
        XCTAssertFalse(breakdown.isCurrent(for: read, dimension: .model, metric: .tokens), "an unstamped split is never current")
        breakdown.validity = read
        XCTAssertTrue(breakdown.isCurrent(for: read, dimension: .model, metric: .tokens))

        var harness = read
        harness.harnesses = [.codex]
        var model = read
        model.model = "gpt-5"
        var project = read
        project.project = "/Users/example/app"
        var newRows = read
        newRows.ledgerRevision = 5
        for moved in [harness, model, project, newRows] {
            XCTAssertEqual(moved.starts, read.starts, "same bars")
            XCTAssertFalse(breakdown.isCurrent(for: moved, dimension: .model, metric: .tokens))
        }
        XCTAssertFalse(breakdown.isCurrent(for: read, dimension: .project, metric: .tokens))
        XCTAssertFalse(breakdown.isCurrent(for: read, dimension: .model, metric: .cost))

        let snapshot = UsageDashboardSnapshot.empty(query: UsageDashboardQuery(
            range: .week, interval: DateInterval(start: starts[0], duration: 7 * 86_400), harnesses: [.claudeCode]
        ))
        let fromSnapshot = UsageTrendBreakdown.Validity(snapshot)
        XCTAssertEqual(fromSnapshot.harnesses, [.claudeCode])
        XCTAssertEqual(fromSnapshot.starts, snapshot.trend.points.map(\.start))
    }

    func testTrendSplitIsReReadOnANewRevisionAndDrawnOnlyWhileItAddsUp() {
        let starts = [date("2026-05-06T00:00:00Z"), date("2026-05-07T00:00:00Z")]
        let trend = UsageDashboardSnapshot.Trend(bucket: .day, points: [
            .init(start: starts[0], promptTokens: 60, outputTokens: 40, requests: 2, costMicros: 10),
            .init(start: starts[1], promptTokens: 30, outputTokens: 20, requests: 1, costMicros: 5),
        ])
        var snapshot = UsageDashboardSnapshot.empty(query: UsageDashboardQuery(
            range: .week, interval: DateInterval(start: starts[0], duration: 7 * 86_400)
        ))
        snapshot.trend = trend
        snapshot.ledgerRevision = 4
        let breakdown: UsageTrendBreakdown = {
            var built = UsageTrendBreakdownBuilder.build(trend: trend, dimension: .model, metric: .tokens, keyed: [
                ("a", "A", [.init(tokens: 70), .init(tokens: 50)]),
            ])
            built.validity = UsageTrendBreakdown.Validity(snapshot)
            return built
        }()
        XCTAssertTrue(breakdown.isDrawable(over: trend, current: .init(snapshot), dimension: .model, metric: .tokens))

        // Rows land outside the range: a new revision, the same bars.
        var outside = snapshot
        outside.ledgerRevision = 5
        XCTAssertTrue(UsageTrendBreakdown.needsReload(previous: snapshot, next: outside), "a new revision re-reads, as the year view does")
        XCTAssertFalse(breakdown.isCurrent(for: .init(outside), dimension: .model, metric: .tokens), "not current: a same-split request reads again")
        XCTAssertTrue(breakdown.isDrawable(over: outside.trend, current: .init(outside), dimension: .model, metric: .tokens),
                      "still adds up, so it stays on screen during the re-read")

        // Rows land inside the range: the bar grew, the old stacks fall short.
        var inside = outside
        inside.trend.points[1].outputTokens += 25
        XCTAssertFalse(breakdown.isDrawable(over: inside.trend, current: .init(inside), dimension: .model, metric: .tokens))

        // Same revision, other narrowing: never drawn even if the sums agree.
        var narrowed = snapshot
        narrowed.query.model = "other"
        XCTAssertFalse(breakdown.isDrawable(over: narrowed.trend, current: .init(narrowed), dimension: .model, metric: .tokens))
        XCTAssertFalse(UsageTrendBreakdown.needsReload(previous: snapshot, next: snapshot))
    }

    func testExportWriteLeavesNoFileWhenCancelledAfterTheDocumentIsBuilt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("usage-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("requests.csv")

        XCTAssertThrowsError(try UsageRequestCSV.write("a,b\n", to: url, isCancelled: { true })) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "a cancelled export writes nothing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [], "and leaves no temporary file")

        try UsageRequestCSV.write("a,b\n", to: url, isCancelled: { false })
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "a,b\n")
        // An existing file is replaced only by a completed, wanted export.
        XCTAssertThrowsError(try UsageRequestCSV.write("new\n", to: url, isCancelled: { true }))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "a,b\n")
        try UsageRequestCSV.write("new\n", to: url, isCancelled: { false })
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["requests.csv"])

        let flag = UsageExportCancellation()
        XCTAssertFalse(flag.isCancelled)
        flag.cancel()
        XCTAssertTrue(flag.isCancelled)
    }

    func testCancellingAnExportStopsTheReaderBeforeTheEnd() async throws {
        let rows = (0..<200).map { index in
            row(Int64(index), at: String(format: "2026-05-07T%02d:%02d:00Z", 10 + index / 60, index % 60), model: "skip")
        }
        let stream = pages(rows, size: 10)
        let counter = PageCounter()
        let merger = UsageRequestMerger(streams: [UsageRequestMerger.Stream { $0.model == "match" }], pageSize: 10) { _, cursor in
            let read = await counter.bump()
            if read == 3 { withUnsafeCurrentTask { $0?.cancel() } }
            return stream(cursor)
        }
        do {
            _ = try await merger.next(count: 1_000)
            XCTFail("a cancelled read throws")
        } catch is CancellationError {
        }
        let pagesRead = await counter.count
        XCTAssertLessThan(pagesRead, 20, "the export stopped instead of reading every page")
    }

    func testUsagePageSettingsDecodeLossilyAndRoundTrip() throws {
        let decoded = try JSONDecoder().decode(
            UsagePageSettings.self,
            from: Data(#"{"quotaDisplayMode":"sideways","quotaLayout":"table","masksAccountNames":true}"#.utf8)
        )
        XCTAssertNil(decoded.quotaDisplayMode, "an unknown mode falls back to following the app")
        XCTAssertEqual(decoded.quotaLayout, .table)
        XCTAssertTrue(decoded.masksAccountNames)
        XCTAssertEqual(decoded.displayMode(appDefault: .used), .used)

        var settings = AppSettings.default
        XCTAssertEqual(settings.usagePage, .default)
        settings.usagePage = UsagePageSettings(quotaDisplayMode: .remaining, quotaLayout: .table, masksAccountNames: true)
        let data = try JSONEncoder().encode(settings)
        let back = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(back.usagePage, settings.usagePage)
    }
}

final class UsageRequestLogCustomKeyTests: XCTestCase {
    func testCustomRangeEndMovesTheKeyButTheClockDoesNot() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let start = ISO8601DateFormatter().date(from: "2026-05-01T00:00:00Z")!
        func key(end: String, range: UsageDashboardRange = .custom) -> UsageRequestLogKey {
            let interval = DateInterval(start: start, end: ISO8601DateFormatter().date(from: end)!)
            return UsageRequestLogKey(.empty(query: UsageDashboardQuery(range: range, interval: interval)), calendar: calendar)
        }
        XCTAssertNotEqual(key(end: "2026-05-03T00:00:00Z"), key(end: "2026-05-04T00:00:00Z"))
        XCTAssertEqual(key(end: "2026-05-07T09:00:00Z"), key(end: "2026-05-07T10:30:00Z"), "a range through today moves only at midnight")
        XCTAssertEqual(key(end: "2026-05-07T09:00:00Z", range: .week), key(end: "2026-05-08T10:30:00Z", range: .week), "presets ignore the end")
    }
}

private actor PageCounter {
    private(set) var count = 0
    func bump() -> Int {
        count += 1
        return count
    }
}
