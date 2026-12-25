import Foundation

public enum MockDataProvider {
    public static func sampleAccounts() -> [AccountIdentity] {
        [
            AccountIdentity(
                id: "demo-codex",
                tool: .codex,
                email: "codex-demo@example.invalid",
                alias: "OpenAI Demo",
                plan: "demo",
                accountId: "acct_demo_codex",
                source: .cliDetected
            ),
            AccountIdentity(
                id: "demo-claude",
                tool: .claude,
                email: "claude-demo@example.invalid",
                alias: "Claude Demo",
                plan: "demo",
                source: .cliDetected
            )
        ]
    }

    public static func sampleCostHistory(for tool: ToolType, timeframe: CostTimeframe, now: Date = Date()) -> CostHistory {
        guard tool.supportsTokenCost else { return CostHistory(tool: tool, days: [], updatedAt: now) }
        let days: Int
        switch timeframe {
        case .today: days = 1
        case .yesterday: days = 1
        case .week:  days = 7
        case .month: days = 30
        case .all:   days = 120
        }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let baseCost: Double = (tool == .codex) ? 0.7 : 1.1
        var points: [DailyCostPoint] = []
        for offset in stride(from: days - 1, through: 0, by: -1) {
            let adjustedOffset = timeframe == .yesterday ? offset + 1 : offset
            guard let day = calendar.date(byAdding: .day, value: -adjustedOffset, to: today) else { continue }
            let weekday = calendar.component(.weekday, from: day)
            let weekendDip = (weekday == 1 || weekday == 7) ? 0.45 : 1.0
            let oscillation = 0.6 + 0.5 * Double((offset * 7) % 13) / 13.0
            let cost = baseCost * weekendDip * oscillation
            let tokens = Int(cost * 80_000)
            points.append(DailyCostPoint(date: day, costUSD: cost, totalTokens: tokens))
        }
        return CostHistory(tool: tool, days: points, updatedAt: now)
    }

