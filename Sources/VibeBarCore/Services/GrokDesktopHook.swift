import Foundation
import VibeBarLocalKit

typealias TimelineSQLite = VibeBarLocalKit.TimelineSQLite
typealias PrivacyPreservingHash = VibeBarLocalKit.PrivacyPreservingHash
typealias GrokDesktopTurn = VibeBarLocalKit.GrokDesktopTurn
public typealias GrokDesktopHook = VibeBarLocalKit.GrokDesktopHook

extension GrokDesktopTurn {
    func event(at date: Date, inputIncludesCacheRead: Bool = true) -> CostUsageScanCache.ParsedEvent {
        // Writes follow the unified Grok parser. Keep reported cache counts
        // even if a future producer reports more cached tokens than input.
        let fresh = max(0, input_tokens - cache_write_tokens - (inputIncludesCacheRead ? cache_read_tokens : 0))
        let name = sanitized.model_id ?? sanitized.model
        return .init(date: date, model: name ?? "unknown", input: fresh, output: output_tokens,
                     cache: cache_read_tokens + cache_write_tokens, cacheCreation: cache_write_tokens,
                     sessionId: conversation_id, messageId: generation_id,
                     sourceKey: source,
                     harness: .grokBuild, requestStatus: .succeeded,
                     nativeIdentity: name.flatMap { UsageNativeIdentity("event-model", generation_id, $0) })
    }
}
