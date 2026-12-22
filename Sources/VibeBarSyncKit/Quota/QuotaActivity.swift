import Foundation

/// One day in a rolling cost history.
public struct DailyCostPoint: Sendable, Equatable, Codable, Identifiable {
    public let date: Date
    public let costUSD: Double
    public let totalTokens: Int

    public var id: Date { date }

    public init(date: Date, costUSD: Double, totalTokens: Int) {
        self.date = date
        self.costUSD = costUSD
        self.totalTokens = totalTokens
    }
}

/// Hour-of-day × day-of-week heatmap — "when do I burn through my quota?"
public struct UsageHeatmap: Sendable, Equatable, Codable {
    public let tool: ToolType
    /// 7 × 24 grid: weekday (1 = Sunday) → hour (0–23) → token count for that bucket.
    public let cells: [[Int]]
    public let totalTokens: Int

    public init(tool: ToolType, cells: [[Int]], totalTokens: Int) {
        self.tool = tool
        self.cells = cells
        self.totalTokens = totalTokens
    }

    public static func empty(tool: ToolType) -> UsageHeatmap {
        UsageHeatmap(tool: tool, cells: Array(repeating: Array(repeating: 0, count: 24), count: 7), totalTokens: 0)
    }
}

/// Activity inputs used when a quota refresh records its pace forecast.
///
/// The heatmap and daily token history live in the cost layer, which Core's
/// quota path has no handle on. The App injects them through
/// `QuotaService.activityContextProvider` so the *recorded* forecast matches
/// the one the popover renders live; with nothing injected the forecast falls
/// back to a time-only activity profile, which is still a valid — just less
/// personalised — projection.
public struct QuotaActivityContext: Equatable, Sendable {
    public let heatmap: UsageHeatmap?
    public let dailyActivity: [DailyCostPoint]

    public static let empty = QuotaActivityContext()

    public init(heatmap: UsageHeatmap? = nil, dailyActivity: [DailyCostPoint] = []) {
        self.heatmap = heatmap
        self.dailyActivity = dailyActivity
    }
}

extension QuotaActivityContext {
    /// The calendar every shared forecast is computed in, on every device.
    /// The ledger's detail slots name absolute instants. UTC makes the
    /// activity model portable across time zones and daylight-saving changes.
    package static let synchronizedCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
}
