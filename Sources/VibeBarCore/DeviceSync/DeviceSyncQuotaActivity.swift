import Foundation

extension QuotaActivityContext {
    struct UsageAccumulator {
        var cells = Array(repeating: Array(repeating: 0, count: 24), count: 7)
        var days: [Date: Int] = [:]
        var tokens = 0

        mutating func add(_ count: Int, at date: Date, calendar: Calendar) {
            let time = calendar.dateComponents([.weekday, .hour], from: date)
            guard let weekday = time.weekday, let hour = time.hour else { return }
            cells[weekday - 1][hour] += count
            days[calendar.startOfDay(for: date), default: 0] += count
            tokens += count
        }

        func context(tool: ToolType) -> QuotaActivityContext {
            .init(heatmap: .init(tool: tool, cells: cells, totalTokens: tokens),
                  dailyActivity: days.keys.sorted().map {
                      .init(date: $0, costUSD: 0, totalTokens: days[$0] ?? 0)
                  })
        }
    }

    static func synchronizedUsage(_ slots: [UsageLedgerDashboardFacts.SlotRow]) -> [ToolType: Self] {
        var byTool: [ToolType: UsageAccumulator] = [:]
        for slot in slots {
            let tool = slot.harness.ledgerTool
            byTool[tool, default: UsageAccumulator()].add(
                Int(slot.tokens.total), at: Date(timeIntervalSince1970: Double(slot.start)),
                calendar: synchronizedCalendar
            )
        }
        return Dictionary(uniqueKeysWithValues: byTool.map { ($0.key, $0.value.context(tool: $0.key)) })
    }
}
