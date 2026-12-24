import Foundation

/// A completed probe's counts. No event, account, device, or cursor ID is
/// encoded, and timestamp extrema are rounded down to UTC calendar dates.
public struct CursorBillingStatistics: Codable, Equatable, Sendable {
    public struct Fraction: Codable, Equatable, Sendable {
        public let matchingRows: Int
        public let comparableRows: Int
        public let fraction: Double?

        init(matchingRows: Int, comparableRows: Int) {
            self.matchingRows = matchingRows
            self.comparableRows = comparableRows
            fraction = comparableRows > 0 ? Double(matchingRows) / Double(comparableRows) : nil
        }
    }

    public struct Time: Codable, Equatable, Sendable {
        public let formats: [String: Int]
        public let earliestUTCDate: String?
        public let latestUTCDate: String?
        public let maxRowsInOneSecond: Int
    }

    public struct BillingIDs: Codable, Equatable, Sendable {
        public let rowsWithID: Int
        public let distinctIDs: Int
        public let repeatedRows: Int
        public let uniqueAcrossAllRows: Bool?
    }

    public let enumCounts: [String: [String: Int]]
    public let productByUsageType: [String: [String: Int]]
    public let productByModelPresence: [String: [String: Int]]
    public let productByPrincipalType: [String: [String: Int]]
    /// Rows without a recognized source hint, using the same enum buckets.
    public let unknownProductByUsageType: [String: [String: Int]]
    public let unknownSourceReasons: [String: Int]
    public let eventTime: Time
    public let billingItemIDs: BillingIDs
    public let tokenTotalsMatch: Fraction
    public let contractedPriceIsZero: Fraction
}

struct CursorBillingStatisticsAccumulator {
    private struct Distribution {
        private var distinct = Set<String>()
        private(set) var counts: [String: Int] = [:]

        mutating func add(_ field: CursorBillingItemsPage.Category?, boolean: Bool = false) -> String {
            let bucket: String
            switch field {
            case .none:
                bucket = "<missing>"
            case .boolean(let value) where boolean:
                bucket = value ? "true" : "false"
            case .string(let value) where !boolean && Self.isSafe(value):
                if distinct.contains(value) || distinct.count < 20 {
                    distinct.insert(value)
                    bucket = value
                } else {
                    bucket = "<other>"
                }
            default:
                bucket = "<redacted>"
            }
            counts[bucket, default: 0] += 1
            return bucket
        }

        private static func isSafe(_ text: String) -> Bool {
            func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
            let bytes = text.utf8
            guard let first = bytes.first, bytes.count <= 48, letter(first) else { return false }
            return bytes.dropFirst().allSatisfy {
                letter($0) || (48...57).contains($0) || $0 == 95 || $0 == 46 || $0 == 58 || $0 == 45
            }
        }
    }

    private static let decimalPattern = try! NSRegularExpression(
        pattern: #"\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z"#
    )
    private var enums: [String: Distribution] = [:]
    private var productUsage: [String: [String: Int]] = [:]
    private var productModel: [String: [String: Int]] = [:]
    private var productPrincipal: [String: [String: Int]] = [:]
    private var unknownProductUsage: [String: [String: Int]] = [:]
    private var unknownReasons: [String: Int] = [:]
    private var formats: [String: Int] = [:]
    private var bySecond: [Int64: Int] = [:]
    private var firstDate: Date?
    private var lastDate: Date?
    private var billingIDs = Set<String>()
    private var rows = 0
    private var rowsWithID = 0
    private var comparableTokens = 0
    private var matchingTokens = 0
    private var comparablePrices = 0
    private var zeroPrices = 0

