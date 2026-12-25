import XCTest
@testable import VibeBarCore

/// The aggregation behind the Reset History Compare module: which lanes get in,
/// what "wasted" means, how the rows are ordered, and what the header sentence
/// is allowed to say.
final class ResetHistoryComparisonTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let week = 7.0 * 86_400

    // MARK: - Fixtures

    private func sample(
        bucketId: String,
        endingDaysAgo: Double,
        used: Double,
        windowSeconds: Int = 7 * 86_400,
        completed: Bool = true,
        resetKind: SubscriptionWindowSample.ResetKind? = .onSchedule
    ) -> SubscriptionWindowSample {
        let end = now.addingTimeInterval(-endingDaysAgo * 86_400)
        return SubscriptionWindowSample(
            accountId: "acct",
            tool: .claude,
            bucketId: bucketId,
            windowEnd: end,
            windowStart: end.addingTimeInterval(-Double(windowSeconds)),
            rawWindowSeconds: windowSeconds,
            peakUsedPercent: used,
            lastUsedPercent: used,
            firstSeenAt: end.addingTimeInterval(-Double(windowSeconds)),
            lastSeenAt: end,
            completedAt: completed ? end : nil,
            completionReason: completed ? .refillDetected : nil,
            resetKind: completed ? resetKind : nil
        )
    }

    private func lane(
        id: String = "weekly",
        tool: ToolType = .claude,
        company: String = "Anthropic",
        subProvider: String = "Claude",
        group: String? = nil,
        bucketTitle: String = "Weekly",
        windowSeconds: Int? = 7 * 86_400,
        currentUsed: Double? = nil,
        currentResetAt: Date? = nil,
        samples: [SubscriptionWindowSample]
    ) -> ResetHistoryLaneInput {
        ResetHistoryLaneInput(
            accountId: "acct",
            tool: tool,
            bucketId: id,
            company: company,
            subProvider: subProvider,
            groupTitle: group,
            bucketTitle: bucketTitle,
            liveWindowSeconds: windowSeconds,
            currentUsedPercent: currentUsed,
            currentResetAt: currentResetAt,
            samples: samples
        )
    }

    // MARK: - Window filter

    func testFiveHourLanesAreExcludedAndWeeklyLanesAreKept() {
        // The cut is on the window length, never on the bucket's name: bucket
        // ids differ per provider and change without notice.
        let fiveHour = lane(
            id: "five_hour",
            bucketTitle: "5 Hours",
            windowSeconds: 5 * 3_600,
            samples: [sample(bucketId: "five_hour", endingDaysAgo: 1, used: 20, windowSeconds: 5 * 3_600)]
        )
        let weekly = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 3, used: 40)])
        let result = ResetHistoryComparison.build(inputs: [fiveHour, weekly], now: now)
        XCTAssertEqual(result.lanes.map(\.id), ["acct.weekly"])
    }

    func testAMonthlyLaneQualifies() {
        // "Weekly and up" — Cursor's 744-hour pools are the up.
        let monthly = lane(
            id: "other_models",
            bucketTitle: "Other Models",
            windowSeconds: 744 * 3_600,
            samples: [sample(bucketId: "other_models", endingDaysAgo: 10, used: 12, windowSeconds: 744 * 3_600)]
        )
        let result = ResetHistoryComparison.build(inputs: [monthly], window: .all, now: now)
        XCTAssertEqual(result.lanes.count, 1)
        XCTAssertEqual(result.lanes[0].windowSeconds, 744 * 3_600)
    }

    func testLaneWindowFallsBackToTheSamplesWhenTheLiveBucketHasNone() {
        // A bucket the live quota no longer carries still has history, and the
        // samples know how long its window was.
        let input = lane(
            windowSeconds: nil,
            samples: [
                sample(bucketId: "weekly", endingDaysAgo: 3, used: 40),
                sample(bucketId: "weekly", endingDaysAgo: 10, used: 50)
            ]
        )
        XCTAssertEqual(ResetHistoryComparison.laneWindowSeconds(input), 7 * 86_400)
        XCTAssertEqual(ResetHistoryComparison.build(inputs: [input], now: now).lanes.count, 1)
    }

    func testALaneWithNoWindowEvidenceAtAllIsDropped() {
        var input = lane(windowSeconds: nil, samples: [])
        input.samples = []
        XCTAssertNil(ResetHistoryComparison.laneWindowSeconds(input))
        XCTAssertTrue(ResetHistoryComparison.build(inputs: [input], now: now).isEmpty)
    }

    // MARK: - Picker

    func testThePickerCountsCyclesAndKeepsTheNewestOnes() {
        // Counted in cycles, not weeks: "last 4" must mean the same four
        // columns for every row, however far apart its refills fall. A cycle
        // a year old is in scope if it is one of the newest four.
        var samples: [SubscriptionWindowSample] = []
        for index in 0..<6 {
            samples.append(
                sample(bucketId: "weekly", endingDaysAgo: Double(7 * (index + 1)), used: Double(index * 10))
            )
        }
        let input = lane(samples: samples)

        let four = ResetHistoryComparison.build(inputs: [input], window: .four, now: now)
        XCTAssertEqual(four.lanes[0].cycles.count, 4)
        XCTAssertEqual(four.totals.cycleCount, 4)
        // The four newest: the oldest two (used 50 and 40) are dropped.
        XCTAssertEqual(four.lanes[0].cycles.map(\.usedPercent), [30, 20, 10, 0])

        let all = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        XCTAssertEqual(all.lanes[0].cycles.count, 6)
    }

    func testAnAgeingCycleIsNotDroppedJustForBeingOld() {
        // The time-axis version dropped anything outside a fixed number of
        // weeks, which silently emptied a slow-refilling lane.
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 3, used: 90),
            sample(bucketId: "weekly", endingDaysAgo: 400, used: 10)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .eight, now: now)
        XCTAssertEqual(result.lanes[0].cycles.count, 2)
    }

    func testTheColumnCeilingCapsTheGridAndNotTheArithmetic() {
        // "All" has to keep meaning all. The grid is capped so the bars stay
        // legible, but the headline, the per-lane counts and the verdict are
        // computed over every retained cycle — a total that quietly meant "the
        // newest 52" under a picker that says All would simply be wrong.
        let ceiling = ResetHistoryComparison.ColumnPlan.maximumColumns
        let extra = 20
        var samples: [SubscriptionWindowSample] = []
        // The oldest `extra` cycles are the wasteful ones, so they can only
        // reach the statistics by being counted past the drawing cap.
        for index in 0..<(ceiling + extra) {
            let isOldest = index >= ceiling
            samples.append(
                sample(
                    bucketId: "weekly",
                    endingDaysAgo: Double(7 * (index + 1)),
                    used: isOldest ? 0 : 100
                )
            )
        }
        let result = ResetHistoryComparison.build(inputs: [lane(samples: samples)], window: .all, now: now)

        // Drawing: capped.
        XCTAssertEqual(result.columns.completedColumnCount, ceiling)
        XCTAssertEqual(result.lanes[0].cycles.count, ceiling)

        // Arithmetic: everything.
        XCTAssertEqual(result.lanes[0].windowCycleCount, ceiling + extra)
        XCTAssertTrue(result.lanes[0].isTruncated)
        XCTAssertEqual(result.totals.cycleCount, ceiling + extra)
        XCTAssertEqual(result.lanes[0].wastefulCycleCount, extra)
        XCTAssertEqual(
            result.totals.usedPercent,
            100 * Double(ceiling) / Double(ceiling + extra),
            accuracy: 0.001
        )
    }

    func testATruncatedGridSaysSoOnScreenAndToAScreenReader() {
        let ceiling = ResetHistoryComparison.ColumnPlan.maximumColumns
        var samples: [SubscriptionWindowSample] = []
        for index in 0..<(ceiling + 8) {
            samples.append(sample(bucketId: "weekly", endingDaysAgo: Double(7 * (index + 1)), used: 50))
        }
        let result = ResetHistoryComparison.build(inputs: [lane(samples: samples)], window: .all, now: now)
        XCTAssertEqual(
            result.truncationNote,
            "showing the newest \(ceiling) of \(ceiling + 8) cycles"
        )
        XCTAssertTrue(result.accessibilitySummary.contains("showing the newest \(ceiling)"))
        XCTAssertTrue(result.accessibilitySummary.contains("the figures cover every one"))
    }

    func testAGridThatFitsSaysNothingAboutTruncation() {
        let result = ResetHistoryComparison.build(
            inputs: [lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)])],
            window: .all,
            now: now
        )
        XCTAssertNil(result.truncationNote)
        XCTAssertFalse(result.lanes[0].isTruncated)
        XCTAssertEqual(result.lanes[0].windowCycleCount, 1)
    }

    func testABoundedWindowIsNeverTruncatedByTheCeiling() {
        // The ceiling only ever bites on `all`; "last 8" is already inside it,
        // so its statistics and its grid are the same eight cycles.
        var samples: [SubscriptionWindowSample] = []
        for index in 0..<30 {
            samples.append(sample(bucketId: "weekly", endingDaysAgo: Double(7 * (index + 1)), used: 50))
        }
        let result = ResetHistoryComparison.build(inputs: [lane(samples: samples)], window: .eight, now: now)
        XCTAssertEqual(result.lanes[0].cycles.count, 8)
        XCTAssertEqual(result.lanes[0].windowCycleCount, 8)
        XCTAssertEqual(result.totals.cycleCount, 8)
        XCTAssertNil(result.truncationNote)
    }

    // MARK: - Time axis

    func testTheTimeAxisPlacesEachCycleWhereItActuallyHappened() {
        // The point of the second axis: bars sit on the calendar, so a lane
        // that refilled in March is drawn in March rather than in "column 3".
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 21, used: 10),
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], axis: .time, window: .all, now: now)
        let span = try? XCTUnwrap(result.span)
        XCTAssertNotNil(span)
        // No columns on this axis.
        XCTAssertEqual(result.columns.totalColumnCount, 0)

        let cycles = result.lanes[0].cycles
        XCTAssertEqual(cycles.count, 2)
        // Each bar's own dates decide where it goes, and they are the sample's
        // real window, not an ordinal.
        XCTAssertEqual(cycles[0].end, now.addingTimeInterval(-21 * 86_400))
        XCTAssertEqual(cycles[1].end, now.addingTimeInterval(-7 * 86_400))
        // …and they map to increasing positions across the span.
        if let span {
            XCTAssertLessThan(span.fraction(of: cycles[0].end), span.fraction(of: cycles[1].end))
            XCTAssertGreaterThanOrEqual(span.end, now)
        }
    }

    func testTheTimeAxisWindowIsCountedInWeeks() {
        // Same four steps as the cycle axis, different unit: here "4" is four
        // weeks of calendar, so an older cycle falls outside it however few
        // cycles the lane has.
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 3, used: 90),
            sample(bucketId: "weekly", endingDaysAgo: 40, used: 10)
        ])
        let fourWeeks = ResetHistoryComparison.build(inputs: [input], axis: .time, window: .four, now: now)
        XCTAssertEqual(fourWeeks.lanes[0].cycles.count, 1)
        XCTAssertEqual(fourWeeks.totals.cycleCount, 1)
        XCTAssertEqual(fourWeeks.span?.start, now.addingTimeInterval(-4 * 7 * 86_400))

        let all = ResetHistoryComparison.build(inputs: [input], axis: .time, window: .all, now: now)
        XCTAssertEqual(all.lanes[0].cycles.count, 2)
        // `all` reaches back to the oldest recorded cycle's start.
        XCTAssertLessThanOrEqual(
            try XCTUnwrap(all.span?.start),
            now.addingTimeInterval(-40 * 86_400)
        )
    }

    func testTheSpanReachesTheScheduledResetSoTheDashedBarIsNotClipped() {
        let resetAt = now.addingTimeInterval(5 * 86_400)
        let input = lane(
            currentUsed: 30,
            currentResetAt: resetAt,
            samples: [sample(bucketId: "weekly", endingDaysAgo: 2, used: 40)]
        )
        let result = ResetHistoryComparison.build(inputs: [input], axis: .time, window: .eight, now: now)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(result.span?.end), resetAt)
    }

    func testTheTimeAxisNeverReportsTruncation() {
        // It thins by pixel at draw time, which drops no cycle from the
        // arithmetic, so there is nothing to caveat.
        var samples: [SubscriptionWindowSample] = []
        for index in 0..<(ResetHistoryComparison.ColumnPlan.maximumColumns + 20) {
            samples.append(sample(bucketId: "weekly", endingDaysAgo: Double(7 * (index + 1)), used: 50))
        }
        let result = ResetHistoryComparison.build(
            inputs: [lane(samples: samples)], axis: .time, window: .all, now: now
        )
        XCTAssertNil(result.truncationNote)
        XCTAssertFalse(result.lanes[0].isTruncated)
        XCTAssertEqual(result.lanes[0].cycles.count, ResetHistoryComparison.ColumnPlan.maximumColumns + 20)
    }

    func testBothAxesAgreeOnTheStatisticsForTheSameCycles() {
        // The axis decides where a bar goes, never what the numbers say. With
        // a window both axes resolve to the same set, every figure matches.
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 20),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 60)
        ])
        let cycles = ResetHistoryComparison.build(inputs: [input], axis: .cycle, window: .all, now: now)
        let time = ResetHistoryComparison.build(inputs: [input], axis: .time, window: .all, now: now)

        XCTAssertEqual(cycles.totals.cycleCount, time.totals.cycleCount)
        XCTAssertEqual(cycles.totals.usedPercent, time.totals.usedPercent, accuracy: 0.001)
        XCTAssertEqual(cycles.verdict, time.verdict)
        XCTAssertEqual(cycles.lanes[0].averageWastedPercent, time.lanes[0].averageWastedPercent)
        XCTAssertEqual(cycles.lanes[0].wastefulCycleCount, time.lanes[0].wastefulCycleCount)
        XCTAssertEqual(cycles.lanes.map(\.id), time.lanes.map(\.id))
    }

    func testTheAxisIsCarriedOnTheComparison() {
        let input = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)])
        XCTAssertEqual(ResetHistoryComparison.build(inputs: [input], now: now).axis, .cycle)
        XCTAssertEqual(
            ResetHistoryComparison.build(inputs: [input], axis: .time, now: now).axis,
            .time
        )
    }

    // MARK: - Time-axis draw budget

    func testDownsamplingKeepsTheEndpointsAndTheWorstBars() {
        // The time axis has no column ceiling, so something has to go when a
        // lane has more cycles than the row has pixels — and a chart about
        // wasted quota must not be the thing that drops the wasteful cycles.
        var cycles: [ResetHistoryComparison.Cycle] = []
        for index in 0..<10 {
            cycles.append(cycle(index: index, used: index == 5 ? 1 : 90))
        }
        let kept = ResetHistoryComparison.downsampled(cycles, limit: 3)
        XCTAssertEqual(kept.map(\.id), ["c0", "c5", "c9"])
    }

    func testDownsamplingLeavesALaneThatAlreadyFitsAlone() {
        var cycles: [ResetHistoryComparison.Cycle] = []
        for index in 0..<3 {
            cycles.append(cycle(index: index, used: 50))
        }
        XCTAssertEqual(ResetHistoryComparison.downsampled(cycles, limit: 10).count, 3)
        XCTAssertTrue(ResetHistoryComparison.downsampled(cycles, limit: 0).isEmpty)
    }

    private func cycle(index: Int, used: Double) -> ResetHistoryComparison.Cycle {
        let start: Date = now.addingTimeInterval(Double(index) * week)
        let end: Date = start.addingTimeInterval(week)
        return ResetHistoryComparison.Cycle(
            id: "c\(index)",
            start: start,
            end: end,
            usedPercent: used,
            isCompleted: true
        )
    }

    // MARK: - Default window

    func testTheDefaultWindowIsTheWidestThatStillDrawsBars() {
        // A card half the popover wide and one filling the Workbench are the
        // same module with very different room; one hard-coded default left
        // one of them sparse or crammed.
        let minimum = ResetHistoryComparison.minimumComfortableColumnWidth
        // Twelve cycles plus the live column need thirteen columns.
        XCTAssertEqual(
            ResetHistoryComparison.defaultWindow(chartWidth: 13 * minimum),
            .twelve
        )
        // A hair under, and twelve would be hairlines — so eight it is.
        XCTAssertEqual(
            ResetHistoryComparison.defaultWindow(chartWidth: 13 * minimum - 1),
            .eight
        )
        XCTAssertEqual(
            ResetHistoryComparison.defaultWindow(chartWidth: 9 * minimum),
            .eight
        )
        XCTAssertEqual(
            ResetHistoryComparison.defaultWindow(chartWidth: 9 * minimum - 1),
            .four
        )
    }

    func testTheNarrowestStepIsTheFloorRatherThanUnreadableBars() {
        // Fewer bars beats bars nobody can read, so the count stops coming
        // down at the narrowest step instead of inventing a narrower one.
        XCTAssertEqual(ResetHistoryComparison.defaultWindow(chartWidth: 10), .four)
        XCTAssertEqual(ResetHistoryComparison.defaultWindow(chartWidth: 0), .four)
    }

    func testAllIsNeverChosenForYou() {
        // On a lane with years of history it is exactly the choice that has to
        // be made on purpose.
        for width in stride(from: 0.0, through: 4_000.0, by: 37.0) {
            XCTAssertNotEqual(ResetHistoryComparison.defaultWindow(chartWidth: width), .all)
        }
    }

    func testTheOverviewCardWidthPicksTwelveAndANarrowerHostPicksEight() {
        // The widths this card actually gets: an Overview column at regular
        // density leaves ~217pt of plot once the label column is taken off.
        XCTAssertEqual(ResetHistoryComparison.defaultWindow(chartWidth: 217), .twelve)
        XCTAssertEqual(ResetHistoryComparison.defaultWindow(chartWidth: 160), .eight)
    }

    // MARK: - Picker labels

    func testThePickerLabelsCarryTheUnitOfTheirAxis() {
        XCTAssertEqual(ResetHistoryComparison.Window.eight.shortTitle(for: .cycle), "8")
        XCTAssertEqual(ResetHistoryComparison.Window.eight.shortTitle(for: .time), "8w")
        XCTAssertEqual(ResetHistoryComparison.Window.all.shortTitle(for: .cycle), "All")
        XCTAssertEqual(ResetHistoryComparison.Window.all.shortTitle(for: .time), "All")
        XCTAssertEqual(
            ResetHistoryComparison.Window.eight.spokenTitle(for: .cycle),
            "last 8 cycles"
        )
        XCTAssertEqual(
            ResetHistoryComparison.Window.eight.spokenTitle(for: .time),
            "last 8 weeks"
        )
    }

    // MARK: - Ordinal alignment

    func testRowsWithFewerCyclesRightAlignToTheNewestColumn() {
        // The alignment the whole redesign is for: whatever a row's newest
        // cycle is, it sits in the last completed column, so reading down a
        // column compares like with like.
        let long = lane(id: "weekly", samples: [
            sample(bucketId: "weekly", endingDaysAgo: 28, used: 10),
            sample(bucketId: "weekly", endingDaysAgo: 21, used: 20),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 30),
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)
        ])
        let short = lane(id: "weekly_fable", group: "Fable", samples: [
            sample(bucketId: "weekly_fable", endingDaysAgo: 7, used: 90)
        ])
        let result = ResetHistoryComparison.build(inputs: [long, short], window: .all, now: now)
        let columns = result.columns
        XCTAssertEqual(columns.completedColumnCount, 4)

        // The four-cycle lane fills columns 0…3.
        XCTAssertEqual(columns.column(ofCycleAt: 0, inLaneWithCycleCount: 4), 0)
        XCTAssertEqual(columns.column(ofCycleAt: 3, inLaneWithCycleCount: 4), 3)
        // The one-cycle lane starts at column 3 — beside the other's newest,
        // not beside its oldest.
        XCTAssertEqual(columns.column(ofCycleAt: 0, inLaneWithCycleCount: 1), 3)
    }

    func testTheCurrentCycleGetsATrailingColumnOfItsOwn() {
        let live = lane(
            currentUsed: 25,
            currentResetAt: now.addingTimeInterval(3 * 86_400),
            samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)]
        )
        let result = ResetHistoryComparison.build(inputs: [live], window: .all, now: now)
        XCTAssertTrue(result.columns.hasCurrentColumn)
        XCTAssertEqual(result.columns.completedColumnCount, 1)
        XCTAssertEqual(result.columns.currentColumn, 1)
        XCTAssertEqual(result.columns.totalColumnCount, 2)
        XCTAssertEqual(result.columns.axisLabel(forColumn: 1), "now")
        XCTAssertEqual(result.columns.axisLabel(forColumn: 0), "−1")
    }

    func testAGridOfOnlyRetiredLanesHasNoCurrentColumn() {
        let retired = ResetHistoryLaneInput(
            accountId: "acct",
            tool: .claude,
            bucketId: "weekly",
            company: "Anthropic",
            subProvider: "Claude",
            bucketTitle: "Weekly",
            liveWindowSeconds: nil,
            isRetired: true,
            samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)]
        )
        let result = ResetHistoryComparison.build(inputs: [retired], window: .all, now: now)
        XCTAssertFalse(result.columns.hasCurrentColumn)
        XCTAssertNil(result.columns.currentColumn)
        XCTAssertEqual(result.columns.totalColumnCount, 1)
    }

    func testTheAxisCountsBackwardsFromTheNewestCycle() {
        let plan = ResetHistoryComparison.ColumnPlan(completedColumnCount: 3, hasCurrentColumn: true)
        XCTAssertEqual(plan.axisLabel(forColumn: 0), "−3")
        XCTAssertEqual(plan.axisLabel(forColumn: 2), "−1")
        XCTAssertEqual(plan.axisLabel(forColumn: 3), "now")
        XCTAssertNil(plan.axisLabel(forColumn: 4))
    }

    func testCyclesComeBackOldestFirst() {
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 10),
            sample(bucketId: "weekly", endingDaysAgo: 21, used: 20),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 30)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], now: now)
        XCTAssertEqual(result.lanes[0].cycles.map(\.usedPercent), [20, 30, 10])
    }

    // MARK: - Waste maths

    func testAverageWasteCoversTheLastFourCyclesOnly() {
        // Five cycles: the oldest 0%-used one must not drag the average.
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 35, used: 0),
            sample(bucketId: "weekly", endingDaysAgo: 28, used: 100),
            sample(bucketId: "weekly", endingDaysAgo: 21, used: 100),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 100),
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 100)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        XCTAssertEqual(result.lanes[0].averagedCycleCount, 4)
        XCTAssertEqual(try XCTUnwrap(result.lanes[0].averageWastedPercent), 0, accuracy: 0.001)
    }

    func testWasteIsTheUnusedRemainderAtReset() {
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 30),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 10)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        // (100-30 + 100-10) / 2 = 80
        XCTAssertEqual(try XCTUnwrap(result.lanes[0].averageWastedPercent), 80, accuracy: 0.001)
        XCTAssertEqual(result.lanes[0].wasteSummary, "avg wasted 80% · last 2 cycles")
    }

    func testTheDrawnValueIsWhatWasLeftAtReset() {
        // The bar height is the waste, not the spend: the module answers "am I
        // wasting quota", so a cycle spent to the last percent must draw as an
        // empty slot and one that expired untouched as a full bar.
        let input = lane(
            currentUsed: 10,
            currentResetAt: now.addingTimeInterval(2 * 86_400),
            samples: [
                sample(bucketId: "weekly", endingDaysAgo: 14, used: 100),
                sample(bucketId: "weekly", endingDaysAgo: 7, used: 0)
            ]
        )
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        XCTAssertEqual(result.lanes[0].cycles.map(\.wastedPercent), [0, 100])
        // And for the cycle still running, the same arithmetic is "left now".
        XCTAssertEqual(result.lanes[0].currentCycle?.wastedPercent, 90)
    }

    func testALaneWithNoCompletedCyclesHasNoAverageAndSaysSo() {
        let input = lane(currentUsed: 42, currentResetAt: now.addingTimeInterval(3 * 86_400), samples: [])
        let result = ResetHistoryComparison.build(inputs: [input], now: now)
        XCTAssertNil(result.lanes[0].averageWastedPercent)
        XCTAssertEqual(result.lanes[0].wasteSummary, "No completed cycles yet")
        XCTAssertEqual(
            result.lanes[0].emptyStateText,
            "No completed cycles yet — a cycle is recorded when the quota refills"
        )
    }

    func testTotalsAreTheShareOfRefilledCapacityThatWasSpent() {
        let a = lane(id: "weekly", samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 100),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 60)
        ])
        let b = lane(id: "weekly_fable", group: "Fable", samples: [
            sample(bucketId: "weekly_fable", endingDaysAgo: 7, used: 20),
            sample(bucketId: "weekly_fable", endingDaysAgo: 14, used: 20)
        ])
        let result = ResetHistoryComparison.build(inputs: [a, b], window: .all, now: now)
        XCTAssertEqual(result.totals.cycleCount, 4)
        XCTAssertEqual(result.totals.usedPercent, 50, accuracy: 0.001)
        XCTAssertEqual(result.totals.wastedPercent, 50, accuracy: 0.001)
        XCTAssertEqual(result.totals.headline, "50% used · 50% wasted · 4 cycles")
    }

    // MARK: - Current cycle

    func testTheOpenSampleBecomesTheCurrentCycle() {
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 80),
            sample(bucketId: "weekly", endingDaysAgo: -2, used: 25, completed: false)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], now: now)
        let current = try? XCTUnwrap(result.lanes[0].currentCycle)
        XCTAssertEqual(current?.usedPercent, 25)
        XCTAssertEqual(current?.isCompleted, false)
        XCTAssertEqual(result.lanes[0].cycles.count, 1)
    }

    func testTheLiveQuotaSuppliesTheCurrentCycleWhenTheHistoryHasNoOpenSample() {
        let resetAt = now.addingTimeInterval(4 * 86_400)
        let input = lane(
            currentUsed: 66,
            currentResetAt: resetAt,
            samples: [sample(bucketId: "weekly", endingDaysAgo: 3, used: 80)]
        )
        let result = ResetHistoryComparison.build(inputs: [input], now: now)
        let current = try? XCTUnwrap(result.lanes[0].currentCycle)
        XCTAssertEqual(current?.usedPercent, 66)
        XCTAssertEqual(current?.end, resetAt)
        XCTAssertEqual(current?.start, resetAt.addingTimeInterval(-week))
    }

    // MARK: - Reset kind

    func testUnconfirmedEarlyResetHasNoEarlyDescriptionOrMarker() {
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 40, resetKind: .earlyClockRestarted)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        let cycle = result.lanes[0].cycles[0]
        XCTAssertFalse(cycle.refilledEarly)
        XCTAssertFalse(cycle.hasEarlyResetMarker)
        XCTAssertEqual(cycle.resetDescription, "")
    }

    func testEarlyRefillsSurviveOntoTheCycle() {
        var early = sample(bucketId: "weekly", endingDaysAgo: 7, used: 40, resetKind: .earlyClockRestarted)
        early.resetConfirmedAt = early.completedAt?.addingTimeInterval(60)
        let input = lane(samples: [
            early, sample(bucketId: "weekly", endingDaysAgo: 14, used: 40, resetKind: .onSchedule)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        XCTAssertEqual(result.lanes[0].cycles.map(\.refilledEarly), [false, true])
        XCTAssertEqual(result.lanes[0].cycles[1].resetDescription, "refilled early, next window restarted")
        XCTAssertEqual(result.lanes[0].cycles[0].resetDescription, "")
    }

    // MARK: - History-only lanes

    func testALaneWithNoLiveBucketStillComparesItsRecordedCycles() {
        // A bucket the provider renamed or withdrew keeps its samples in the
        // history, and its waste record is exactly the one the user would
        // otherwise never see again. No live window, no live percent, no
        // reset time — only what was recorded.
        let retired = ResetHistoryLaneInput(
            accountId: "acct",
            tool: .claude,
            bucketId: "weekly_opus",
            company: "Anthropic",
            subProvider: "Claude",
            groupTitle: nil,
            bucketTitle: "Opus · Weekly",
            liveWindowSeconds: nil,
            currentUsedPercent: nil,
            currentResetAt: nil,
            isRetired: true,
            samples: [
                sample(bucketId: "weekly_opus", endingDaysAgo: 7, used: 20),
                sample(bucketId: "weekly_opus", endingDaysAgo: 14, used: 30)
            ]
        )
        let live = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 95)])
        let result = ResetHistoryComparison.build(inputs: [retired, live], window: .all, now: now)

        XCTAssertEqual(result.lanes.map(\.id), ["acct.weekly_opus", "acct.weekly"])
        let lane = result.lanes[0]
        XCTAssertEqual(lane.cycles.count, 2)
        XCTAssertEqual(lane.windowSeconds, 7 * 86_400)
        XCTAssertEqual(lane.label, "Anthropic · Claude · Opus · Weekly")
        // Nothing is running, so there is no dashed bar to draw.
        XCTAssertNil(lane.currentCycle)
        XCTAssertEqual(try XCTUnwrap(lane.averageWastedPercent), 75, accuracy: 0.001)
    }

    func testARetiredLaneNeverShowsACurrentCycleFromItsStaleOpenSample() {
        // A cycle closes only when another observation arrives, so a bucket
        // the provider withdrew — or one whose account was signed out of —
        // keeps its last open sample forever. Reading that as the present
        // tense would draw a dashed "Current" bar for a quota that stopped
        // existing months ago.
        let retired = ResetHistoryLaneInput(
            accountId: "acct",
            tool: .claude,
            bucketId: "weekly_opus",
            company: "Anthropic",
            subProvider: "Claude",
            bucketTitle: "Opus · Weekly",
            liveWindowSeconds: nil,
            isRetired: true,
            samples: [
                sample(bucketId: "weekly_opus", endingDaysAgo: 14, used: 30),
                // Never closed: nothing observed this bucket again.
                sample(bucketId: "weekly_opus", endingDaysAgo: 7, used: 45, completed: false)
            ]
        )
        let result = ResetHistoryComparison.build(inputs: [retired], window: .all, now: now)
        XCTAssertEqual(result.lanes.count, 1)
        XCTAssertNil(result.lanes[0].currentCycle)
        // The open sample is not a completed cycle either, so it contributes
        // nothing to the waste arithmetic.
        XCTAssertEqual(result.lanes[0].cycles.count, 1)
        XCTAssertEqual(result.totals.cycleCount, 1)
    }

    func testARetiredLaneIgnoresLiveQuotaFieldsEvenIfTheyAreSupplied() {
        // Belt and braces: the flag, not the nil-ness of the live fields, is
        // what decides whether a lane has a present tense.
        let retired = ResetHistoryLaneInput(
            accountId: "acct",
            tool: .claude,
            bucketId: "weekly",
            company: "Anthropic",
            subProvider: "Claude",
            bucketTitle: "Weekly",
            liveWindowSeconds: 7 * 86_400,
            currentUsedPercent: 40,
            currentResetAt: now.addingTimeInterval(2 * 86_400),
            isRetired: true,
            samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 30)]
        )
        XCTAssertNil(
            ResetHistoryComparison.build(inputs: [retired], window: .all, now: now).lanes[0].currentCycle
        )
    }

    func testALiveLaneStillTakesItsCurrentCycleFromAnOpenSample() {
        // The guard must not cost a live lane its dashed bar.
        let live = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 80),
            sample(bucketId: "weekly", endingDaysAgo: -2, used: 25, completed: false)
        ])
        let result = ResetHistoryComparison.build(inputs: [live], window: .all, now: now)
        XCTAssertEqual(result.lanes[0].currentCycle?.usedPercent, 25)
    }

    func testASignedOutAccountsLanesCompareAlongsideTheLiveOnes() {
        // The discovery path that produces these lives in the app target, so
        // what is pinned here is the contract it relies on: a lane whose
        // account no longer exists is an ordinary retired lane, sorts by its
        // own waste, and carries the label that says whose it was.
        let signedOut = ResetHistoryLaneInput(
            accountId: "former",
            tool: .claude,
            bucketId: "weekly",
            company: "Anthropic",
            subProvider: "Claude",
            bucketTitle: "Weekly",
            accountLabel: "Signed-out account",
            liveWindowSeconds: nil,
            isRetired: true,
            samples: [
                sample(bucketId: "weekly", endingDaysAgo: 14, used: 5),
                sample(bucketId: "weekly", endingDaysAgo: 21, used: 5)
            ]
        )
        let live = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 92)])
        let result = ResetHistoryComparison.build(inputs: [live, signedOut], window: .all, now: now)

        // Hierarchy order, not waste order: both are Anthropic / Claude, so
        // they keep the order they were discovered in.
        XCTAssertEqual(result.lanes.map(\.id), ["acct.weekly", "former.weekly"])
        XCTAssertEqual(result.lanes[1].label, "Anthropic · Claude · Weekly · Signed-out account")
        XCTAssertEqual(result.lanes[1].cycles.count, 2)
        XCTAssertNil(result.lanes[1].currentCycle)
        // Both accounts' cycles count toward the header arithmetic; hiding the
        // signed-out one is what made the totals disagree with the Workbench
        // reset calendar, which reads the same history directly.
        XCTAssertEqual(result.totals.cycleCount, 3)
    }

    func testAHistoryOnlyFiveHourLaneIsStillExcluded() {
        // Losing the live bucket must not smuggle a sub-daily lane in through
        // the sample fallback.
        let retired = ResetHistoryLaneInput(
            accountId: "acct",
            tool: .claude,
            bucketId: "five_hour_legacy",
            company: "Anthropic",
            subProvider: "Claude",
            bucketTitle: "5 Hours",
            liveWindowSeconds: nil,
            isRetired: true,
            samples: [
                sample(bucketId: "five_hour_legacy", endingDaysAgo: 1, used: 20, windowSeconds: 5 * 3_600)
            ]
        )
        XCTAssertTrue(ResetHistoryComparison.build(inputs: [retired], window: .all, now: now).isEmpty)
    }

    // MARK: - Ordering

    func testRowsAreOrderedByCompanyThenSubProviderThenDiscoveryOrder() {
        // Hierarchy, not a sorted list. Discovery order is the app's canonical
        // provider order and, inside a provider, the order the popover lists
        // the buckets in — alphabetical would reshuffle the table whenever a
        // vendor renamed itself, and a waste sort mixed the companies up.
        let codexWeekly = lane(
            id: "codex_weekly", tool: .codex, company: "OpenAI", subProvider: "ChatGPT Agentic",
            samples: [sample(bucketId: "codex_weekly", endingDaysAgo: 7, used: 90)]
        )
        let codexSpark = lane(
            id: "spark_weekly", tool: .codex, company: "OpenAI", subProvider: "ChatGPT Agentic",
            group: "Codex Spark",
            samples: [sample(bucketId: "spark_weekly", endingDaysAgo: 7, used: 5)]
        )
        let geminiWeb = lane(
            id: "gemini_weekly", tool: .gemini, company: "Google AI", subProvider: "Gemini Web",
            samples: [sample(bucketId: "gemini_weekly", endingDaysAgo: 7, used: 50)]
        )
        let antigravity = lane(
            id: "claude_gpt_weekly", tool: .antigravity, company: "Google AI",
            subProvider: "AntiGravity", group: "Claude & GPT Models",
            samples: [sample(bucketId: "claude_gpt_weekly", endingDaysAgo: 7, used: 1)]
        )
        let claude = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 99)])

        let result = ResetHistoryComparison.build(
            inputs: [codexWeekly, codexSpark, claude, geminiWeb, antigravity],
            window: .all,
            now: now
        )
        XCTAssertEqual(
            result.lanes.map(\.id),
            [
                "acct.codex_weekly",    // OpenAI, first discovered
                "acct.spark_weekly",    // …its second bucket, in popover order
                "acct.weekly",          // Anthropic
                "acct.gemini_weekly",   // Google AI, Gemini Web first
                "acct.claude_gpt_weekly" // …then AntiGravity
            ]
        )
        // Waste plays no part: the 1%-used AntiGravity lane is last, and the
        // 99%-used Claude lane sits in the middle where its company puts it.
        XCTAssertEqual(result.lanes.last?.subProvider, "AntiGravity")
    }

    func testALaneWithNoCompletedCyclesKeepsItsPlaceInTheHierarchy() {
        // It has no waste figure to sort by, but it is still that company's
        // quota and belongs under that company's heading.
        let empty = lane(id: "gpt_reserve_weekly", group: "Reserve", samples: [])
        let busy = lane(id: "weekly", samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 20)])
        let result = ResetHistoryComparison.build(inputs: [empty, busy], now: now)
        XCTAssertEqual(result.lanes.map(\.id), ["acct.gpt_reserve_weekly", "acct.weekly"])
        XCTAssertNil(result.lanes[0].averageWastedPercent)
    }

    func testEachCompanyIsContiguousSoOneHeadingCoversIt() {
        // The drawing surface emits one heading per run of a company, so a
        // company appearing in two runs would render two headings for it.
        let openAI = lane(
            id: "codex_weekly", tool: .codex, company: "OpenAI", subProvider: "ChatGPT Agentic",
            samples: [sample(bucketId: "codex_weekly", endingDaysAgo: 7, used: 90)]
        )
        let anthropicLeaky = lane(
            id: "weekly_fable", group: "Fable",
            samples: [sample(bucketId: "weekly_fable", endingDaysAgo: 7, used: 2)]
        )
        let anthropicTight = lane(
            id: "weekly",
            samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 99)]
        )
        // Interleaved on the way in, so only the ordering can group them.
        let result = ResetHistoryComparison.build(
            inputs: [openAI, anthropicLeaky, openAI, anthropicTight],
            now: now
        )
        var runs: [String] = []
        for lane in result.lanes where runs.last != lane.company {
            runs.append(lane.company)
        }
        XCTAssertEqual(runs, ["OpenAI", "Anthropic"])
        XCTAssertEqual(Set(runs).count, runs.count)
    }

    // MARK: - Labels

    func testLabelsUseTheQuotaNamingAxis() {
        let input = lane(
            id: "weekly_fable", company: "Anthropic", subProvider: "Claude",
            group: "Fable", bucketTitle: "Weekly",
            samples: [sample(bucketId: "weekly_fable", endingDaysAgo: 7, used: 10)]
        )
        let lane = ResetHistoryComparison.build(inputs: [input], now: now).lanes[0]
        // The joined form is for prose — the tooltip and the screen reader —
        // where there is no column to line levels up in.
        XCTAssertEqual(lane.label, "Anthropic · Claude · Fable · Weekly")
    }

    func testTheRowLabelIsTwoLevelsAndNeverJoinsThem() {
        // The complaint: one wrapped string broke wherever the column ran out,
        // so "ChatGPT Agentic · Weekly" sat on one line and "AntiGravity" over
        // "Claude and GPT Models · Weekly" on the next, and no two rows agreed
        // on where the SubProvider ended.
        let input = lane(
            id: "gpt_5_3_codex_spark_weekly", tool: .codex, company: "OpenAI",
            subProvider: "ChatGPT Agentic", group: "GPT-5.3 Codex Spark",
            bucketTitle: "Weekly",
            samples: [sample(bucketId: "gpt_5_3_codex_spark_weekly", endingDaysAgo: 7, used: 10)]
        )
        let lane = ResetHistoryComparison.build(inputs: [input], now: now).lanes[0]
        XCTAssertEqual(lane.subProvider, "ChatGPT Agentic")
        // The group and the bucket are one level, so they stay joined.
        XCTAssertEqual(lane.bucketLine, "GPT-5.3 Codex Spark · Weekly")
        XCTAssertFalse(lane.subProvider.contains("·"))
    }

    func testALaneWithNoGroupPutsOnlyTheBucketOnTheSecondLine() {
        let input = lane(
            id: "weekly", company: "OpenAI", subProvider: "ChatGPT Agentic",
            bucketTitle: "Weekly",
            samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 10)]
        )
        let lane = ResetHistoryComparison.build(inputs: [input], now: now).lanes[0]
        XCTAssertEqual(lane.subProvider, "ChatGPT Agentic")
        XCTAssertEqual(lane.bucketLine, "Weekly")
    }

    func testTheAccountQualifierRidesOnTheSecondLine() {
        // Line one stays exactly the SubProvider, so two accounts of the same
        // provider are told apart on line two rather than by widening line one.
        let input = ResetHistoryLaneInput(
            accountId: "acct",
            tool: .gemini,
            bucketId: "weekly",
            company: "Google AI",
            subProvider: "Gemini Web",
            bucketTitle: "Weekly",
            accountLabel: "second account",
            liveWindowSeconds: 7 * 86_400,
            samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 10)]
        )
        let lane = ResetHistoryComparison.build(inputs: [input], now: now).lanes[0]
        XCTAssertEqual(lane.subProvider, "Gemini Web")
        XCTAssertEqual(lane.bucketLine, "Weekly · second account")
    }

    func testABucketTitleEqualToItsGroupIsNotRepeated() {
        let input = lane(
            id: "grok_bot_weekly", company: "SpaceXSI", subProvider: "Grok Bot",
            group: "Weekly", bucketTitle: "Weekly",
            samples: [sample(bucketId: "grok_bot_weekly", endingDaysAgo: 7, used: 10)]
        )
        let lane = ResetHistoryComparison.build(inputs: [input], now: now).lanes[0]
        XCTAssertEqual(lane.label, "SpaceXSI · Grok Bot · Weekly")
        // …and the row says it once, on the second line.
        XCTAssertEqual(lane.subProvider, "Grok Bot")
        XCTAssertEqual(lane.bucketLine, "Weekly")
    }

    // MARK: - Verdict

    func testVerdictNamesTheLaneThatKeepsRefillingMoreThanHalfUnused() {
        let leaky = lane(id: "weekly", samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 10),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 20),
            sample(bucketId: "weekly", endingDaysAgo: 21, used: 30)
        ])
        let result = ResetHistoryComparison.build(inputs: [leaky], window: .all, now: now)
        XCTAssertEqual(
            result.verdict,
            "Anthropic · Claude · Weekly refilled 3 times with more than half unused."
        )
    }

    func testASingleWastefulCycleIsCalledOutInTheSingular() {
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 10),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 95)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        XCTAssertEqual(
            result.verdict,
            "Anthropic · Claude · Weekly refilled once with more than half unused."
        )
    }

    /// The bug: `verdict` used to be a stored `let`, filled in at build
    /// time. `ResetHistoryCompareView` memoizes a built comparison behind a
    /// key made of the inputs, the axis, the window and the hour — none of
    /// which changes when the user picks another language — so the sentence
    /// stayed in the old language on screen, and inside the accessibility
    /// summary that quotes it, until the data changed or the hour turned
    /// over. Every localized string on this type is derived on access, so a
    /// comparison built in one language reads correctly in the next.
    func testAComparisonBuiltInOneLanguageReadsInTheNext() {
        let restore = AppLocalization.languageOverride
        defer { AppLocalization.languageOverride = restore }

        AppLocalization.languageOverride = .english
        let built = ResetHistoryComparison.build(
            inputs: [lane(samples: [
                sample(bucketId: "weekly", endingDaysAgo: 7, used: 10),
                sample(bucketId: "weekly", endingDaysAgo: 14, used: 95)
            ])],
            window: .all,
            now: now
        )
        XCTAssertEqual(
            built.verdict,
            "Anthropic · Claude · Weekly refilled once with more than half unused."
        )

        // Same value, no rebuild — exactly what the view's memo hands back.
        AppLocalization.languageOverride = .simplifiedChinese
        XCTAssertEqual(
            built.verdict,
            "Anthropic · Claude · 每周 有 1 次补额后超过一半未使用。"
        )
        XCTAssertTrue(
            built.accessibilitySummary.contains("重置历史对比"),
            "the accessibility summary quotes the verdict and must follow it"
        )
        XCTAssertFalse(
            built.accessibilitySummary.contains("refilled once"),
            "an English fragment survived into the Chinese summary"
        )
    }

    /// The lane and header text is derived too — same reason, and they sit
    /// on the same cached value.
    func testLaneAndTotalsTextFollowALanguageChangeOnACachedComparison() {
        let restore = AppLocalization.languageOverride
        defer { AppLocalization.languageOverride = restore }

        AppLocalization.languageOverride = .english
        let built = ResetHistoryComparison.build(
            inputs: [lane(samples: [
                sample(bucketId: "weekly", endingDaysAgo: 7, used: 60),
                sample(bucketId: "weekly", endingDaysAgo: 14, used: 60)
            ])],
            window: .all,
            now: now
        )
        XCTAssertTrue(built.totals.headline.contains("used"))
        XCTAssertTrue(built.lanes[0].wasteSummary.contains("avg wasted"))

        AppLocalization.languageOverride = .simplifiedChinese
        XCTAssertTrue(
            built.totals.headline.contains("已用"),
            "totals headline stayed English: \(built.totals.headline)"
        )
        XCTAssertTrue(
            built.lanes[0].wasteSummary.contains("平均浪费"),
            "lane summary stayed English: \(built.lanes[0].wasteSummary)"
        )
        // The lane label mixes both kinds of name and has to keep them
        // apart: `Anthropic` and `Claude` are quota-axis identifiers and
        // stay as their owners spell them, while `Weekly` is a generic
        // window word the reader should meet in their own language.
        XCTAssertEqual(built.lanes[0].label, "Anthropic · Claude · 每周")
        AppLocalization.languageOverride = .english
        XCTAssertEqual(built.lanes[0].label, "Anthropic · Claude · Weekly")
    }

    /// The other half of the same rule, and the one that would do real
    /// damage if it broke: a bucket named after a *model* is a name, not
    /// copy. Renaming Sonnet in Chinese would make this app and Vibe Bar
    /// Desktop disagree about what the reader is looking at.
    func testAModelNamedBucketIsNeverTranslatedInALaneLabel() {
        let restore = AppLocalization.languageOverride
        defer { AppLocalization.languageOverride = restore }
        AppLocalization.languageOverride = .simplifiedChinese

        let built = ResetHistoryComparison.build(
            inputs: [lane(
                id: "weekly_sonnet",
                group: "Weekly",
                bucketTitle: "Sonnet",
                samples: [
                    sample(bucketId: "weekly_sonnet", endingDaysAgo: 7, used: 40),
                    sample(bucketId: "weekly_sonnet", endingDaysAgo: 14, used: 50)
                ]
            )],
            window: .all,
            now: now
        )
        // The generic level translates, the model name does not.
        XCTAssertEqual(built.lanes[0].label, "Anthropic · Claude · 每周 · Sonnet")
        XCTAssertEqual(built.lanes[0].bucketLine, "每周 · Sonnet")
    }

    /// A bucket whose title only repeats its group must still print once,
    /// and the de-duplication now has to happen on the *shown* strings —
    /// two contract values that render to the same word would otherwise
    /// appear twice.
    func testAGroupAndBucketThatRenderTheSameArePrintedOnce() {
        let restore = AppLocalization.languageOverride
        defer { AppLocalization.languageOverride = restore }
        AppLocalization.languageOverride = .simplifiedChinese

        let built = ResetHistoryComparison.build(
            inputs: [lane(
                group: "Weekly",
                bucketTitle: "weekly",
                samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)]
            )],
            window: .all,
            now: now
        )
        XCTAssertEqual(built.lanes[0].bucketLine, "每周")
    }

    func testANotableAverageIsQuotedWhenNoSingleCycleCrossesHalf() {
        // 60% used every cycle: never more than half unused, but 40% average
        // waste is still worth a sentence.
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 60),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 60)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        XCTAssertEqual(
            result.verdict,
            "Anthropic · Claude · Weekly left 40% unused on average across 2 cycles."
        )
    }

    func testAHealthySetOfLanesGetsTheNumberRatherThanAPlatitude() {
        let input = lane(samples: [
            sample(bucketId: "weekly", endingDaysAgo: 7, used: 90),
            sample(bucketId: "weekly", endingDaysAgo: 14, used: 90)
        ])
        let result = ResetHistoryComparison.build(inputs: [input], window: .all, now: now)
        XCTAssertEqual(
            result.verdict,
            "Nothing is going noticeably to waste — 90% of the refilled capacity was spent."
        )
    }

    func testVerdictWhenThereIsNothingToCompare() {
        XCTAssertEqual(
            ResetHistoryComparison.build(inputs: [], now: now).verdict,
            "No weekly or longer quota is being tracked yet."
        )
    }

    func testVerdictWhenLanesExistButNothingHasCompleted() {
        let input = lane(currentUsed: 10, currentResetAt: now.addingTimeInterval(86_400), samples: [])
        XCTAssertEqual(
            ResetHistoryComparison.build(inputs: [input], now: now).verdict,
            "No completed cycles yet — a cycle is recorded when a quota refills."
        )
    }

    // MARK: - Caching contract

    func testTheBuildClockIsCarriedSoTheViewNeedNotReadItWhileDrawing() {
        let input = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)])
        let result = ResetHistoryComparison.build(inputs: [input], now: now)
        XCTAssertEqual(result.now, now)
    }

    func testEqualInputsProduceEqualComparisons() {
        // The App caches on the inputs; if two identical builds compared
        // unequal the cache would rebuild on every render.
        let input = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)])
        XCTAssertEqual(
            ResetHistoryComparison.build(inputs: [input], now: now),
            ResetHistoryComparison.build(inputs: [input], now: now)
        )
    }

    // MARK: - Accessibility

    func testAccessibilitySummaryNamesTheLanesAndTheHeadline() {
        let input = lane(samples: [sample(bucketId: "weekly", endingDaysAgo: 7, used: 40)])
        let summary = ResetHistoryComparison.build(inputs: [input], now: now).accessibilitySummary
        XCTAssertTrue(summary.contains("Anthropic · Claude · Weekly"))
        XCTAssertTrue(summary.contains("60% wasted on average"))
        XCTAssertTrue(summary.contains("last 8 cycles"))
        XCTAssertTrue(summary.contains("remaining"))
    }
}