    public static func sampleCostSnapshot(for tool: ToolType, now: Date = Date()) -> CostSnapshot? {
        guard tool.supportsTokenCost else { return nil }
        let history = sampleCostHistory(for: tool, timeframe: .all, now: now)
        var weekCost = 0.0, weekTokens = 0
        var monthCost = 0.0, monthTokens = 0
        var allCost = 0.0, allTokens = 0
        var todayCost = 0.0, todayTokens = 0
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let weekCutoff = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let monthCutoff = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        for point in history.days {
            allCost += point.costUSD
            allTokens += point.totalTokens
            if point.date >= today { todayCost += point.costUSD; todayTokens += point.totalTokens }
            if point.date >= weekCutoff { weekCost += point.costUSD; weekTokens += point.totalTokens }
            if point.date >= monthCutoff { monthCost += point.costUSD; monthTokens += point.totalTokens }
        }
        let currentHour = calendar.component(.hour, from: now)
        let hourWeights: [(Date, Double)] = (0...max(0, currentHour)).compactMap { offset in
            guard let hour = calendar.date(byAdding: .hour, value: offset, to: today) else { return nil }
            let hourOfDay = calendar.component(.hour, from: hour)
            let workdayPulse = hourOfDay >= 9 && hourOfDay <= 21
            let lunchDip = hourOfDay == 12 ? 0.45 : 1.0
            let eveningLift = hourOfDay >= 17 && hourOfDay <= 20 ? 1.35 : 1.0
            let weight = workdayPulse ? lunchDip * eveningLift * (0.7 + Double((hourOfDay * 5) % 7) / 10.0) : 0
            return (hour, weight)
        }
        let totalHourWeight = hourWeights.map(\.1).reduce(0, +)
        let hourlyToday: [HourlyCostPoint] = hourWeights.map { hour, weight in
            let share = totalHourWeight > 0 ? weight / totalHourWeight : 0
            return HourlyCostPoint(
                date: hour,
                costUSD: todayCost * share,
                totalTokens: Int(Double(todayTokens) * share)
            )
        }
        // Synthetic heatmap with a clear "weekday afternoon" peak.
        var cells: [[Int]] = Array(repeating: Array(repeating: 0, count: 24), count: 7)
        for wd in 0..<7 {
            for hr in 0..<24 {
                let weekendDip = (wd == 0 || wd == 6) ? 0.3 : 1.0
                let isAfternoon = hr >= 13 && hr <= 18
                let intensity = isAfternoon ? 1.0 : (hr >= 9 && hr <= 22 ? 0.5 : 0.1)
                cells[wd][hr] = Int(weekendDip * intensity * 18_000)
            }
        }
        let allTimeBreakdowns: [CostSnapshot.ModelBreakdown] = (tool == .codex) ? [
            .init(modelName: "gpt-5.2-codex", costUSD: allCost * 0.7, totalTokens: Int(Double(allTokens) * 0.6)),
            .init(modelName: "gpt-5-mini",    costUSD: allCost * 0.2, totalTokens: Int(Double(allTokens) * 0.3)),
            .init(modelName: "gpt-5.3-codex-spark", costUSD: allCost * 0.1, totalTokens: Int(Double(allTokens) * 0.1))
        ] : [
            .init(modelName: "claude-sonnet-4-5", costUSD: allCost * 0.75, totalTokens: Int(Double(allTokens) * 0.75)),
            .init(modelName: "claude-opus-4-1",   costUSD: allCost * 0.25, totalTokens: Int(Double(allTokens) * 0.25))
        ]
        let weekBreakdowns: [CostSnapshot.ModelBreakdown] = (tool == .codex) ? [
            .init(modelName: "gpt-5.3-codex-spark", costUSD: weekCost * 0.55, totalTokens: Int(Double(weekTokens) * 0.45)),
            .init(modelName: "gpt-5.2-codex", costUSD: weekCost * 0.35, totalTokens: Int(Double(weekTokens) * 0.4)),
            .init(modelName: "gpt-5-mini", costUSD: weekCost * 0.10, totalTokens: Int(Double(weekTokens) * 0.15))
        ] : [
            .init(modelName: "claude-sonnet-4-5", costUSD: weekCost * 0.82, totalTokens: Int(Double(weekTokens) * 0.8)),
            .init(modelName: "claude-opus-4-1", costUSD: weekCost * 0.18, totalTokens: Int(Double(weekTokens) * 0.2))
        ]
        // Synthetic per-day model breakdown so the chart tooltip has something
        // to show in mock mode. Splits each day's cost roughly 70/30 between
        // the two top models.
        var perDayModels: [Date: [CostSnapshot.ModelBreakdown]] = [:]
        for point in history.days where point.costUSD > 0 {
            let topName = allTimeBreakdowns.first?.modelName ?? "model"
            let secondaryName = allTimeBreakdowns.dropFirst().first?.modelName
            var entries: [CostSnapshot.ModelBreakdown] = [
                .init(modelName: topName, costUSD: point.costUSD * 0.7, totalTokens: Int(Double(point.totalTokens) * 0.7))
            ]
            if let secondaryName {
                entries.append(.init(modelName: secondaryName, costUSD: point.costUSD * 0.3, totalTokens: Int(Double(point.totalTokens) * 0.3)))
            }
            perDayModels[Calendar.current.startOfDay(for: point.date)] = entries
        }
        return CostSnapshot(
            tool: tool,
            todayCostUSD: todayCost,
            last7DaysCostUSD: weekCost,
            last30DaysCostUSD: monthCost,
            allTimeCostUSD: allCost,
            todayTokens: todayTokens,
            last7DaysTokens: weekTokens,
            last30DaysTokens: monthTokens,
            allTimeTokens: allTokens,
            dailyHistory: history.days,
            todayHourlyHistory: hourlyToday,
            heatmap: UsageHeatmap(tool: tool, cells: cells, totalTokens: cells.flatMap { $0 }.reduce(0, +)),
            modelBreakdowns: allTimeBreakdowns,
            last7DaysModelBreakdowns: weekBreakdowns,
            dailyModelBreakdown: perDayModels,
            jsonlFilesFound: 27,
            updatedAt: now
        )
    }

