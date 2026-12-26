import Foundation
import VibeBarLocalKit

/// One scanned event plus the price the cost pipeline put on it.
///
/// `costMicros` is `nil` when the event could not be priced at all — an
/// unknown model, a provider with no rate table, or a `totals`-only record.
/// A `nil` is deliberately *not* collapsed to `0`: the ledger counts those
/// rows separately so a usage UI can say "spend excludes N unpriced
/// requests" instead of quietly under-reporting.
public struct PricedUsageEvent: Sendable, Equatable {
    public let event: CostUsageScanCache.ParsedEvent
    public let costMicros: Int64?

    public init(event: CostUsageScanCache.ParsedEvent, costMicros: Int64?) {
        self.event = event
        self.costMicros = costMicros
    }

    /// The single place a `Double` cost becomes money. Everything
    /// downstream — storage, sums, averages — is `Int64` micro-USD.
    public init(event: CostUsageScanCache.ParsedEvent, costUSD: Double?) {
        self.init(event: event, costMicros: costUSD.flatMap(Self.micros(fromUSD:)))
    }

    static func micros(fromUSD usd: Double) -> Int64? {
        let scaled = (usd * 1_000_000).rounded()
        return Int64(exactly: scaled)
    }

    public static func == (lhs: PricedUsageEvent, rhs: PricedUsageEvent) -> Bool {
        lhs.costMicros == rhs.costMicros
            && lhs.event.date == rhs.event.date
            && lhs.event.model == rhs.event.model
            && lhs.event.input == rhs.event.input
            && lhs.event.output == rhs.event.output
            && lhs.event.cache == rhs.event.cache
            && lhs.event.cacheCreation == rhs.event.cacheCreation
            && lhs.event.messageId == rhs.event.messageId
            && lhs.event.requestId == rhs.event.requestId
            && lhs.event.nativeIdentity == rhs.event.nativeIdentity
            && lhs.event.nativeSessionId == rhs.event.nativeSessionId
            && lhs.event.projectPath == rhs.event.projectPath
            && lhs.event.durationMs == rhs.event.durationMs
            && lhs.event.firstTokenMs == rhs.event.firstTokenMs
    }
}

/// Everything `CostUsageScanner` finished with for one source file.
///
/// `mtime` / `size` are the same fingerprint `CostUsageScanCache` uses, so
/// a sink can skip a file it has already ingested without re-reading it.
public struct UsageEventFileBatch: Sendable {
    public let tool: ToolType
    public let filePath: String
    public let mtime: Date
    public let size: Int64
    public let events: [PricedUsageEvent]
    /// Stable identity of the source these events came from, when it is not
    /// the file path itself: a Grok Build session directory, a Mistral Vibe
    /// session. `nil` means the file is its own source. The usage ledger
    /// replaces a source's rows as a set (see `UsageEventLedger.ingest`), so
    /// this must survive the renames a harness performs on its own files.
    public let sourceKey: String?
    /// Sources positively superseded since the last pass, e.g. a CLI
    /// usage file appearing after a hook was already scanned.
    var desktopQueue = false
    var desktopLoops: [String: Int] = [:]
    var desktopConsent: (home: String, epoch: GrokDesktopHook.Epoch)?
    var supersededSources: Set<String> = []
    /// The scanner's retention cutoff for this pass: events before it were
    /// left out on purpose, not because the source lost them. Source
    /// replacement never deletes a stored row older than this.
    public let retainedSince: Date?
    /// Revision actually used to parse this source. Legacy cached batches
    /// have no stamp and use revision 1.
    public let usageParserVersion: Int?

    /// Sentinel `size` for a batch whose events came from a stale cache
    /// fallback rather than from the file on disk (the AntiGravity `.pb`
    /// path when the language server is not reachable). A real fingerprint
    /// can never be negative, so recording this value keeps repeated stale
    /// emissions idempotent while still letting the first *real* batch for
    /// the same file re-ingest.
    public static let staleFallbackSize: Int64 = -1

    public init(
        tool: ToolType,
        filePath: String,
        mtime: Date,
        size: Int64,
        events: [PricedUsageEvent],
        sourceKey: String? = nil,
        retainedSince: Date? = nil,
        usageParserVersion: Int? = nil
    ) {
        self.tool = tool
        self.filePath = filePath
        self.mtime = mtime
        self.size = size
        self.events = events
        self.sourceKey = sourceKey
        self.retainedSince = retainedSince
        self.usageParserVersion = usageParserVersion
    }
}

/// Receiver for per-file scan output.
///
/// `CostUsageScanner` calls this once per source file, for freshly parsed
/// *and* cache-reused files, so a sink attached to an empty store still
/// backfills from a warm scan cache on the very first pass.
public protocol CostUsageEventSink: Sendable {
    func consume(_ batch: UsageEventFileBatch) async
    /// Called once after a scan pass over `tool` returns. `complete` is true
    /// only when the pass was not cancelled and every source it found could
    /// be read — the condition a history rebuild waits for before it
    /// replaces anything.
    func scanPassFinished(tool: ToolType, complete: Bool) async
}

public extension CostUsageEventSink {
    func scanPassFinished(tool: ToolType, complete: Bool) async {}
}