    private let iso = ISO8601DateFormatter()
    private let fractionalISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    mutating func add(_ item: CursorBillingItemsPage.Item, source: CursorAccountEventsDiagnostic.SourceCoverage.Source) {
        rows += 1
        let product = enums["product", default: Distribution()].add(item.product)
        let usage = enums["usageType", default: Distribution()].add(item.usageType)
        let principal = enums["principal.type", default: Distribution()].add(item.principal?.type)
        _ = enums["chargeCategory", default: Distribution()].add(item.chargeCategory)
        _ = enums["pricing.currency", default: Distribution()].add(item.pricing?.currency)
        _ = enums["hasTokenMeters", default: Distribution()].add(item.hasTokenMeters, boolean: true)
        productUsage[product, default: [:]][usage, default: 0] += 1
        let modelPresent = item.displayExtras?.model?.isEmpty == false ? "present" : "missing"
        productModel[product, default: [:]][modelPresent, default: 0] += 1
        productPrincipal[product, default: [:]][principal, default: 0] += 1
        if source == .unknown {
            unknownProductUsage[product, default: [:]][usage, default: 0] += 1
            let reason = item.clientType?.isEmpty == false ? "unrecognizedClientType" : "noClientTypeOrBotHint"
            unknownReasons[reason, default: 0] += 1
        }

        if let id = item.billingItemId, !id.isEmpty {
            rowsWithID += 1
            billingIDs.insert(id)
        }
        recordTime(item.eventTime)
        if let match = item.tokenTotalsMatch {
            comparableTokens += 1
            if match { matchingTokens += 1 }
        }
        if let zero = item.pricing?.contracted.flatMap(Self.isZeroPrice) {
            comparablePrices += 1
            if zero { zeroPrices += 1 }
        }
    }

    func snapshot() -> CursorBillingStatistics {
        let dateOnly = ISO8601DateFormatter()
        dateOnly.timeZone = TimeZone(secondsFromGMT: 0)
        dateOnly.formatOptions = [.withFullDate]
        let repeated = rowsWithID - billingIDs.count
        let unique: Bool? = repeated > 0 ? false : (rows > 0 && rowsWithID == rows ? true : nil)
        return .init(
            enumCounts: enums.mapValues(\.counts),
            productByUsageType: productUsage, productByModelPresence: productModel,
            productByPrincipalType: productPrincipal, unknownProductByUsageType: unknownProductUsage,
            unknownSourceReasons: unknownReasons,
            eventTime: .init(
                formats: formats, earliestUTCDate: firstDate.map(dateOnly.string(from:)),
                latestUTCDate: lastDate.map(dateOnly.string(from:)), maxRowsInOneSecond: bySecond.values.max() ?? 0
            ),
            billingItemIDs: .init(
                rowsWithID: rowsWithID, distinctIDs: billingIDs.count, repeatedRows: repeated, uniqueAcrossAllRows: unique
            ),
            tokenTotalsMatch: .init(matchingRows: matchingTokens, comparableRows: comparableTokens),
            contractedPriceIsZero: .init(matchingRows: zeroPrices, comparableRows: comparablePrices)
        )
    }

    private mutating func recordTime(_ value: CursorBillingItemsPage.EventTime?) {
        let (name, date) = time(value)
        formats[name, default: 0] += 1
        guard let date else { return }
        let seconds = date.timeIntervalSince1970
        guard seconds >= 0, seconds < 253_402_300_800 else { return }
        bySecond[Int64(seconds.rounded(.down)), default: 0] += 1
        firstDate = firstDate.map { min($0, date) } ?? date
        lastDate = lastDate.map { max($0, date) } ?? date
    }

    private func time(_ value: CursorBillingItemsPage.EventTime?) -> (String, Date?) {
        switch value {
        case .none: return ("missing", nil)
        case .unrecognized: return ("unrecognized", nil)
        case .epoch(let number): return Self.epoch(number)
        case .text(let text):
            if let date = fractionalISO.date(from: text) { return ("iso8601FractionalSeconds", date) }
            if let date = iso.date(from: text) { return ("iso8601Seconds", date) }
            if let number = Double(text) { return Self.epoch(number) }
            return ("unrecognized", nil)
        }
    }

    private static func epoch(_ number: Double) -> (String, Date?) {
        guard number.isFinite, number >= 0 else { return ("unrecognized", nil) }
        if number >= 100_000_000_000 {
            return ("epochMilliseconds", Date(timeIntervalSince1970: number / 1_000))
        }
        return ("epochSeconds", Date(timeIntervalSince1970: number))
    }

    private static func isZeroPrice(_ text: String) -> Bool? {
        guard decimalPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { return nil }
        // The exponent moves the decimal point without changing zerohood.
        let significand = text.utf8.prefix { $0 != 69 && $0 != 101 }
        return !significand.contains { (49...57).contains($0) }
    }
}