    public static func sampleExtras(for tool: ToolType, now: Date = Date()) -> ProviderExtras? {
        // Extras (credits / overage) UI was removed; mock kept around for any
        // future re-enable but it's no longer rendered.
        switch tool {
        case .codex:
            return ProviderExtras(
                tool: .codex,
                creditsRemainingUSD: 18.42,
                creditsTopupURL: URL(string: "https://platform.openai.com/settings/organization/billing/overview"),
                extraUsageSpendUSD: nil,
                extraUsageLimitUSD: nil,
                extraUsageEnabled: false,
                updatedAt: now
            )
        case .claude:
            return ProviderExtras(
                tool: .claude,
                creditsRemainingUSD: nil,
                creditsTopupURL: nil,
                extraUsageSpendUSD: 4.27,
                extraUsageLimitUSD: 25.00,
                extraUsageEnabled: true,
                updatedAt: now
            )
        case .deepSeek:
            let wallets = [
                APICreditWallet(unit: "CNY", observedAt: now, total: 60, toppedUp: 50, granted: 10),
                APICreditWallet(unit: "USD", observedAt: now, total: 0, toppedUp: 0, granted: 0),
            ]
            return ProviderExtras(tool: tool, updatedAt: now,
                                  apiCredits: APICredits(wallets: wallets, source: .officialAPI))
        case .typeSafe:
            let grant = APICreditGrant(
                provider: .typeSafe, providerID: "demo", kind: .promotional, state: .available,
                remaining: 4, limit: 5, expiresAt: now.addingTimeInterval(7 * 86_400)
            )
            let wallet = APICreditWallet(unit: "USD", observedAt: now, total: 12, grants: [grant])
            return ProviderExtras(tool: tool, updatedAt: now,
                                  apiCredits: APICredits(wallets: [wallet], source: .consoleSession))
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .gemini, .antigravity, .grok, .copilot, .zai, .minimax, .kimi, .cursor, .muse, .devin, .mistralVibe, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .warp, .noQuotaHarness:
            // Misc / partial-primary providers don't carry credits or
            // overage extras in the mock. The Cursor card surfaces
            // on-demand budget through a different field on
            // `AccountQuota`, not `ProviderExtras`.
            return nil
        }
    }

    public static func sampleQuota(for account: AccountIdentity, now: Date = Date()) -> AccountQuota {
        let fiveHourReset = now.addingTimeInterval(3 * 3600 + 16 * 60)
        let weeklyReset = now.addingTimeInterval(5 * 24 * 3600)

        let buckets: [QuotaBucket]
        switch account.tool {
        case .chatgptChat:
            buckets = [
                QuotaBucket(id: "image_gen", title: "Daily", shortLabel: "Daily", usedPercent: 0,
                            resetAt: now.addingTimeInterval(36000), rawWindowSeconds: 86_400,
                            groupTitle: "Image Generation",
                            quantity: .init(used: 2, remaining: 998, limit: 1000, isEstimated: true)),
                QuotaBucket(id: "deep_research", title: "Monthly", shortLabel: "Monthly", usedPercent: 0,
                            resetAt: now.addingTimeInterval(1209600), rawWindowSeconds: 30 * 86_400,
                            groupTitle: "Deep Research",
                            quantity: .init(used: 3, remaining: 247, limit: 250, isEstimated: true)),
                QuotaBucket(id: "gpt6_pro_weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 0,
                            resetAt: now.addingTimeInterval(4 * 86_400), rawWindowSeconds: 7 * 86_400,
                            groupTitle: "GPT-6 Astra Pro",
                            quantity: .init(used: 6, remaining: 194, limit: 200, isEstimated: true)),
                QuotaBucket(id: "sol_pro_daily", title: "Daily", shortLabel: "Daily", usedPercent: 0,
                            resetAt: now.addingTimeInterval(19 * 3_600), rawWindowSeconds: 86_400,
                            groupTitle: "GPT-5.6 Sol Pro",
                            quantity: .init(used: 0, remaining: 170, limit: 170, isEstimated: true)),
                QuotaBucket(id: "pro_daily", title: "Daily", shortLabel: "Daily", usedPercent: 0,
                            resetAt: now.addingTimeInterval(11 * 3_600), rawWindowSeconds: 86_400,
                            groupTitle: "Pro Models",
                            quantity: .init(used: 4, remaining: 196, limit: 200, isEstimated: true))
            ]
        case .codex:
            // Match the spec example: 56% used / 13% used.
            buckets = [
                QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h",
                            usedPercent: 56, resetAt: fiveHourReset, rawWindowSeconds: 18_000),
                QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "wk",
                            usedPercent: 13, resetAt: weeklyReset, rawWindowSeconds: 604_800),
                QuotaBucket(id: "gpt_5_3_codex_spark_five_hour", title: "5 Hours", shortLabel: "Spark 5h",
                            usedPercent: 0, resetAt: fiveHourReset, rawWindowSeconds: 18_000, groupTitle: "GPT-5.3 Codex Spark"),
                QuotaBucket(id: "gpt_5_3_codex_spark_weekly", title: "Weekly", shortLabel: "Spark wk",
                            usedPercent: 0, resetAt: weeklyReset, rawWindowSeconds: 604_800, groupTitle: "GPT-5.3 Codex Spark")
            ]
        case .claude:
            // Mock matches the live OAuth response: each model dimension lives
            // in its own group so the popover renders one section per model.
            let dayReset = now.addingTimeInterval(20 * 3600 + 12 * 60)
            buckets = [
                QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h",
                            usedPercent: 22, resetAt: fiveHourReset, rawWindowSeconds: 18_000),
                QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "All wk",
                            usedPercent: 35, resetAt: weeklyReset, rawWindowSeconds: 604_800),
                QuotaBucket(id: "weekly_sonnet", title: "Weekly", shortLabel: "Sonnet wk",
                            usedPercent: 27, resetAt: weeklyReset, rawWindowSeconds: 604_800, groupTitle: "Sonnet"),
                QuotaBucket(id: "weekly_design", title: "Weekly", shortLabel: "Designs",
                            usedPercent: 12, resetAt: weeklyReset, rawWindowSeconds: 604_800, groupTitle: "Designs"),
                QuotaBucket(id: "daily_routines", title: "Today", shortLabel: "Routines",
                            usedPercent: 47, resetAt: dayReset, rawWindowSeconds: 86_400, groupTitle: "Daily Routines"),
                QuotaBucket(id: "weekly_opus", title: "Weekly", shortLabel: "Opus wk",
                            usedPercent: 18, resetAt: weeklyReset, rawWindowSeconds: 604_800, groupTitle: "Opus"),
                QuotaBucket(id: "weekly_fable", title: "Weekly", shortLabel: "Fable wk",
                            usedPercent: 15, resetAt: weeklyReset, rawWindowSeconds: 604_800, groupTitle: "Fable"),
                QuotaBucket(id: "duet_daily", title: "Daily", shortLabel: "Duet Daily",
                            usedPercent: 62, resetAt: dayReset, rawWindowSeconds: 86_400, groupTitle: "Duet"),
                QuotaBucket(id: "duet_weekly", title: "Weekly", shortLabel: "Duet Weekly",
                            usedPercent: 31, resetAt: weeklyReset, rawWindowSeconds: 604_800, groupTitle: "Duet")
            ]
        case .gemini:
            // Partial-primary mock: per-model buckets keep the Google
            // AI UI populated in mock mode. Reset times are arbitrary;
            // live Web data overrides whichever fields are present.
            buckets = [
                QuotaBucket(id: "gemini-2.5-pro", title: "Pro", shortLabel: "Pro",
                            usedPercent: 78, resetAt: weeklyReset, rawWindowSeconds: nil, groupTitle: "Pro"),
                QuotaBucket(id: "gemini-2.5-flash", title: "Flash", shortLabel: "Flash",
                            usedPercent: 33, resetAt: weeklyReset, rawWindowSeconds: nil, groupTitle: "Flash"),
                QuotaBucket(id: "gemini-2.5-flash-lite", title: "Flash Lite", shortLabel: "Lite",
                            usedPercent: 9, resetAt: weeklyReset, rawWindowSeconds: nil, groupTitle: "Flash Lite")
            ]
        case .antigravity:
            // Antigravity 2.x exposes two shared pools, each with a
            // 5-hour and weekly lane.
            buckets = [
                QuotaBucket(id: "gemini_five_hour", title: "5 Hours",
                            shortLabel: "G 5h", usedPercent: 41, resetAt: fiveHourReset,
                            rawWindowSeconds: 18_000, groupTitle: "Gemini Models"),
                QuotaBucket(id: "gemini_weekly", title: "Weekly",
                            shortLabel: "G wk", usedPercent: 17, resetAt: weeklyReset,
                            rawWindowSeconds: 604_800, groupTitle: "Gemini Models"),
                QuotaBucket(id: "claude_gpt_five_hour", title: "5 Hours",
                            shortLabel: "Claude + GPT 5 Hours", usedPercent: 71, resetAt: fiveHourReset,
                            rawWindowSeconds: 18_000, groupTitle: "Claude and GPT Models"),
                QuotaBucket(id: "claude_gpt_weekly", title: "Weekly",
                            shortLabel: "Claude + GPT Weekly", usedPercent: 28, resetAt: weeklyReset,
                            rawWindowSeconds: 604_800, groupTitle: "Claude and GPT Models")
            ]
        case .grok:
            // Partial-primary mock: single weekly bucket so the
            // dedicated Grok sub-page renders the expected card
            // during mock mode.
            let weeklyReset = now.addingTimeInterval(4 * 24 * 3600)
            buckets = [
                QuotaBucket(
                    id: "weekly",
                    title: "Weekly",
                    shortLabel: "Weekly",
                    usedPercent: 45,
                    resetAt: weeklyReset,
                    rawWindowSeconds: 604_800
                )
            ]
        case .cursor:
            let monthlyReset = now.addingTimeInterval(26 * 24 * 3600)
            buckets = [
                QuotaBucket(id: "models", title: "Monthly", shortLabel: "Cursor",
                            usedPercent: 1, resetAt: monthlyReset, rawWindowSeconds: 2_678_400,
                            groupTitle: "Cursor Models"),
                QuotaBucket(id: "other_models", title: "Monthly", shortLabel: "Other",
                            usedPercent: 1, resetAt: monthlyReset, rawWindowSeconds: 2_678_400,
                            groupTitle: "Other Models"),
                QuotaBucket(id: "grok_bot_weekly", title: "Weekly", shortLabel: "Grok Bot",
                            usedPercent: 5, resetAt: weeklyReset, rawWindowSeconds: 604_800,
                            groupTitle: "Grok Bot")
            ]
        case .muse:
            buckets = [
                QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h",
                            usedPercent: 18, resetAt: fiveHourReset,
                            rawWindowSeconds: 18_000),
                QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly",
                            usedPercent: 27, resetAt: weeklyReset, rawWindowSeconds: 604_800)
            ]
        case .museAgent:
            buckets = [
                QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly",
                            usedPercent: 12, resetAt: weeklyReset, rawWindowSeconds: 604_800)
            ]
        case .devin:
            buckets = [
                QuotaBucket(id: "daily", title: "Daily", shortLabel: "Daily",
                            usedPercent: 22, resetAt: now.addingTimeInterval(9 * 3600),
                            rawWindowSeconds: 86_400),
                QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly",
                            usedPercent: 31, resetAt: weeklyReset, rawWindowSeconds: 604_800)
            ]
        case .mistralVibe:
            buckets = [
                QuotaBucket(id: "monthly", title: "Monthly", shortLabel: "Monthly",
                            usedPercent: 14, resetAt: now.addingTimeInterval(14 * 24 * 3600), rawWindowSeconds: 2_592_000)
            ]
        case .deepSeek, .typeSafe:
            buckets = []
        case .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .warp, .noQuotaHarness:
            // Misc providers' mock data lands in subsequent phases as
            // each adapter is wired up. For now return a single
            // illustrative bucket so the card renders something during
            // mock mode.
            buckets = [
                QuotaBucket(
                    id: "primary",
                    title: account.tool.subtitle,
                    shortLabel: "Used",
                    usedPercent: 25,
                    resetAt: weeklyReset,
                    rawWindowSeconds: 604_800
                )
            ]
        }

        return AccountQuota(
            accountId: account.id,
            tool: account.tool,
            buckets: buckets,
            plan: account.plan,
            email: account.email,
            queriedAt: now,
            error: nil,
            providerExtras: [.deepSeek, .typeSafe].contains(account.tool) ? sampleExtras(for: account.tool, now: now) : nil
        )
    }
}
